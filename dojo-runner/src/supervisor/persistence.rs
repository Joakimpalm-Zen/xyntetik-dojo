//! Persist managed instances and recover their process identities.
use super::*;

impl Supervisor {
    // ------------------------------------------------------------------ records

    pub(super) fn save(&self, st: &St) -> std::io::Result<()> {
        #[cfg(test)]
        {
            let mut left = self.saves_left.lock().unwrap();
            *left = left.checked_sub(1).ok_or_else(|| std::io::Error::other("the disk of this test is full"))?;
        }
        let records = Records {
            schema: RECORDS_SCHEMA.into(),
            instances: st
                .instances
                .iter()
                .map(|i| Record {
                    instance_id: i.p.instance_id.clone(),
                    name: i.p.name.clone(),
                    profile: i.p.profile.clone(),
                    started_by: i.p.started_by,
                    owner_change: i.p.owner_change.clone(),
                    state: i.p.state,
                    fixed_port: i.fixed_port,
                    port: i.p.port,
                    pid: i.p.pid,
                    process_start: i.process_start.clone(),
                    binary: i.p.binary.clone(),
                    binary_checks: i.p.binary_checks.clone(),
                    runner_version: i.p.runner_version.clone(),
                    arguments: i.arguments.clone(),
                    environment_names: i.environment_names.clone(),
                    failure: i.p.failure.clone(),
                    pause: i.p.pause.clone(),
                    serves_local: i.serves_local,
                    local_digest: i.local_digest.clone(),
                    local_override: i.p.local_override.clone(),
                })
                .collect(),
            endpoints: st.endpoints.iter().map(|e| (e.endpoint_id.clone(), e.name.clone(), e.url.clone())).collect(),
        };
        setup::write_private(&self.paths.managed(), &serde_json::to_string_pretty(&records)?)
    }

    /// Save after a change that must not fail for it: a full disk stops no server.
    pub(super) fn save_or_say(&self, st: &St) {
        if let Err(e) = self.save(st) {
            self.events.write("record_not_written", json!({"error": e.to_string()}));
        }
    }

    pub(super) fn take_over(&self) {
        let path = self.paths.managed();
        let Ok(bytes) = setup::read_own(&path) else { return };
        let records = match serde_json::from_slice::<Records>(&bytes) {
            Ok(r) if r.schema == RECORDS_SCHEMA => r,
            _ => {
                // It may be the only trace of something. It is put aside and not written over.
                let _ = std::fs::rename(&path, path.with_extension("unreadable"));
                self.events.write("record_unreadable", json!({}));
                return;
            }
        };
        let mut st = self.lock();
        let until = Instant::now() + self.limits.orphan_wait;
        for r in records.instances {
            let mut i = Inst::new(r.instance_id, &r.name, r.started_by);
            i.p.profile = r.profile;
            i.p.runner_version = r.runner_version;
            i.p.binary = r.binary.clone();
            i.p.binary_checks = r.binary_checks;
            i.p.owner_change = r.owner_change;
            i.fixed_port = r.fixed_port;
            i.arguments = r.arguments;
            i.environment_names = r.environment_names;
            i.p.failure = r.failure;
            i.p.pause = r.pause;
            (i.serves_local, i.local_digest, i.p.local_override) = (r.serves_local, r.local_digest, r.local_override);
            i.p.state = State::Stopped;
            if let Some(pid) = r.pid {
                let was = Held::new(pid, r.process_start.clone(), r.binary.unwrap_or_default().into());
                while was.seen() != Seen::Gone && Instant::now() < until {
                    std::thread::sleep(Duration::from_millis(50));
                }
                let (code, message) = match was.seen() {
                    Seen::Gone => (Code::SupervisorEnded, "its supervisor ended, and it ended with it".into()),
                    Seen::It => (Code::Orphan, ORPHAN.into()),
                    // It may be there. This is the only trace of it, so it stays.
                    Seen::Unknown(why) => (Code::Orphan, format!("{ORPHAN}. Or it may have ended, which cannot be found out: {why}")),
                };
                i.p.failure = Some(Failure { code, message, exit_code: None, signal: None, log_tail: vec![] });
                if code == Code::Orphan {
                    (i.p.pid, i.p.port, i.process_start) = (Some(pid), r.port, r.process_start);
                    i.orphan = Some(was);
                    i.p.state = State::Failed;
                    // Its app is not here yet. If it does not come, what it started ends, as after any loss.
                    if i.is_the_apps() {
                        st.desktop = Some(Desktop { connections: 0, gone: Some(Instant::now()) });
                    }
                }
            } else if r.state == State::Failed {
                i.p.state = State::Failed;
            }
            st.instances.add(i);
        }
        for (endpoint_id, name, url) in records.endpoints {
            st.endpoint_telemetry.insert(
                endpoint_id.clone(),
                EndpointTelemetry { condition_code: "not_answering".into(), condition_since: now(), ..EndpointTelemetry::default() },
            );
            st.endpoints.push(blank_endpoint(endpoint_id, name, url));
        }
        self.sync_conditions(&mut st);
        self.save_or_say(&st);
    }
}
