//! Local profile management. The supervisor serializes each read, check and replacement.
use crate::contract::{ApiError, Code};
use crate::profile::{Profile, plain_name};
use crate::setup::write_private;
use serde::Deserialize;
use serde_json::{Value, json};
use std::fs;
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
use std::path::Path;

#[derive(Deserialize)]
#[serde(deny_unknown_fields, tag = "op", content = "params")]
pub enum Request {
    #[serde(rename = "profile.list")]
    List {},
    #[serde(rename = "profile.get")]
    Get { profile_id: String },
    #[serde(rename = "profile.resolve")]
    Resolve { profile_id: String },
    #[serde(rename = "profile.save")]
    Save { profile: Value, base_revision: Option<u64> },
    #[serde(rename = "profile.set")]
    Set { profile_id: String, changes: Vec<String> },
    #[serde(rename = "profile.delete")]
    Delete { profile_id: String },
}
fn invalid(reason: impl Into<String>) -> ApiError {
    ApiError::new(Code::ProfileInvalid, reason.into())
}
fn io(e: std::io::Error) -> ApiError {
    ApiError::internal("profiles", e)
}

fn folder_ok(folder: &Path) -> Result<bool, ApiError> {
    match folder.symlink_metadata() {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(io(e)),
        Ok(m) if m.is_dir() && m.uid() == nix::unistd::geteuid().as_raw() => Ok(true),
        Ok(_) => Err(invalid("expected your own profiles directory")),
    }
}

fn save(folder: &Path, mut value: Value, expected: Option<u64>) -> Result<Value, ApiError> {
    let id =
        value.get("profile_id").and_then(Value::as_str).filter(|s| plain_name(s)).ok_or_else(|| invalid("invalid profile_id"))?.to_owned();
    let current = match Profile::load(folder, &id) {
        Ok(p) => Some(p.revision),
        Err(e) if e.code == Code::NotFound => None,
        Err(e) => return Err(e),
    };
    if current != expected {
        return Err(ApiError::new(Code::ProfileConflict, "the profile changed, read it again before saving"));
    }
    value["revision"] = json!(current.unwrap_or(0).checked_add(1).ok_or_else(|| invalid("revision limit reached"))?);
    let text = value.to_string();
    Profile::parse(&id, &text)?;
    if text.len() > crate::limits::LINE_MAX / 2 {
        return Err(invalid("profile too large"));
    }
    if !folder_ok(folder)? {
        fs::DirBuilder::new().mode(0o700).create(folder).map_err(io)?;
    }
    write_private(&folder.join(format!("{id}.json")), &text).map_err(io)?;
    Ok(value)
}

fn change(doc: &mut Value, edit: &str) -> Result<(), ApiError> {
    let (key, raw) = edit.split_once('=').ok_or_else(|| invalid("expected key=value"))?;
    let group = ["server.", "model.", "limits.", "trust.", "request_defaults."];
    if key != "name" && key != "min_runner" && !group.iter().any(|g| key.starts_with(g)) {
        return Err(invalid(format!("cannot edit {key}")));
    }
    let mut at = doc;
    let mut path = key.split('.').peekable();
    while let Some(part) = path.next() {
        if part.is_empty() {
            return Err(invalid("empty field name"));
        }
        let map = at.as_object_mut().ok_or_else(|| invalid(format!("not an object in {key}")))?;
        if path.peek().is_none() {
            let val = if raw == "null" {
                Value::Null
            } else if key.ends_with("path")
                || matches!(
                    key,
                    "name"
                        | "min_runner"
                        | "model.tag"
                        | "model.revision"
                        | "model.sha256"
                        | "model.repo"
                        | "model.source"
                        | "server.kv"
                        | "server.draft.source"
                        | "request_defaults.reasoning_effort"
                        | "trust.public_key"
                        | "trust.bundle"
                )
            {
                json!(raw)
            } else {
                serde_json::from_str(raw).unwrap_or_else(|_| json!(raw))
            };
            map.insert(part.into(), val);
            return Ok(());
        }
        at = map.entry(part).or_insert_with(|| json!({}));
    }
    Err(invalid("empty key"))
}

pub fn apply(folder: &Path, request: Request, in_use: impl Fn(&str) -> bool) -> Result<Value, ApiError> {
    apply_with_cache(folder, request, in_use, &crate::setup::Env::new())
}

pub(crate) fn apply_with_cache(
    folder: &Path,
    request: Request,
    in_use: impl Fn(&str) -> bool,
    env: &crate::setup::Env,
) -> Result<Value, ApiError> {
    match request {
        Request::List {} => {
            let mut profiles = vec![];
            if folder_ok(folder)? {
                for entry in fs::read_dir(folder).map_err(io)? {
                    let file = entry.map_err(io)?.file_name();
                    let Some(id) = file.to_str().and_then(|s| s.strip_suffix(".json")).filter(|s| plain_name(s)) else { continue };
                    let summary = match Profile::load(folder, id) {
                        Ok(p) => json!({"profile_id":id,"revision":p.revision}),
                        Err(e) => json!({"profile_id":id,"error":e.code}),
                    };
                    profiles.push(summary);
                }
            }
            profiles.sort_by(|a, b| a["profile_id"].as_str().cmp(&b["profile_id"].as_str()));
            Ok(json!({"profiles":profiles}))
        }
        Request::Get { profile_id } => Profile::document(folder, &profile_id).map(|(_, doc)| doc),
        Request::Resolve { profile_id } => {
            let p = crate::fit::cached_profile(&Profile::load(folder, &profile_id)?, env);
            let args: Vec<_> = p.model_arguments().into_iter().map(|a| a.to_string_lossy().into_owned()).collect();
            let env_names: Vec<_> = p.environment().into_iter().map(|(name, _)| name).collect();
            Ok(json!({"profile_id":profile_id,"revision":p.revision,"args":args,"env_names":env_names,
                "context_auto":p.context_is_auto(),"request_defaults":p.request_defaults(),"model_present":p.model_path().is_file()}))
        }
        Request::Save { profile, base_revision } => save(folder, profile, base_revision),
        Request::Set { profile_id, changes } => {
            if changes.is_empty() {
                return Err(invalid("expected key=value"));
            }
            let (p, mut doc) = Profile::document(folder, &profile_id)?;
            for edit in changes {
                change(&mut doc, &edit)?;
            }
            save(folder, doc, Some(p.revision))
        }
        Request::Delete { profile_id } => {
            Profile::load(folder, &profile_id)?;
            if in_use(&profile_id) {
                return Err(ApiError::new(Code::ProfileInUse, "the profile is still in use"));
            }
            fs::remove_file(folder.join(format!("{profile_id}.json"))).map_err(io)?;
            Ok(json!({"deleted":profile_id}))
        }
    }
}

#[test]
fn edits_keep_numeric_tags_and_clear_optional_strings() {
    let mut doc = json!({"model": {"path": "/m.gguf"}});
    change(&mut doc, "model.tag=4").unwrap();
    change(&mut doc, "model.path=null").unwrap();
    assert_eq!(doc["model"]["tag"], "4");
    assert!(doc["model"]["path"].is_null());
}
