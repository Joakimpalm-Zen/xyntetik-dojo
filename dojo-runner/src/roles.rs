//! Role choices are independent of running instances. An edit never restarts an open pane.
use crate::contract::{ApiError, Code, Endpoint};
use crate::profile::Profile;
use crate::setup::{Open, Paths, open_own, write_private};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::io::Read;

const SCHEMA: &str = "dojo.runner.roles.v1";

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Role {
    #[default]
    Primary,
    Helper,
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Harness {
    Pi,
    Deshi,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Target {
    pub profile_id: Option<String>,
    pub endpoint_id: Option<String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Bindings {
    pub primary: Option<Target>,
    pub helper: Option<Target>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Defaults {
    pub pi: Role,
    pub deshi: Role,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Choices {
    schema: String,
    pub revision: u64,
    pub roles: Bindings,
    pub harness_roles: Defaults,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, tag = "op", content = "params")]
pub enum Request {
    #[serde(rename = "role.list")]
    List {},
    #[serde(rename = "role.set")]
    Set { role: Role, profile_id: Option<String>, endpoint_id: Option<String>, base_revision: Option<u64> },
    #[serde(rename = "role.clear")]
    Clear { role: Role, base_revision: Option<u64> },
    #[serde(rename = "role.default")]
    Default { harness: Harness, role: Role, base_revision: Option<u64> },
}

fn invalid(why: &str) -> ApiError {
    ApiError::new(Code::InvalidRequest, why)
}
impl Default for Choices {
    fn default() -> Self {
        Self { schema: SCHEMA.into(), revision: 0, roles: Bindings::default(), harness_roles: Defaults::default() }
    }
}

impl Choices {
    fn targets(&self) -> impl Iterator<Item = &Target> {
        self.roles.primary.iter().chain(&self.roles.helper)
    }
    pub fn uses_profile(&self, id: &str) -> bool {
        self.targets().any(|t| t.profile_id.as_deref() == Some(id))
    }
    pub fn uses_endpoint(&self, id: &str) -> bool {
        self.targets().any(|t| t.endpoint_id.as_deref() == Some(id))
    }
    fn load(paths: &Paths) -> Result<Self, ApiError> {
        let file = match open_own(&paths.runner.join("roles.json"), Open::Look) {
            Ok(f) => f,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => return Err(ApiError::internal("roles.json", e)),
        };
        let mut bytes = Vec::new();
        file.take(crate::limits::LINE_MAX as u64 + 1).read_to_end(&mut bytes).map_err(|e| ApiError::internal("roles.json", e))?;
        if bytes.len() > crate::limits::LINE_MAX {
            return Err(invalid("roles.json is too large"));
        }
        let data: Self = serde_json::from_slice(&bytes).map_err(|e| ApiError::internal("roles.json", e))?;
        if data.schema != SCHEMA || data.targets().any(|t| t.profile_id.is_some() == t.endpoint_id.is_some()) {
            return Err(invalid("invalid roles.json"));
        }
        Ok(data)
    }

    pub fn edit(&self, paths: &Paths, endpoints: &[Endpoint], req: Request) -> Result<Self, ApiError> {
        let mut next = self.clone();
        let base = match req {
            Request::List {} => return Ok(next),
            Request::Set { role, profile_id, endpoint_id, base_revision } => {
                let target = match (profile_id, endpoint_id) {
                    (Some(id), None) => {
                        Profile::load(&paths.profiles(), &id)?;
                        Target { profile_id: Some(id), endpoint_id: None }
                    }
                    (None, Some(id)) => {
                        let endpoint = endpoints
                            .iter()
                            .find(|e| e.endpoint_id == id || e.name == id)
                            .ok_or_else(|| ApiError::new(Code::NotFound, "no such attached server"))?;
                        Target { profile_id: None, endpoint_id: Some(endpoint.endpoint_id.clone()) }
                    }
                    _ => return Err(invalid("choose one profile or attached server")),
                };
                match role {
                    Role::Primary => next.roles.primary = Some(target),
                    Role::Helper => next.roles.helper = Some(target),
                }
                base_revision
            }
            Request::Clear { role: Role::Primary, .. } => return Err(invalid("only Helper can be cleared")),
            Request::Clear { role: Role::Helper, base_revision } => {
                next.roles.helper = None;
                base_revision
            }
            Request::Default { harness, role, base_revision } => {
                match harness {
                    Harness::Pi => next.harness_roles.pi = role,
                    Harness::Deshi => next.harness_roles.deshi = role,
                }
                base_revision
            }
        };
        if base.is_some_and(|r| r != self.revision) {
            return Err(ApiError::new(Code::RoleConflict, "roles changed, read them again before saving"));
        }
        next.revision = self.revision.checked_add(1).ok_or_else(|| invalid("role revision limit reached"))?;
        write_private(&paths.runner.join("roles.json"), &json!(next).to_string()).map_err(|e| ApiError::internal("saving roles", e))?;
        Ok(next)
    }
}

/// Corrupt role records must not keep an owner from stopping an instance. Block edits that could
/// hide the problem or delete something still in use, and surface the error in status.
pub struct Stored(pub Result<Choices, ApiError>);
impl Default for Stored {
    fn default() -> Self {
        Self(Ok(Choices::default()))
    }
}
impl Stored {
    pub fn load(paths: &Paths) -> Self {
        Self(Choices::load(paths))
    }
    pub fn get(&self) -> Result<&Choices, ApiError> {
        self.0.as_ref().map_err(Clone::clone)
    }
    pub fn status(&self) -> Value {
        match &self.0 {
            Ok(data) => json!(data),
            Err(error) => json!({"error":error}),
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Resolve {
    pub role: Option<Role>,
    pub harness: Option<Harness>,
    pub base_revision: Option<u64>,
}
