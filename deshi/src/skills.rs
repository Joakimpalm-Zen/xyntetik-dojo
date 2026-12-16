use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone)]
pub struct Skill {
    pub name: String,
    pub description: String,
    pub body: String,
    pub path: PathBuf,
}

#[derive(Debug, Clone)]
pub struct PromptTemplate {
    pub name: String,
    pub description: String,
    pub body: String,
    pub path: PathBuf,
}

#[derive(Debug, Clone, Default)]
pub struct ResourcePack {
    pub skills: BTreeMap<String, Skill>,
    pub prompts: BTreeMap<String, PromptTemplate>,
}

impl ResourcePack {
    /// Discovers Markdown skills and prompt templates from standard user & project locations
    /// (`~/.dojo/skills`, `.dojo/skills`, `.claude/skills`, `~/.dojo/prompts`, `.dojo/prompts`,
    /// plus explicit `--skill` paths).
    pub fn discover(
        cwd: &Path,
        load_skills: bool,
        extra_skill_paths: &[PathBuf],
    ) -> Self {
        Self::discover_with_prompts(cwd, load_skills, extra_skill_paths, load_skills, &[])
    }

    /// Discovers Markdown skills and prompt templates with independent toggles and explicit paths
    /// (`--skill`, `--no-skills`, `--prompt-template`, `--no-prompt-templates`).
    pub fn discover_with_prompts(
        cwd: &Path,
        load_skills: bool,
        extra_skill_paths: &[PathBuf],
        load_prompts: bool,
        extra_prompt_paths: &[PathBuf],
    ) -> Self {
        let mut pack = Self::default();

        if load_skills {
            let mut skill_dirs = Vec::new();
            if let Some(home) = dirs::home_dir() {
                skill_dirs.push(home.join(".dojo").join("skills"));
                skill_dirs.push(home.join(".claude").join("skills"));
            }
            skill_dirs.push(cwd.join(".dojo").join("skills"));
            skill_dirs.push(cwd.join(".claude").join("skills"));

            for dir in skill_dirs {
                load_skills_from_path(&dir, &mut pack.skills);
            }
            for path in extra_skill_paths {
                load_skills_from_path(path, &mut pack.skills);
            }
        }

        if load_prompts {
            let mut prompt_dirs = Vec::new();
            if let Some(home) = dirs::home_dir() {
                prompt_dirs.push(home.join(".dojo").join("prompts"));
            }
            prompt_dirs.push(cwd.join(".dojo").join("prompts"));

            for dir in prompt_dirs {
                load_prompts_from_path(&dir, &mut pack.prompts);
            }
            for path in extra_prompt_paths {
                load_prompts_from_path(path, &mut pack.prompts);
            }
        }

        pack
    }

    /// Formats a compact skill catalog block for the frozen turn-0 system prompt.
    pub fn format_skills_catalog(&self) -> Option<String> {
        if self.skills.is_empty() {
            return None;
        }
        let mut out = String::from(
            "\n\n<available_skills>\nTo use a skill, call `read` on its SKILL.md path when relevant:\n",
        );
        for s in self.skills.values() {
            out.push_str(&format!(
                "- {} ({}): {}\n",
                s.name,
                s.path.display(),
                s.description
            ));
        }
        out.push_str("</available_skills>");
        Some(out)
    }

    /// Renders a discovered skill by name, substituting `$ARGUMENTS` and `$1..$9`.
    pub fn render_skill(&self, name: &str, raw_args: &str) -> Option<(String, String)> {
        let skill = self.skills.get(name)?;
        let expanded = substitute_args(&skill.body, raw_args);
        let rendered = format!(
            "<skill name=\"{}\">\n{}\n</skill>{}",
            skill.name,
            expanded.trim(),
            if raw_args.trim().is_empty() {
                String::new()
            } else {
                format!("\n\nUser request: {}", raw_args.trim())
            }
        );
        Some((format!("skill:{}", skill.name), rendered))
    }

    /// Renders a discovered prompt template by name, substituting `$ARGUMENTS` and `$1..$9`.
    pub fn render_prompt(&self, name: &str, raw_args: &str) -> Option<(String, String)> {
        let tpl = self.prompts.get(name)?;
        let rendered = substitute_args(&tpl.body, raw_args);
        Some((format!("prompt:{}", tpl.name), rendered))
    }

    /// Renders a skill or prompt template by name, substituting `$ARGUMENTS` and `$1..$9`.
    pub fn render_invocation(&self, name: &str, raw_args: &str) -> Option<(String, String)> {
        self.render_skill(name, raw_args)
            .or_else(|| self.render_prompt(name, raw_args))
    }

    /// Expands a leading `/skill:<name>`, `/prompt:<name>`, or `/<name>` invocation if it
    /// matches a discovered skill or prompt template.
    pub fn expand_slash_prompt(&self, input: &str) -> Option<(String, String)> {
        let trimmed = input.trim();
        let rest_slash = trimmed.strip_prefix('/')?;
        let mut parts = rest_slash.splitn(2, char::is_whitespace);
        let head = parts.next()?.trim();
        let args = parts.next().unwrap_or("").trim();
        if let Some(name) = head.strip_prefix("skill:") {
            self.render_skill(name, args)
        } else if let Some(name) = head.strip_prefix("prompt:") {
            self.render_prompt(name, args)
        } else {
            self.render_invocation(head, args)
        }
    }
}

fn load_skills_from_path(path: &Path, out: &mut BTreeMap<String, Skill>) {
    if path.is_file() {
        if let Some(skill) = parse_skill_file(path) {
            out.insert(skill.name.clone(), skill);
        }
        return;
    }
    let Ok(entries) = fs::read_dir(path) else {
        return;
    };
    for entry in entries.flatten() {
        let p = entry.path();
        if p.is_dir() {
            let skill_md = p.join("SKILL.md");
            if skill_md.is_file() {
                if let Some(skill) = parse_skill_file(&skill_md) {
                    out.insert(skill.name.clone(), skill);
                }
            }
        } else if p.extension().and_then(|e| e.to_str()) == Some("md") {
            if let Some(skill) = parse_skill_file(&p) {
                out.insert(skill.name.clone(), skill);
            }
        }
    }
}

fn load_prompts_from_path(path: &Path, out: &mut BTreeMap<String, PromptTemplate>) {
    if path.is_file() {
        if let Some(prompt) = parse_prompt_file(path) {
            out.insert(prompt.name.clone(), prompt);
        }
        return;
    }
    let Ok(entries) = fs::read_dir(path) else {
        return;
    };
    let mut paths: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
    paths.sort();
    for p in paths {
        if !p.is_file() || p.extension().and_then(|e| e.to_str()) != Some("md") {
            continue;
        }
        if let Some(prompt) = parse_prompt_file(&p) {
            out.insert(prompt.name.clone(), prompt);
        }
    }
}

fn parse_prompt_file(path: &Path) -> Option<PromptTemplate> {
    let raw = fs::read_to_string(path).ok()?;
    let (fm, body) = parse_frontmatter(&raw);
    let fallback_name = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("prompt")
        .to_string();
    let name = fm.get("name").cloned().unwrap_or(fallback_name);
    let description = fm
        .get("description")
        .cloned()
        .unwrap_or_else(|| first_nonempty_line(&body));
    Some(PromptTemplate {
        name,
        description,
        body,
        path: path.to_path_buf(),
    })
}

fn parse_skill_file(path: &Path) -> Option<Skill> {
    let raw = fs::read_to_string(path).ok()?;
    let (fm, body) = parse_frontmatter(&raw);
    let fallback_name = if path.file_name().and_then(|s| s.to_str()) == Some("SKILL.md") {
        path.parent()
            .and_then(|p| p.file_name())
            .and_then(|s| s.to_str())
            .unwrap_or("skill")
            .to_string()
    } else {
        path.file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("skill")
            .to_string()
    };
    let name = fm.get("name").cloned().unwrap_or(fallback_name);
    let description = fm
        .get("description")
        .cloned()
        .unwrap_or_else(|| first_nonempty_line(&body));
    Some(Skill {
        name,
        description,
        body,
        path: path.to_path_buf(),
    })
}

fn parse_frontmatter(raw: &str) -> (BTreeMap<String, String>, String) {
    let mut map = BTreeMap::new();
    let trimmed = raw.trim_start_matches('\u{feff}');
    if let Some(rest) = trimmed.strip_prefix("---\n").or_else(|| trimmed.strip_prefix("---\r\n")) {
        if let Some(end) = rest.find("\n---") {
            let header = &rest[..end];
            for line in header.lines() {
                if let Some((k, v)) = line.split_once(':') {
                    let key = k.trim().to_ascii_lowercase();
                    let val = v.trim().trim_matches('"').trim_matches('\'').to_string();
                    if !key.is_empty() && !val.is_empty() {
                        map.insert(key, val);
                    }
                }
            }
            let after = &rest[end + 4..];
            let body = after
                .strip_prefix('\r')
                .unwrap_or(after)
                .strip_prefix('\n')
                .unwrap_or(after)
                .to_string();
            return (map, body);
        }
    }
    (map, raw.to_string())
}

fn first_nonempty_line(text: &str) -> String {
    text.lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .map(|l| l.trim_start_matches('#').trim().chars().take(100).collect())
        .unwrap_or_else(|| "Custom skill".into())
}

fn substitute_args(template: &str, raw_args: &str) -> String {
    let mut out = template.replace("$ARGUMENTS", raw_args.trim());
    let parts: Vec<&str> = raw_args.split_whitespace().collect();
    for i in 1..=9 {
        let token = format!("${i}");
        let val = parts.get(i - 1).copied().unwrap_or("");
        out = out.replace(&token, val);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn discovers_skills_and_prompt_templates_with_frontmatter() {
        let dir = tempdir().unwrap();
        let skill_dir = dir.path().join(".dojo/skills/review");
        fs::create_dir_all(&skill_dir).unwrap();
        fs::write(
            skill_dir.join("SKILL.md"),
            "---\nname: review\ndescription: Review a diff carefully\n---\nCheck $1 for bugs.\n",
        )
        .unwrap();

        let prompt_dir = dir.path().join(".dojo/prompts");
        fs::create_dir_all(&prompt_dir).unwrap();
        fs::write(
            prompt_dir.join("fix.md"),
            "---\ndescription: Quick fix\n---\nFix $ARGUMENTS now.\n",
        )
        .unwrap();

        let pack = ResourcePack::discover(dir.path(), true, &[]);
        assert!(pack.skills.contains_key("review"));
        assert!(pack.prompts.contains_key("fix"));

        let cat = pack.format_skills_catalog().unwrap();
        assert!(cat.contains("review"));

        let (label, rendered) = pack.render_invocation("review", "src/main.rs").unwrap();
        assert_eq!(label, "skill:review");
        assert!(rendered.contains("Check src/main.rs for bugs."));

        let (plabel, prend) = pack.render_invocation("fix", "the borrow error").unwrap();
        assert_eq!(plabel, "prompt:fix");
        assert!(prend.contains("Fix the borrow error now."));
    }

    #[test]
    fn discovers_explicit_prompt_templates_independently_and_disambiguates_prefixes() {
        let dir = tempdir().unwrap();
        let skill_dir = dir.path().join(".dojo/skills/shared");
        fs::create_dir_all(&skill_dir).unwrap();
        fs::write(
            skill_dir.join("SKILL.md"),
            "---\nname: shared\ndescription: Skill version\n---\nSkill body $1.\n",
        )
        .unwrap();

        let extra_file = dir.path().join("custom.md");
        fs::write(
            &extra_file,
            "---\nname: shared\ndescription: Prompt version\n---\nPrompt body $ARGUMENTS.\n",
        )
        .unwrap();

        let extra_dir = dir.path().join("more-prompts");
        fs::create_dir_all(&extra_dir).unwrap();
        fs::write(
            extra_dir.join("greet.md"),
            "---\ndescription: Greeting\n---\nHello $1 from $2!\n",
        )
        .unwrap();

        // --no-skills with prompts still enabled loads explicit prompt file + dir.
        let prompts_only = ResourcePack::discover_with_prompts(
            dir.path(),
            false,
            &[],
            true,
            &[extra_file.clone(), extra_dir.clone()],
        );
        assert!(prompts_only.skills.is_empty());
        assert!(prompts_only.prompts.contains_key("shared"));
        assert!(prompts_only.prompts.contains_key("greet"));
        let (lbl, expanded) = prompts_only
            .expand_slash_prompt("/greet Alice Deshi")
            .unwrap();
        assert_eq!(lbl, "prompt:greet");
        assert_eq!(expanded.trim(), "Hello Alice from Deshi!");
        assert!(prompts_only.expand_slash_prompt("/tmp/file.rs").is_none());

        // --no-prompt-templates with skills enabled loads only skills.
        let skills_only = ResourcePack::discover_with_prompts(
            dir.path(),
            true,
            &[],
            false,
            &[extra_file.clone(), extra_dir.clone()],
        );
        assert!(skills_only.skills.contains_key("shared"));
        assert!(skills_only.prompts.is_empty());

        // When both exist under the same name, /skill:shared and /prompt:shared target each cleanly.
        let both = ResourcePack::discover_with_prompts(
            dir.path(),
            true,
            &[],
            true,
            &[extra_file],
        );
        let (slbl, sbody) = both.expand_slash_prompt("/skill:shared foo").unwrap();
        assert_eq!(slbl, "skill:shared");
        assert!(sbody.contains("Skill body foo."));
        let (plbl, pbody) = both.expand_slash_prompt("/prompt:shared foo bar").unwrap();
        assert_eq!(plbl, "prompt:shared");
        assert_eq!(pbody.trim(), "Prompt body foo bar.");
    }
}
