//! Preserve the previous local choice on the first explicit use of the controller.
//! The picker files remain untouched. Only a complete, unambiguous cached model
//! is eligible. A missing model still needs an explicit download.
use crate::contract::{ApiError, Code};
use crate::hub;
use crate::setup::{Open, Paths, open_own};
use serde_json::{Value, json};
use std::io::{ErrorKind, Read};
use std::os::unix::fs::MetadataExt;
use std::path::Path;

#[derive(Debug, PartialEq, Eq)]
pub struct Choice {
    model: String,
    context: Option<u32>,
}

fn invalid(reason: &str) -> ApiError {
    ApiError::new(Code::ProfileInvalid, reason)
}

fn read_one(path: &Path) -> Result<Option<String>, ApiError> {
    let file = match open_own(path, Open::Look) {
        Ok(file) => file,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(ApiError::internal("previous model settings", e)),
    };
    let mut text = String::new();
    file.take(4097).read_to_string(&mut text).map_err(|e| ApiError::internal("previous model settings", e))?;
    if text.len() > 4096 {
        return Err(invalid("The previous model setting is too long."));
    }
    Ok(Some(text.trim().to_owned()))
}

impl Choice {
    /// Caller serializes this with changes to profiles and roles.
    pub fn read(paths: &Paths) -> Result<Option<Self>, ApiError> {
        if paths.runner.join("roles.json").symlink_metadata().is_ok() {
            return Ok(None);
        }
        let Some(parent) = paths.runner.parent() else { return Ok(None) };
        let old = parent.join("runner");
        let meta = match old.symlink_metadata() {
            Ok(m) => m,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(ApiError::internal("previous Runner folder", e)),
        };
        if !meta.is_dir() || meta.uid() != nix::unistd::geteuid().as_raw() {
            return Err(invalid("The previous Runner folder must be a directory of your own, not a link."));
        }
        let list = crate::profiles::apply(&paths.profiles(), crate::profiles::Request::List {}, |_| false)?;
        if list["profiles"].as_array().is_none_or(|p| !p.is_empty()) {
            return Ok(None);
        }
        let Some(model) = read_one(&old.join("model"))?.filter(|s| !s.is_empty()) else { return Ok(None) };
        hub::parse_spec(&model)?;
        let context = read_one(&old.join("context"))?.and_then(|v| v.parse::<u32>().ok()).filter(|n| *n >= 16384);
        Ok(Some(Self { model, context }))
    }

    pub fn describe(&self, imported: bool) -> Value {
        json!({"previous_model":self.model,"previous_context":self.context,"imported":imported})
    }

    pub fn select(&self, inventory: &Value) -> Option<std::path::PathBuf> {
        let spec = hub::parse_spec(&self.model).ok()?;
        let mut candidates = Vec::new();
        let mut names = Vec::new();
        for m in inventory["models"].as_array()? {
            if m["repo"] != spec.repo || m["auxiliary"] != false {
                continue;
            }
            for f in m["files"].as_array()? {
                let name = f["relative_path"].as_str()?.to_owned();
                names.push(name.clone());
                candidates.push((name, m, f));
            }
        }
        let selected = hub::select(&names, spec.tag.as_deref()).ok()?;
        let mut path = None;
        let mut group = None;
        for part in selected {
            let mut matching = candidates.iter().filter(|(name, _, _)| *name == part);
            let (_, model, file) = matching.next()?;
            if matching.next().is_some() || model["complete"] != true {
                return None;
            }
            let key = model["path"].as_str()?;
            if group.is_some_and(|g| g != key) {
                return None;
            }
            group = Some(key);
            let current = Path::new(file["path"].as_str()?);
            if !current.is_absolute() || !current.symlink_metadata().ok()?.is_file() {
                return None;
            }
            if path.is_none() {
                if current != Path::new(key) {
                    return None;
                }
                path = Some(current.to_owned());
            }
        }
        path
    }

    pub fn save(&self, paths: &Paths, file: &Path) -> Result<crate::roles::Choices, ApiError> {
        if Self::read(paths)?.as_ref() != Some(self) {
            return Err(ApiError::new(Code::ProfileConflict, "The previous model, profiles or roles changed. Refresh first."));
        }
        let spec = hub::parse_spec(&self.model)?;
        let mut profile = json!({"schema":"dojo.runner.profile.v1","profile_id":"previous","name":self.model,
             "model":{"source":"hub","repo":spec.repo,"tag":spec.tag,"path":file},"server":{}});
        if let Some(tokens) = self.context {
            profile["server"]["context"] = json!({"mode":"fixed","tokens":tokens});
        }
        crate::profiles::apply(&paths.profiles(), crate::profiles::Request::Save { profile, base_revision: None }, |_| false)?;
        // Do not remove a saved profile on error. It remains available for manual assignment.
        crate::roles::Choices::default().edit(
            paths,
            &[],
            crate::roles::Request::Set {
                role: crate::roles::Role::Primary,
                profile_id: Some("previous".into()),
                endpoint_id: None,
                base_revision: Some(0),
            },
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{profile::Profile, roles};
    use std::fs;
    use std::os::unix::fs::symlink;

    fn setup(root: &Path) -> (Paths, Value) {
        let paths = Paths { runner: root.join("runner-control"), run: root.join("run") };
        let old = root.join("runner");
        fs::create_dir(&paths.runner).unwrap();
        fs::create_dir(&old).unwrap();
        fs::write(old.join("model"), "org/base:Q8_0\n").unwrap();
        fs::write(old.join("context"), "32768\n").unwrap();
        fs::write(old.join("fits"), "unrelated").unwrap();
        let name = "model-Q8_0.gguf";
        let path = root.join(name);
        fs::write(&path, "model").unwrap();
        let cached = json!({"models":[{"repo":"org/base","path":path,"complete":true,"auxiliary":false,"files":[{"path":path,"relative_path":name}]}]});
        (paths, cached)
    }

    #[test]
    fn keeps_the_old_files_and_sets_primary_once() {
        let root = tempfile::tempdir().unwrap();
        let (paths, cache) = setup(root.path());
        let before = Choice::read(&paths).unwrap().unwrap();
        let path = before.select(&cache).unwrap();
        let roles = before.save(&paths, &path).unwrap();
        assert_eq!(roles.roles.primary.unwrap().profile_id.as_deref(), Some("previous"));
        let (profile, doc) = Profile::document(&paths.profiles(), "previous").unwrap();
        assert_eq!(doc["model"]["repo"], "org/base");
        assert_eq!(doc["model"]["tag"], "Q8_0");
        assert_eq!(doc["server"]["context"]["tokens"], 32768);
        assert!(profile.model_path().is_file());
        assert_eq!(roles::Stored::load(&paths).get().unwrap().revision, 1);
        assert!(Choice::read(&paths).unwrap().is_none());
        for (file, original) in [("model", "org/base:Q8_0\n"), ("context", "32768\n"), ("fits", "unrelated")] {
            assert_eq!(fs::read_to_string(root.path().join("runner").join(file)).unwrap(), original);
        }
    }

    #[test]
    fn no_guess_from_incomplete_ambiguous_or_foreign_models() {
        let root = tempfile::tempdir().unwrap();
        let (paths, cache) = setup(root.path());
        let old = root.path().join("runner");
        fs::remove_file(old.join("context")).unwrap();
        let before = Choice::read(&paths).unwrap().unwrap();
        assert_eq!(before.context, None);
        for (key, value) in [("complete", json!(false)), ("repo", json!("org/other")), ("auxiliary", json!(true))] {
            let mut list = cache.clone();
            list["models"][0][key] = value;
            assert!(before.select(&list).is_none());
        }
        let mut list = cache.clone();
        list["models"][0]["files"][0]["relative_path"] = json!("sample-Q8_0-00001-of-00002.gguf");
        assert!(before.select(&list).is_none());
        let mut list = cache.clone();
        list["models"].as_array_mut().unwrap().push(cache["models"][0].clone());
        assert!(before.select(&list).is_none());
        fs::write(old.join("model"), "org/new:Q8_0").unwrap();
        assert!(before.save(&paths, &before.select(&cache).unwrap()).is_err());
        assert!(!paths.profiles().exists());
        fs::remove_file(old.join("model")).unwrap();
        symlink(old.join("fits"), old.join("model")).unwrap();
        assert!(Choice::read(&paths).is_err());
        fs::create_dir(paths.profiles()).unwrap();
        fs::write(paths.profiles().join("mine.json"), "{}").unwrap();
        assert!(Choice::read(&paths).unwrap().is_none());
    }
}
