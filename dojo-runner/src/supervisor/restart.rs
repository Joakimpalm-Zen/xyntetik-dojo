//! Restart hints are advisory. A launch still reads and validates the files afresh.
use super::*;
use crate::local::{Found, Stamp, stamp};

#[derive(Default)]
pub(super) struct Cache {
    selected: Option<Selection>,
    profiles: BTreeMap<String, (Stamp, Arc<Profile>)>,
}

struct Selection {
    stamps: [Stamp; 2],
    checked: Instant,
    path: Option<PathBuf>,
}

pub(super) struct Snapshot {
    pub selected: Option<PathBuf>,
    pub profiles: BTreeMap<String, Arc<Profile>>,
    pub local: Value,
    pub digest: Option<String>,
}

impl Supervisor {
    /// Capture the small set of relevant names, release St, then do all filesystem work.
    /// The cache mutex is never acquired with the supervisor mutex held.
    pub(super) fn restart_files(&self, instances: bool) -> Snapshot {
        let (running, names) = if instances {
            let st = self.lock();
            let live = || st.instances.iter().filter(|i| i.child.is_some());
            (live().next().is_some(), live().filter_map(|i| i.p.profile.clone()).collect::<Vec<_>>())
        } else {
            (false, Vec::new())
        };
        let local = self.local_seen.get(&self.paths);
        let digest = match &local.0 {
            Found::Active(o) => Some(o.digest.clone()),
            _ => None,
        };
        let mut files = Snapshot { local: crate::local::status_of(&self.paths, local), digest, selected: None, profiles: BTreeMap::new() };
        if !running {
            return files;
        }
        let mut cache = self.restart_cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(env) = self.env.get() {
            let stamps = || [stamp(&self.paths.selected()), stamp(&self.paths.versions())];
            let before = stamps();
            // The selection and installs invalidate immediately. Also follow changes to PATH
            // executables and nested symlinks, with at most one rescan per second.
            if let Some(previous) = &cache.selected
                && previous.stamps == before
                && previous.checked.elapsed() < Duration::from_secs(1)
            {
                files.selected = previous.path.clone();
            } else {
                files.selected = setup::select_binary(&self.paths, env.get(std::ffi::OsStr::new("PATH")).map(|p| p.as_os_str())).ok();
                cache.selected =
                    (before == stamps()).then(|| Selection { stamps: before, checked: Instant::now(), path: files.selected.clone() });
            }
        }
        let dir = self.paths.profiles();
        cache.profiles.retain(|name, _| names.contains(name));
        for id in names {
            if !plain_name(&id) {
                continue;
            }
            let file = dir.join(format!("{id}.json"));
            let before = stamp(&file);
            if let Some((saved, profile)) = cache.profiles.get(&id)
                && *saved == before
            {
                files.profiles.insert(id, profile.clone());
            } else {
                cache.profiles.remove(&id);
                if let Ok(profile) = Profile::load(&dir, &id) {
                    let profile = Arc::new(profile);
                    if before.is_some() && before == stamp(&file) {
                        cache.profiles.insert(id.clone(), (before, profile.clone()));
                    }
                    files.profiles.insert(id, profile);
                }
            }
        }
        files
    }
}
