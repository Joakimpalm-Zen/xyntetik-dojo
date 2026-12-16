use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};

use crate::lsp_document::LspDocument;
use crate::lsp_process::LspProcess;
use crate::runner::{ToolDefinition, ToolFunctionDef};

/// The fixed language server names and their PATH-executable identities.
pub(crate) const SERVER_NAMES: [&str; 3] = ["rust-analyzer", "pyright-langserver", "clangd"];

/// Fixed selector keyed by language_id.
pub(crate) fn command_for_language(language_id: &str) -> Result<&'static [&'static str]> {
    match language_id {
        "rust" => Ok(&["rust-analyzer"]),
        "python" => Ok(&["pyright-langserver", "--stdio"]),
        "c" | "cpp" => Ok(&["clangd"]),
        _ => bail!("Unsupported language for LSP: {language_id}"),
    }
}

/// Per-server availability.
#[derive(Debug, PartialEq)]
pub(crate) struct ServerStatus {
    pub(crate) name: &'static str,
    pub(crate) executable: Option<PathBuf>,
}

/// Status of the three fixed servers.
#[derive(Debug, PartialEq)]
pub(crate) struct LspStatus {
    pub(crate) servers: Vec<ServerStatus>,
}

fn absolute_path_entries() -> Vec<PathBuf> {
    std::env::var_os("PATH")
        .map(|value| {
            std::env::split_paths(&value)
                .filter(|entry| entry.is_absolute() && !entry.as_os_str().is_empty())
                .collect()
        })
        .unwrap_or_default()
}

#[cfg(unix)]
fn is_executable_regular_file(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    let Ok(metadata) = std::fs::metadata(path) else { return false; };
    if !metadata.is_file() { return false; }
    metadata.permissions().mode() & 0o111 != 0
}

#[cfg(not(unix))]
fn is_executable_regular_file(path: &Path) -> bool {
    std::fs::metadata(path).map(|m| m.is_file()).unwrap_or(false)
}

/// Resolve an executable from absolute PATH entries, rejecting workspace
/// entries and binaries whose canonical target is inside the workspace.
fn find_executable(program: &str, path_entries: &[PathBuf], workspace: &Path) -> Option<PathBuf> {
    for entry in path_entries {
        if !entry.is_absolute() { continue; }
        let entry_canonical = entry.canonicalize().unwrap_or_else(|_| entry.clone());
        if entry_canonical.starts_with(workspace) { continue; }
        let candidate = entry.join(program);
        if !is_executable_regular_file(&candidate) { continue; }
        let canonical_candidate = candidate.canonicalize().unwrap_or_else(|_| candidate.clone());
        if canonical_candidate.starts_with(workspace) { continue; }
        return Some(candidate);
    }
    None
}

/// Status of the three fixed servers without starting anything.
pub(crate) fn server_status(root: &Path, path_entries: &[PathBuf]) -> Result<LspStatus> {
    let workspace = root.canonicalize().context("Resolving workspace root")?;
    let mut servers = Vec::new();
    for &name in SERVER_NAMES.iter() {
        servers.push(ServerStatus {
            name,
            executable: find_executable(name, path_entries, &workspace),
        });
    }
    Ok(LspStatus { servers })
}

/// Status from the process environment.
pub(crate) fn lsp_status(root: &Path) -> Result<LspStatus> {
    server_status(root, &absolute_path_entries())
}

struct LspTool {
    path: String,
    line: Option<usize>,
    column: Option<usize>,
    method: Option<&'static str>,
}

fn parse_tool_args(tool_name: &str, args: &Value) -> Result<LspTool> {
    let object = args.as_object().context("Tool arguments must be a JSON object")?;
    let path = object
        .get("path")
        .and_then(|v| v.as_str())
        .context("Tool arguments must include a string 'path'")?
        .to_string();
    match tool_name {
        "lsp_definition" | "lsp_references" | "lsp_hover" => {
            let line = object.get("line").and_then(|v| v.as_u64()).unwrap_or(0);
            let column = object.get("column").and_then(|v| v.as_u64()).unwrap_or(0);
            if line == 0 || column == 0 {
                bail!("Tool '{tool_name}' requires positive integer 'line' and 'column'");
            }
            let method = match tool_name {
                "lsp_definition" => "textDocument/definition",
                "lsp_references" => "textDocument/references",
                _ => "textDocument/hover",
            };
            Ok(LspTool { path, line: Some(line as usize), column: Some(column as usize), method: Some(method) })
        }
        "lsp_diagnostics" => Ok(LspTool { path, line: None, column: None, method: None }),
        _ => bail!("Unsupported tool: {tool_name}"),
    }
}

/// Load, resolve and run a language server tool with a fresh process per call.
#[allow(dead_code)]
pub(crate) async fn run_lsp(root: &Path, tool_name: &str, args: &Value) -> Result<Value> {
    let call = parse_tool_args(tool_name, args)?;

    let document = LspDocument::load(root, Path::new(&call.path))?;
    let command = command_for_language(document.language_id)?;
    let root_canonical = root.canonicalize().context("Resolving workspace root")?;
    let executable = find_executable(command[0], &absolute_path_entries(), &root_canonical)
        .ok_or_else(|| anyhow::anyhow!("Language server '{}' not found on PATH", command[0]))?;

    let program = executable.as_path().to_str().context("Executable path is not valid UTF-8")?;
    let mut process = LspProcess::start(program, &command[1..], root).await?;

    let result = match call.method {
        Some(method) => {
            let line = call.line.unwrap();
            let column = call.column.unwrap();
            let position = document.position(line, column)?;
            process.query_position(&document, method, position).await?
        }
        None => process.diagnostics(&document).await?,
    };

    Ok(result)
}

fn tool_definition(name: &str, description: &str, parameters: Value) -> ToolDefinition {
    ToolDefinition {
        tool_type: "function".into(),
        function: ToolFunctionDef {
            name: name.into(),
            description: description.into(),
            parameters,
        },
    }
}

fn query_position_parameters() -> Value {
    json!({
        "type": "object",
        "properties": {
            "path": {
                "type": "string",
                "description": "Workspace-relative or absolute in-workspace path to the file"
            },
            "line": {
                "type": "integer",
                "minimum": 1,
                "description": "One-based line number of the position"
            },
            "column": {
                "type": "integer",
                "minimum": 1,
                "description": "One-based column in Unicode characters"
            },
        },
        "required": ["path", "line", "column"],
    })
}

/// Tool definitions for the language-server tools: definition, references, hover and diagnostics.
#[allow(dead_code)]
pub(crate) fn tool_definitions() -> Vec<ToolDefinition> {
    vec![
        tool_definition(
            "lsp_definition",
            "Find the definition of the symbol at the given one-based Unicode character position (line and column, both starting at 1) in a workspace file.",
            query_position_parameters(),
        ),
        tool_definition(
            "lsp_references",
            "Find references to the symbol at the given one-based Unicode character position (line and column, both starting at 1) in a workspace file.",
            query_position_parameters(),
        ),
        tool_definition(
            "lsp_hover",
            "Get hover information for the symbol at the given one-based Unicode character position (line and column, both starting at 1) in a workspace file.",
            query_position_parameters(),
        ),
        tool_definition(
            "lsp_diagnostics",
            "Get diagnostics for a workspace file.",
            json!({
                "type": "object",
                "properties": {
                    "path": {
                        "type": "string",
                        "description": "Workspace-relative or absolute in-workspace path to the file"
                    },
                },
                "required": ["path"],
            }),
        ),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_executable(path: &Path) {
        std::fs::write(path, "#!/bin/sh\nexit 0\n").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut permissions = std::fs::metadata(path).unwrap().permissions();
            permissions.set_mode(0o755);
            std::fs::set_permissions(path, permissions).unwrap();
        }
    }

    fn test_environment() -> (tempfile::TempDir, PathBuf, PathBuf) {
        let parent = tempfile::tempdir().unwrap();
        let root = parent.path().join("root");
        let external = parent.path().join("bin");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(&external).unwrap();
        (parent, root, external)
    }

    #[test]
    fn command_for_language_selects_fixed_servers() {
        assert_eq!(command_for_language("rust").unwrap(), &["rust-analyzer"]);
        assert_eq!(command_for_language("python").unwrap(), &["pyright-langserver", "--stdio"]);
        assert_eq!(command_for_language("c").unwrap(), &["clangd"]);
        assert_eq!(command_for_language("cpp").unwrap(), &["clangd"]);
        assert!(command_for_language("go").is_err());
    }

    #[test]
    fn server_status_reports_availability_from_injected_path() {
        let (_parent, root, external) = test_environment();
        make_executable(&external.join("rust-analyzer"));
        make_executable(&external.join("clangd"));
        std::fs::write(external.join("pyright-langserver"), "#!/bin/sh\nexit 0\n").unwrap();

        let inner = root.join("bin");
        std::fs::create_dir_all(&inner).unwrap();
        make_executable(&inner.join("rust-analyzer"));

        let status = server_status(&root, &[external.clone(), inner]).unwrap();
        assert_eq!(status.servers.len(), 3);
        let rust = status.servers.iter().find(|s| s.name == "rust-analyzer").unwrap();
        let pyright = status.servers.iter().find(|s| s.name == "pyright-langserver").unwrap();
        let clangd = status.servers.iter().find(|s| s.name == "clangd").unwrap();
        assert_eq!(rust.executable.as_ref().unwrap(), &external.join("rust-analyzer"));
        assert!(pyright.executable.is_none());
        assert_eq!(clangd.executable.as_ref().unwrap(), &external.join("clangd"));
    }

    #[test]
    fn server_status_rejects_workspace_targeted_binaries() {
        let (_parent, root, external) = test_environment();
        let inner = root.join("bin");
        std::fs::create_dir_all(&inner).unwrap();
        make_executable(&inner.join("clangd"));
        let link = external.join("clangd");
        std::os::unix::fs::symlink(inner.join("clangd"), &link).unwrap();

        let status = server_status(&root, &[external.clone()]).unwrap();
        let clangd = status.servers.iter().find(|s| s.name == "clangd").unwrap();
        assert!(clangd.executable.is_none());
    }

    #[test]
    fn server_status_skips_relative_path_entries() {
        let (_parent, root, _external) = test_environment();
        let status = server_status(&root, &[PathBuf::from("relative/bin")]).unwrap();
        for server in &status.servers {
            assert!(server.executable.is_none());
        }
    }

    #[test]
    fn tool_definitions_carry_path_and_position_schemas() {
        let defs = tool_definitions();
        assert_eq!(defs.len(), 4);

        let mut query_names = Vec::new();
        for def in &defs {
            assert_eq!(def.tool_type, "function");
            let name = def.function.name.as_str();
            let params = &def.function.parameters;
            assert_eq!(params["type"], "object");
            assert_eq!(params["properties"]["path"]["type"], "string");
            if name == "lsp_diagnostics" {
                assert_eq!(params["required"], json!(["path"]));
                assert!(params["properties"].get("line").is_none());
                assert!(params["properties"].get("column").is_none());
                continue;
            }
            query_names.push(name.to_string());
            assert_eq!(params["required"], json!(["path", "line", "column"]));
            assert_eq!(params["properties"]["line"]["type"], "integer");
            assert_eq!(params["properties"]["line"]["minimum"], json!(1));
            assert_eq!(params["properties"]["column"]["type"], "integer");
            assert_eq!(params["properties"]["column"]["minimum"], json!(1));
            assert!(def.function.description.contains("one-based"));
            assert!(def.function.description.to_lowercase().contains("unicode"));
        }
        assert_eq!(query_names, ["lsp_definition", "lsp_references", "lsp_hover"]);
    }

    #[tokio::test]
    async fn run_lsp_rejects_invalid_arguments() {
        let root = tempfile::tempdir().unwrap();

        let err = run_lsp(root.path(), "lsp_unknown", &json!({"path": "a.rs"})).await.err().unwrap();
        assert!(err.to_string().contains("Unsupported tool"));

        let err = run_lsp(root.path(), "lsp_definition", &json!({"line": 1, "column": 1})).await.err().unwrap();
        assert!(err.to_string().contains("path"));

        let err = run_lsp(root.path(), "lsp_hover", &json!({"path": "a.rs", "line": 0, "column": 1})).await.err().unwrap();
        assert!(err.to_string().contains("positive"));

        let err = run_lsp(root.path(), "lsp_references", &json!({"path": "a.rs", "line": 1, "column": -2})).await.err().unwrap();
        assert!(err.to_string().contains("positive"));
    }
}
