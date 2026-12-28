//! Status snapshots and incremental subscriptions.
use super::*;

impl Supervisor {
    pub fn status(&self) -> Result<Value, ApiError> {
        let files = self.restart_files(true);
        let st = self.lock();
        st.open()?;
        Ok(self.status_of(&st, &files))
    }

    /// The roles, and beside them the state of the local override, which decides what Primary serves: a shell sees
    /// a toggle or a change of the file on the role, also without profiles or with an attached Primary.
    pub(super) fn roles_view(&self, st: &St, local: &Value) -> Value {
        let mut v = st.roles.status();
        v["local_override"] = json!({"state": local["state"]});
        v
    }

    fn status_of(&self, st: &St, files: &restart::Snapshot) -> Value {
        json!({
            "supervisor": self.info,
            "roles":self.roles_view(st, &files.local),
            "instances": self.list(st, files),
            "endpoints": st.endpoints,
            "operations": st.operations.iter().map(|o| &o.p).collect::<Vec<_>>(),
            "local_override": files.local,
        })
    }

    /// Give the whole status to `tell`, then every object that has changed since it was last told, until `tell`
    /// or `go_on` says no.
    ///
    /// What is compared is the state, so there is no queue to run full: a client that reads slowly misses what
    /// came in between, and never what holds now.
    pub fn watch(&self, topics: &[Topic], go_on: &dyn Fn() -> bool, tell: &mut dyn FnMut(Told) -> bool) -> Result<(), ApiError> {
        struct WatchGuard<'a> {
            sup: &'a Supervisor,
            telemetry: bool,
            machine: bool,
        }
        impl Drop for WatchGuard<'_> {
            fn drop(&mut self) {
                if self.telemetry || self.machine {
                    let mut st = self.sup.lock();
                    if self.telemetry {
                        st.telemetry_watchers = st.telemetry_watchers.saturating_sub(1);
                    }
                    if self.machine {
                        st.machine_watchers = st.machine_watchers.saturating_sub(1);
                    }
                    self.sup.changed.notify_all();
                }
            }
        }

        let watch_telemetry = topics.contains(&Topic::Telemetry);
        let watch_machine = topics.contains(&Topic::Machine);
        let _guard = {
            let mut st = self.lock();
            st.open()?;
            if watch_telemetry {
                st.telemetry_watchers += 1;
            }
            if watch_machine {
                st.machine_watchers += 1;
            }
            self.changed.notify_all();
            WatchGuard { sup: self, telemetry: watch_telemetry, machine: watch_machine }
        };
        if watch_machine {
            self.refresh_host_if_needed(true, self.limits.machine_poll_watching);
        } else if watch_telemetry {
            self.refresh_host_if_needed(false, self.limits.telemetry_memory_poll);
        }

        let mut files = self.restart_files(true);
        let mut st = self.lock();
        st.open()?;
        // Only the topics included in `status` start in `had`. Explicit `telemetry` and `machine` objects
        // are not part of `status`, so any that exist are sent right after the initial `First(status)`.
        let status_topics: Vec<Topic> =
            topics.iter().copied().filter(|t| matches!(t, Topic::Role | Topic::Instance | Topic::Operation | Topic::Endpoint)).collect();
        let (mut had, first) = (self.objects(&st, &status_topics, &files), self.status_of(&st, &files));
        drop(st);
        if !tell(Told::First(first)) {
            return Ok(());
        }
        loop {
            let now = loop {
                if topics.contains(&Topic::Instance) || topics.contains(&Topic::Role) {
                    files = self.restart_files(topics.contains(&Topic::Instance));
                }
                st = self.lock();
                if !go_on() || st.over {
                    return Ok(());
                }
                let now = self.objects(&st, topics, &files);
                if now.len() != had.len() || now.iter().any(|(k, v)| !had.get(k).is_some_and(|h| same(h, v))) {
                    break now;
                }
                drop(self.wait(st, Duration::from_secs(1)));
            };
            drop(st);
            // The final component of an event ID is a sequence number, not a string sort key.
            let mut ordered: Vec<_> = now.iter().collect();
            if topics.contains(&Topic::Event) {
                ordered.sort_by_key(|((topic, id), _)| {
                    (
                        *topic,
                        if *topic == Topic::Event {
                            id.rsplit('-').next().and_then(|n| n.parse::<u64>().ok()).unwrap_or_default()
                        } else {
                            0
                        },
                    )
                });
            }
            for (key, v) in ordered {
                if !had.get(key).is_some_and(|h| same(h, v)) && !tell(Told::Changed(key.0, v.clone())) {
                    return Ok(());
                }
            }
            for (topic, id) in had.keys().filter(|k| !now.contains_key(*k)) {
                if !tell(Told::Removed(*topic, id.clone())) {
                    return Ok(());
                }
            }
            had = now;
        }
    }

    fn objects(&self, st: &St, topics: &[Topic], files: &restart::Snapshot) -> BTreeMap<(Topic, String), Value> {
        let mut all = BTreeMap::new();
        for topic in topics {
            match topic {
                Topic::Role => {
                    all.insert((*topic, "roles".to_string()), self.roles_view(st, &files.local));
                }
                Topic::Instance => all.extend(self.list(st, files).into_iter().map(|i| ((*topic, i.instance_id.clone()), json!(i)))),
                Topic::Operation => all.extend(st.operations.iter().map(|o| ((*topic, o.p.operation_id.clone()), json!(o.p)))),
                Topic::Endpoint => all.extend(st.endpoints.iter().map(|e| ((*topic, e.endpoint_id.clone()), json!(e)))),
                Topic::Telemetry => {
                    for i in st.instances.iter() {
                        all.insert((*topic, i.p.instance_id.clone()), json!(self.telemetry_view_for_instance(st, i)));
                    }
                    for e in &st.endpoints {
                        all.insert((*topic, e.endpoint_id.clone()), json!(self.telemetry_view_for_endpoint(st, e)));
                    }
                }
                Topic::Turn => {
                    for i in st.instances.iter() {
                        for (_, t) in &i.turns {
                            all.insert((*topic, t.request_id.clone()), json!(t));
                        }
                    }
                    for et in st.endpoint_telemetry.values() {
                        for (_, t) in &et.turns {
                            all.insert((*topic, t.request_id.clone()), json!(t));
                        }
                    }
                }
                Topic::Event => {
                    for i in st.instances.iter() {
                        for (_, ev) in &i.events {
                            all.insert((*topic, ev.event_id.clone()), json!(ev));
                        }
                    }
                    for et in st.endpoint_telemetry.values() {
                        for (_, ev) in &et.events {
                            all.insert((*topic, ev.event_id.clone()), json!(ev));
                        }
                    }
                }
                Topic::Machine => {
                    let active_pids = Self::local_pids(st);
                    all.insert((*topic, "machine".to_string()), json!(st.machine_tracker.machine_view(&active_pids)));
                }
            }
        }
        all
    }
}
