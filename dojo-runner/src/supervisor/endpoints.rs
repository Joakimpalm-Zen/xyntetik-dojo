//! Attach and monitor external loopback servers.
use super::*;

impl Supervisor {
    // ---------------------------------------------------------------- endpoints

    /// Add a server somebody else runs. It is looked at and never touched.
    pub fn endpoint_add(&self, url: &str, name: Option<&str>) -> Result<Endpoint, ApiError> {
        let addr = parse_url(url)?;
        name.map_or(Ok(()), check_name)?;
        let seen = sample_endpoint(probe::identify(addr, self.limits.health_timeout));
        let ep_health = if seen.as_ref().and_then(|s| s.server.as_deref()) == Some("runner") {
            probe::health(addr, self.limits.health_timeout).ok()
        } else {
            None
        };
        let mut st = self.lock();
        st.open()?;
        let url = format!("http://{addr}");
        if let Some(e) = st.endpoints.iter().find(|e| e.url == url) {
            return Ok(e.clone());
        }
        let pid = seen.as_ref().and_then(|s| s.pid);
        if let Some(i) = st.instances.iter().find(|i| i.p.url_here.as_ref() == Some(&url) || (pid.is_some() && i.p.pid == pid)) {
            return Err(ApiError::new(Code::InvalidRequest, format!("that is {}, which Dojo started itself", i.p.name)));
        }
        let name = name.map_or_else(|| addr.to_string(), str::to_string);
        if st.find(&name).is_ok() || st.endpoints.iter().any(|e| e.name == name) {
            return Err(ApiError::new(Code::InvalidRequest, format!("the name {name} is taken")));
        }
        let id = self.id(&mut st, "e");
        let mut e = blank_endpoint(id.clone(), name, url);
        let mut et = EndpointTelemetry::default();
        look_with_telemetry(&mut e, &mut et, seen, ep_health);
        st.endpoints.push(e.clone());
        st.endpoint_telemetry.insert(id, et);
        self.sync_conditions(&mut st);
        self.save_or_say(&st);
        self.changed.notify_all();
        Ok(e)
    }

    pub fn endpoint_remove(&self, who: &str) -> Result<(), ApiError> {
        let mut st = self.lock();
        st.open()?;
        let roles = st.roles.get()?;
        if st.endpoints.iter().any(|e| (e.endpoint_id == who || e.name == who) && roles.uses_endpoint(&e.endpoint_id)) {
            return Err(ApiError::new(Code::Busy, "an active role refers to this endpoint"));
        }
        let removed_ids: Vec<String> =
            st.endpoints.iter().filter(|e| e.endpoint_id == who || e.name == who).map(|e| e.endpoint_id.clone()).collect();
        if removed_ids.is_empty() {
            return Err(ApiError::new(Code::NotFound, format!("no attached server {who}")));
        }
        st.endpoints.retain(|e| e.endpoint_id != who && e.name != who);
        for id in removed_ids {
            st.endpoint_telemetry.remove(&id);
        }
        self.save_or_say(&st);
        self.changed.notify_all();
        Ok(())
    }

    pub(super) fn watch_endpoints(self: Arc<Self>) {
        loop {
            let all: Vec<(String, String)> = {
                let st = self.lock();
                if st.over {
                    return;
                }
                st.endpoints.iter().map(|e| (e.endpoint_id.clone(), e.url.clone())).collect()
            };
            for (id, url) in all {
                let addr = parse_url(&url).ok();
                let seen = sample_endpoint(addr.and_then(|a| probe::identify(a, self.limits.health_timeout)));
                let ep_health = match (&addr, seen.as_ref().and_then(|s| s.server.as_deref())) {
                    (Some(a), Some("runner")) => probe::health(*a, self.limits.health_timeout).ok(),
                    _ => None,
                };
                {
                    let mut st = self.lock();
                    let st_ref = &mut *st;
                    if let Some(e) = st_ref.endpoints.iter_mut().find(|e| e.endpoint_id == id) {
                        let mut et = st_ref.endpoint_telemetry.remove(&id).unwrap_or_default();
                        look_with_telemetry(e, &mut et, seen, ep_health);
                        st_ref.endpoint_telemetry.insert(id, et);
                    }
                    self.sync_conditions(&mut st);
                }
                self.changed.notify_all();
            }
            let until = Instant::now() + self.limits.endpoint_poll;
            while let Some(left) = until.checked_duration_since(Instant::now()) {
                let st = self.lock();
                if st.over {
                    return;
                }
                drop(self.wait(st, left));
            }
        }
    }
}

pub(super) fn blank_endpoint(endpoint_id: String, name: String, url: String) -> Endpoint {
    Endpoint {
        endpoint_id,
        name,
        url,
        origin: "attached".into(),
        reachable: false,
        server: None,
        runner_version: None,
        resident_model: None,
        context: None,
        slots: None,
        checked_at: None,
    }
}

/// Called before locking supervisor state, both on attach and on every endpoint poll.
fn sample_endpoint(mut seen: Option<probe::Identity>) -> Option<probe::Identity> {
    if let Some(identity) = &mut seen {
        identity.pid = identity.pid.filter(|pid| process::alive(*pid));
    }
    seen
}

pub(super) fn look_with_telemetry(e: &mut Endpoint, et: &mut EndpointTelemetry, seen: Option<probe::Identity>, health: Option<Health>) {
    let ts = now();
    e.checked_at = Some(ts.clone());
    e.reachable = seen.is_some();
    // What was known of a server that is gone for the moment stays.
    if let Some(s) = seen {
        let is_runner = s.server.as_deref() == Some("runner");
        (e.server, e.runner_version, e.resident_model, e.context, e.slots) = (s.server, s.version, s.model, s.context, s.slots);
        let generation = health.as_ref().and_then(|h| h.load_generation);
        let replaced = et.pid != s.pid || !is_runner;
        if replaced || (generation.is_some() && et.load_generation != generation) {
            et.recent_turn_summaries.clear();
            et.footprint_bytes = None;
            et.live_slots.clear();
            et.busy_slots = None;
            et.active_requests = None;
        }
        if replaced || generation.is_some() {
            et.load_generation = generation;
        }
        et.pid = s.pid;
        et.tool_protocol = if is_runner && e.resident_model.is_some() { s.tool_protocol } else { None };
        if is_runner {
            et.caps_at = Some(ts.clone());
        }
        if let Some(h) = health {
            et.missed = 0;
            et.health_at = Some(ts);
            et.active_requests = h.active_requests;
            let raw_busy = h.active_requests.unwrap_or(h.requests.len() as u64).max(h.requests.len() as u64);
            et.busy_slots = Some(e.slots.map_or(raw_busy, |tot| raw_busy.min(tot)));
            et.live_slots = h.requests;
            et.footprint_bytes = h.phys_footprint_bytes.or(et.footprint_bytes);
        } else if is_runner {
            et.missed = et.missed.saturating_add(1);
        }
    } else {
        et.missed = et.missed.saturating_add(1);
        et.pid = None;
        et.live_slots.clear();
        et.active_requests = None;
    }
}

pub(super) fn parse_url(url: &str) -> Result<SocketAddr, ApiError> {
    let bad = |why: &str| ApiError::new(Code::InvalidRequest, format!("{url}: {why}"));
    let rest = url.strip_prefix("http://").ok_or_else(|| bad("an address begins with http://"))?;
    let rest = rest.strip_suffix('/').unwrap_or(rest);
    let (host, port) = rest.rsplit_once(':').ok_or_else(|| bad("it has no port"))?;
    let port = port.parse().ok().filter(|p| *p > 0).ok_or_else(|| bad("it has no port"))?;
    let ip = crate::http::loopback(host).ok_or_else(|| bad("only a server on this machine can be added, or one behind a forward to it"))?;
    Ok(SocketAddr::from((ip, port)))
}
