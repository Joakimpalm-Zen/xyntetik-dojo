//! Switch roles in place and roll back a failed replacement.
use super::*;

impl Supervisor {
    /// Switch `role` to `profile_id` when both servers do not fit at once (`role.switch`): wait for the old server's
    /// panes and its turns, stop it, start the new one, and change the role only when that serves. When the new one
    /// cannot start, the old one is started again on its port and the role stays. `instance_id` and
    /// `profile_revision`, when given, are what the asker saw: a switch is not made of anything else.
    pub fn role_switch(self: &Arc<Self>, ask: SwitchAsk, by: StartedBy) -> Result<Operation, ApiError> {
        use crate::roles::Role;
        let mut st = self.lock();
        st.open()?;
        let roles = st.roles.get()?.clone();
        if ask.base_revision.is_some_and(|r| r != roles.revision) {
            return Err(ApiError::new(Code::RoleConflict, "the roles changed. Refresh before switching"));
        }
        if let Some(sw) = &st.switching {
            return Err(ApiError::new(Code::Busy, "another role switch runs").retryable().with("operation_id", sw.op.clone()));
        }
        let new = Profile::load(&self.paths.profiles(), &ask.profile_id)?;
        if ask.profile_revision.is_some_and(|r| r != new.revision) {
            return Err(ApiError::new(Code::ProfileConflict, format!("profile {} changed since it was shown. Look again", ask.profile_id))
                .with("profile", ask.profile_id.as_str()));
        }
        let (target, other) = match ask.role {
            Role::Primary => (roles.roles.primary.clone(), roles.roles.helper.clone()),
            Role::Helper => (roles.roles.helper.clone(), roles.roles.primary.clone()),
        };
        if ask.role == Role::Primary && !matches!(crate::local::read(&self.paths), crate::local::Found::Absent) {
            return Err(ApiError::new(
                Code::InvalidRequest,
                "Primary serves the local override, not its profile. Turn the override off first",
            ));
        }
        let old_profile = target.as_ref().and_then(|t| t.profile_id.clone());
        if old_profile.as_deref() == Some(ask.profile_id.as_str()) {
            return Err(ApiError::new(Code::InvalidRequest, format!("{} is the role's profile already", ask.profile_id)));
        }
        let uses = |p: &str, i: &Inst| {
            i.p.profile.as_deref() == Some(p) && !i.serves_local && (i.running() || i.p.operation_id.is_some() || i.p.pause.is_some())
        };
        if let Some(i) = st.instances.iter().find(|i| uses(&ask.profile_id, i)) {
            return Err(ApiError::new(Code::Busy, format!("{} runs already as {}. Use role set", ask.profile_id, i.p.name)));
        }
        // The other role's server, or the new one, would be shared: it is not stopped, and it does not fit twice.
        let others = other.as_ref().and_then(|t| t.profile_id.clone());
        if others.is_some() && (others == old_profile || others.as_deref() == Some(ask.profile_id.as_str())) {
            return Err(ApiError::new(Code::Busy, "the other role uses that profile too. Change it first"));
        }
        let old = match &old_profile {
            None => None,
            Some(p) => {
                let all: Vec<usize> = st.instances.all.iter().filter(|(_, i)| uses(p, i)).map(|(at, _)| *at).collect();
                match all.as_slice() {
                    [] => None,
                    [at] => Some(*at),
                    _ => {
                        return Err(ApiError::new(
                            Code::Busy,
                            format!("more than one server runs {p}: which is the role's is not certain"),
                        ));
                    }
                }
            }
        };
        if let Some(asked) = &ask.instance_id {
            let now = old.map(|at| st.instances[at].p.instance_id.clone());
            if now.as_deref() != Some(asked.as_str()) {
                return Err(ApiError::new(Code::RoleConflict, "the role's server is another one now. Look again").with("instance_id", now));
            }
        }
        let old = match old {
            None => None,
            Some(at) => {
                self.may_stop_for_switch(&st, at)?;
                let i = &st.instances[at];
                let running = i.profile.clone().ok_or_else(|| ApiError::new(Code::Busy, format!("{} is not serving yet", i.p.name)))?;
                if ask.previous_started_at.as_ref().is_some_and(|t| i.p.started_at.as_ref() != Some(t)) {
                    return Err(ApiError::new(Code::RoleConflict, "the role's server was started again since it was shown. Look again")
                        .with("started_at", i.p.started_at.clone()));
                }
                Some(OldServer {
                    instance_id: i.p.instance_id.clone(),
                    profile: running,
                    port: i.p.port,
                    started_at: i.p.started_at.clone(),
                    pid: i.p.pid,
                    started_by: i.p.started_by,
                })
            }
        };
        let mut new_name = ask.profile_id.clone();
        let mut suffix = 2u64;
        while check_name(&new_name).is_err() || st.instances.named(&new_name).is_some() || st.endpoints.iter().any(|e| e.name == new_name) {
            new_name = alternate_name(&ask.profile_id, suffix);
            suffix += 1;
        }
        st.may_own(by)?;
        let p = self.enlist(&mut st, Kind::Switch, json!(ask.role).as_str().unwrap_or("primary").into(), false);
        st.switching = Some(Switching {
            profile_id: ask.profile_id.clone(),
            op: p.operation_id.clone(),
            role: ask.role,
            by,
            old: old.as_ref().map(|o| o.instance_id.clone()),
            new_name: new_name.clone(),
            new_instance: None,
            past_stop: false,
            port: None,
            children: vec![],
        });
        drop(st);
        self.changed.notify_all();
        let plan = SwitchPlan { role: ask.role, by, new, new_name, old, roles_revision: roles.revision };
        let (me, id) = (self.clone(), p.operation_id.clone());
        std::thread::spawn(move || {
            let result = me.switching(&id, &plan);
            let mut st = me.lock();
            // What it held goes, the old port with it, whatever the end.
            st.switching = None;
            let ended = result.map(|r| {
                if let Some(o) = st.op(&id) {
                    o.p.result = Some(r);
                }
                None
            });
            me.close(&mut st, &id, ended);
        });
        Ok(p)
    }

    /// Whether the switch may stop this server: one the app started and nobody took over, with one process that is
    /// known, not paused, and with nothing else to do.
    fn may_stop_for_switch(&self, st: &St, at: usize) -> Result<(), ApiError> {
        let i = &st.instances[at];
        if i.p.started_by != StartedBy::Desktop || i.p.owner_change.is_some() {
            let m = format!(
                "{} was started from a terminal, or a person kept it: the switch does not stop it. Stop it yourself, or use role set",
                i.p.name
            );
            return Err(ApiError::new(Code::InvalidRequest, m));
        }
        if i.orphan.is_some() || i.stuck {
            return Err(ApiError::new(Code::Orphan, format!("the process of {} is not known for certain", i.p.name)));
        }
        if i.p.pause.is_some() {
            return Err(ApiError::new(Code::Busy, format!("{} is paused. Resume or stop it first", i.p.name)));
        }
        if let Some(op) = st.operations.iter().find(|o| Some(&o.p.operation_id) == i.p.operation_id.as_ref() && !o.settled) {
            return Err(ApiError::new(Code::Busy, format!("another operation runs on {}", i.p.name))
                .with("operation_id", op.p.operation_id.clone()));
        }
        Ok(())
    }

    /// What must still hold before the old server is stopped, and up to the change of the role: the roles as they
    /// were, both profiles as they were, and the old one as it runs.
    fn switch_holds(&self, st: &St, plan: &SwitchPlan) -> Result<(), ApiError> {
        let roles = st.roles.get()?;
        if roles.revision != plan.roles_revision {
            return Err(ApiError::new(Code::RoleConflict, "the roles changed while the switch waited. Nothing was switched"));
        }
        if Profile::load(&self.paths.profiles(), &plan.new.profile_id).ok().as_ref() != Some(&plan.new) {
            return Err(ApiError::new(Code::ProfileConflict, format!("profile {} changed while the switch waited", plan.new.profile_id)));
        }
        if plan.role == crate::roles::Role::Primary && !matches!(crate::local::read(&self.paths), crate::local::Found::Absent) {
            return Err(ApiError::new(Code::InvalidRequest, "the local override appeared while the switch waited. Nothing was switched"));
        }
        if let Some(old) = &plan.old
            && Profile::load(&self.paths.profiles(), &old.profile.profile_id).ok().as_ref() != Some(&old.profile)
        {
            return Err(ApiError::new(
                Code::ProfileConflict,
                format!("profile {} changed, and is not what its server runs", old.profile.profile_id),
            ));
        }
        Ok(())
    }

    fn switch_phase(&self, st: &mut St, id: &str, phase: Phase, waiting_for: Vec<String>) {
        if let Some(o) = st.op(id)
            && (o.p.phase != phase || o.p.waiting_for != waiting_for)
        {
            (o.p.phase, o.p.waiting_for) = (phase, waiting_for);
            self.changed.notify_all();
        }
    }

    /// Wait for an operation of the switch's own to end.
    fn switch_await<'a>(&'a self, mut st: MutexGuard<'a, St>, op: &str) -> (MutexGuard<'a, St>, Option<Operation>) {
        loop {
            match st.op(op).map(|o| o.p.clone()) {
                Some(p) if p.phase.over() => return (st, Some(p)),
                None => return (st, None),
                Some(_) => st = self.wait(st, Duration::from_millis(50)),
            }
        }
    }

    fn switching(self: &Arc<Self>, id: &str, plan: &SwitchPlan) -> Result<Value, ApiError> {
        let mut result = json!({
            "role": plan.role,
            "from": plan.old.as_ref().map(|o| json!({"profile_id": o.profile.profile_id, "instance_id": o.instance_id, "port": o.port})),
            "to": {"profile_id": plan.new.profile_id, "profile_revision": plan.new.revision, "instance_id": null},
            "stop_operation": null, "start_operation": null, "restore_operation": null, "rollback": null,
        });
        // 1. The old server's panes and turns, then its stop, in the same hold as the last look.
        if let Some(old) = &plan.old {
            // The panes are waited for as long as they are busy; the turns as long as a stop waits for them.
            let mut draining: Option<Instant> = None;
            let mut st = self.lock();
            let stop = loop {
                if st.cancelled(id) || st.closing {
                    return Err(cancelled());
                }
                let at = st
                    .find(&old.instance_id)
                    .map_err(|_| ApiError::new(Code::RoleConflict, "the old server is gone. Nothing was switched"))?;
                self.switch_holds(&st, plan)?;
                self.may_stop_for_switch(&st, at)?;
                let i = &st.instances[at];
                if !i.running() || i.profile.as_ref() != Some(&old.profile) || i.p.started_at != old.started_at || i.p.pid != old.pid {
                    return Err(ApiError::new(Code::RoleConflict, "the old server is not what it was. Nothing was switched"));
                }
                let panes = Self::effective_busy_panes(&st, at);
                if !panes.is_empty() {
                    draining = None;
                    self.switch_phase(&mut st, id, Phase::Waiting, panes);
                    st = self.wait(st, Duration::from_millis(50));
                    continue;
                }
                let since = *draining.get_or_insert_with(Instant::now);
                let i = &st.instances[at];
                // An answer that came is no turn; one that did not come is not taken for idle.
                if i.missed >= self.limits.missed_polls {
                    return Err(ApiError::new(
                        Code::Unreachable,
                        format!("{} does not answer its health check. It is not taken for idle, and nothing was switched", i.p.name),
                    )
                    .retryable());
                }
                let idle = i.p.active_requests == Some(0) && i.fresh.is_some_and(|t| t >= since);
                if !idle {
                    if since.elapsed() >= self.limits.drain_timeout_default {
                        return Err(
                            ApiError::new(Code::DrainTimeout, format!("{} still had work. Nothing was switched", i.p.name)).retryable()
                        );
                    }
                    self.switch_phase(&mut st, id, Phase::Draining, vec!["active_requests".into()]);
                    st = self.wait(st, Duration::from_millis(50));
                    continue;
                }
                // Idle now, with nothing busy: the stop begins under this same hold, and its port is kept for a restore.
                let port = st.instances[at].port.take();
                let sw = st.switching.as_mut().expect("held");
                (sw.past_stop, sw.port) = (true, port);
                self.switch_phase(&mut st, id, Phase::Stopping, vec![]);
                match self.stop_at(&mut st, at, Kind::Stop, true, None, false) {
                    Ok(stop) => {
                        if let Some(sw) = st.switching.as_mut() {
                            sw.children.push(stop.operation_id.clone());
                        }
                        break stop;
                    }
                    Err(e) => {
                        // Nothing was stopped: the old one keeps its port, and the switch is as before its stop.
                        let sw = st.switching.as_mut().expect("held");
                        let port = sw.port.take();
                        sw.past_stop = false;
                        st.instances[at].port = port;
                        return Err(e);
                    }
                }
            };
            result["stop_operation"] = json!(stop.operation_id);
            let (back, ended) = self.switch_await(st, &stop.operation_id);
            st = back;
            match ended {
                Some(p) if p.phase == Phase::Done => {}
                other => {
                    // It may serve on. What was taken for it is given back.
                    if let (Ok(at), Some(port)) = (st.find(&old.instance_id), st.switching.as_mut().and_then(|sw| sw.port.take())) {
                        st.instances[at].port.get_or_insert(port);
                    }
                    let e = other.and_then(|p| p.error).unwrap_or_else(|| ApiError::new(Code::Internal, "the old server's stop was lost"));
                    return Err(e.with("stop_operation", stop.operation_id));
                }
            }
        } else {
            // Nothing to stop: one taken back, or a supervisor that ends, starts nothing late.
            let mut st = self.lock();
            if st.cancelled(id) || st.closing {
                return Err(cancelled());
            }
            if let Some(sw) = st.switching.as_mut() {
                sw.past_stop = true;
            }
        }
        // 2. The new one, under the profile that was shown.
        let mut st = self.lock();
        self.switch_phase(&mut st, id, Phase::Loading, vec![]);
        let started = match self.switch_holds(&st, plan) {
            Ok(()) => self.start_locked(&mut st, &plan.new_name, StartSource::Bound(&plan.new), None, plan.by),
            Err(e) => Err(e),
        };
        let failed = match started {
            Err(e) => Some((e, None)),
            Ok(op) => {
                if let Some(sw) = st.switching.as_mut() {
                    sw.new_instance = Some(op.target.clone());
                    sw.children.push(op.operation_id.clone());
                }
                result["start_operation"] = json!(op.operation_id);
                result["to"]["instance_id"] = json!(op.target);
                let (back, ended) = self.switch_await(st, &op.operation_id);
                st = back;
                match ended {
                    Some(p) if p.phase == Phase::Done => None,
                    other => Some((
                        other.and_then(|p| p.error).unwrap_or_else(|| ApiError::new(Code::Internal, "the new server's start was lost")),
                        Some(op.target),
                    )),
                }
            }
        };
        // 3. Only now the role, after one more look at all that must hold, and with what the new one runs.
        let committed = match &failed {
            Some(_) => None,
            None => {
                let new_id = result["to"]["instance_id"].as_str().unwrap_or_default().to_string();
                let runs = st
                    .find(&new_id)
                    .ok()
                    .is_some_and(|at| st.instances[at].profile.as_ref() == Some(&plan.new) && st.instances[at].p.state.answers());
                let set = crate::roles::Request::Set {
                    role: plan.role,
                    profile_id: Some(plan.new.profile_id.clone()),
                    endpoint_id: None,
                    base_revision: Some(plan.roles_revision),
                };
                let saved = match self.switch_holds(&st, plan) {
                    Err(e) => Err(e),
                    Ok(()) if !runs => Err(ApiError::new(Code::Exited, "the new server is not what was asked, or does not serve")),
                    Ok(()) => st.roles.get().and_then(|r| r.edit(&self.paths, &st.endpoints, set)),
                };
                match saved {
                    Ok(next) => {
                        st.roles = crate::roles::Stored(Ok(next));
                        self.changed.notify_all();
                        Some(())
                    }
                    Err(e) => {
                        // A role that was not saved leaves no new model serving in its place.
                        result["role_error"] = json!(e);
                        if let Ok(at) = st.find(&new_id) {
                            let stop = self.stop_at(&mut st, at, Kind::Stop, true, None, false)?;
                            if let Some(sw) = st.switching.as_mut() {
                                sw.children.push(stop.operation_id.clone());
                            }
                            let (back, ended) = self.switch_await(st, &stop.operation_id);
                            st = back;
                            if !ended.as_ref().is_some_and(|p| p.phase == Phase::Done) {
                                // The new one may serve on: the old one is not started beside it.
                                let why = ended
                                    .and_then(|p| p.error)
                                    .unwrap_or_else(|| ApiError::new(Code::Internal, "the new server's stop was lost"));
                                (result["rollback"], result["cleanup_error"]) = (json!("failed"), json!(why));
                                return Err(e.with("switch", result));
                            }
                        }
                        drop(st);
                        return self.switch_back(id, plan, e, result);
                    }
                }
            }
        };
        if committed.is_some() {
            return Ok(result);
        }
        let (e, _) = failed.expect("failed");
        drop(st);
        self.switch_back(id, plan, e, result)
    }

    /// The new one did not serve, or the role could not be saved: the old one is started again with its profile, on
    /// its port, and the switch ends failed with why, and with how the restore went.
    fn switch_back(self: &Arc<Self>, id: &str, plan: &SwitchPlan, why: ApiError, mut result: Value) -> Result<Value, ApiError> {
        let Some(old) = &plan.old else {
            result["rollback"] = json!("nothing_to_restore");
            return Err(why.with("switch", result));
        };
        let mut st = self.lock();
        self.switch_phase(&mut st, id, Phase::Loading, vec![]);
        let restored = (|| {
            let at = st.find(&old.instance_id)?;
            if Profile::load(&self.paths.profiles(), &old.profile.profile_id).ok().as_ref() != Some(&old.profile) {
                return Err(ApiError::new(
                    Code::ProfileConflict,
                    format!("profile {} changed, and is not restored as something else", old.profile.profile_id),
                ));
            }
            // Its port was kept: the restore has it, or says why not.
            if let Some(port) = st.switching.as_mut().and_then(|sw| sw.port.take()) {
                st.instances[at].port = Some(port);
            }
            let name = st.instances[at].p.name.clone();
            // It is started again as it was: its profile, its port, and its owner, whoever asked for the switch.
            let op = self.start_locked(&mut st, &name, StartSource::Bound(&old.profile), old.port, old.started_by)?;
            if let Some(sw) = st.switching.as_mut() {
                sw.children.push(op.operation_id.clone());
            }
            Ok(op)
        })();
        let restore = match restored {
            Err(e) => Err(e),
            Ok(op) => {
                result["restore_operation"] = json!(op.operation_id);
                let (back, ended) = self.switch_await(st, &op.operation_id);
                st = back;
                match ended {
                    Some(p) if p.phase == Phase::Done => Ok(()),
                    other => Err(other.and_then(|p| p.error).unwrap_or_else(|| ApiError::new(Code::Internal, "the restore was lost"))),
                }
            }
        };
        drop(st);
        match restore {
            Ok(()) => result["rollback"] = json!("restored"),
            Err(e) => {
                result["rollback"] = json!("failed");
                result["restore_error"] = json!(e);
            }
        }
        Err(why.with("switch", result))
    }
}
