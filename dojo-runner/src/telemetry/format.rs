//! Plain text output for the controller CLI.
use super::*;

fn describe_measurement_bytes(m: &Measurement<u64>) -> String {
    match (m.state, m.value) {
        (MeasurementState::Unavailable, _) | (_, None) => {
            format!("Not available ({})", m.reason.as_deref().unwrap_or("unavailable"))
        }
        (MeasurementState::Stale, Some(v)) => format!("{} (stale)", format_gb_1024(v)),
        (MeasurementState::Estimated, Some(v)) => format!("{} (estimated)", format_gb_1024(v)),
        (MeasurementState::Measured, Some(v)) => format_gb_1024(v),
    }
}

pub fn describe_telemetry_item(v: &Value) -> String {
    let mut out = String::new();
    let name = v["name"].as_str().unwrap_or("-");
    let cond = v["condition"]["message"].as_str().unwrap_or("-");
    let code = v["condition"]["code"].as_str().unwrap_or("-");
    let slots = match (v["slots"]["busy"]["value"].as_u64(), v["slots"]["total"]["value"].as_u64()) {
        (Some(b), Some(t)) => format!("{b} of {t} slots busy"),
        _ => format!("slots: Not available ({})", v["slots"]["total"]["reason"].as_str().unwrap_or("unavailable")),
    };
    out += &format!("{name:<16} {cond} [{code}]  {slots}\n");
    for slot in v["live"].as_array().into_iter().flatten() {
        let idx = slot["slot"].as_u64().unwrap_or(0);
        let phase = slot["phase"].as_str().unwrap_or("-");
        if phase == "prefill" {
            let done = slot["prompt_done"].as_u64().unwrap_or(0);
            let total = slot["prompt_tokens"].as_u64().unwrap_or(0);
            out += &format!("                 slot {idx}: reading prompt, {} of {} tokens\n", comma_u64(done), comma_u64(total));
        } else {
            let gen_tok = slot["generated"].as_u64().unwrap_or(0);
            out += &format!("                 slot {idx}: {phase}, {} tokens\n", comma_u64(gen_tok));
        }
    }
    for bar in v["memory"]["bars"].as_array().into_iter().flatten() {
        let label = match bar["memory"].as_str().unwrap_or("memory") {
            "vram" => "VRAM (Live)",
            "unified" => "Unified (Live)",
            _ => "Host RAM (Live)",
        };
        if let Ok(total) = serde_json::from_value::<Measurement<u64>>(bar["total"].clone())
            && let Ok(this) = serde_json::from_value::<Measurement<u64>>(bar["this_runner"].clone())
            && let Ok(free) = serde_json::from_value::<Measurement<u64>>(bar["free"].clone())
        {
            out += &format!(
                "                 {label}: this {}, free {}, total {}\n",
                describe_measurement_bytes(&this),
                describe_measurement_bytes(&free),
                describe_measurement_bytes(&total)
            );
        }
    }
    if let Some(mf) = v["memory"]["model_file"].as_object()
        && let Some(sz) = mf.get("size_bytes").and_then(Value::as_u64)
        && let Some(in_mem_v) = mf.get("in_memory")
        && let Ok(in_mem) = serde_json::from_value::<Measurement<u64>>(in_mem_v.clone())
    {
        out += &format!(
            "                 Model file: {} of {} in memory, from disk\n",
            describe_measurement_bytes(&in_mem),
            format_gb_1024(sz)
        );
    }
    if let Some(msg) = v["memory"]["release"]["message"].as_str() {
        out += &format!("                 Release: {msg}\n");
    }
    out
}

pub fn describe_machine(m: &Value) -> String {
    let mut out = String::new();
    if let Ok(ram_avail) = serde_json::from_value::<Measurement<u64>>(m["ram_available_bytes"].clone())
        && let Ok(ram_tot) = serde_json::from_value::<Measurement<u64>>(m["ram_total_bytes"].clone())
    {
        out += &format!("computer RAM: {} available of {}\n", describe_measurement_bytes(&ram_avail), describe_measurement_bytes(&ram_tot));
    }
    match (m["load_1m"]["value"].as_f64(), m["cores"]["value"].as_u64()) {
        (Some(load), Some(cores)) => out += &format!("CPU load: {load:.2} ({cores} cores)\n"),
        _ => {
            let why = m["load_1m"]["reason"].as_str().unwrap_or("unavailable");
            out += &format!("CPU load: Not available ({why})\n");
        }
    }
    for g in m["gpus"].as_array().into_iter().flatten() {
        let idx = g["index"].as_u64().unwrap_or(0);
        let name = g["name"].as_str().unwrap_or("GPU");
        let util = match g["utilization_pct"]["value"].as_f64() {
            Some(u) => {
                let stale = if g["utilization_pct"]["state"] == "stale" { " (stale)" } else { "" };
                format!("{u:.0}%{stale}")
            }
            None => format!("Not available ({})", g["utilization_pct"]["reason"].as_str().unwrap_or("unavailable")),
        };
        let temp = match g["temperature_c"]["value"].as_f64() {
            Some(t) => format!("{t:.0} C"),
            None => format!("Not available ({})", g["temperature_c"]["reason"].as_str().unwrap_or("unavailable")),
        };
        out += &format!("GPU {idx} ({name}): use {util}, temp {temp}\n");
    }
    out
}

pub fn describe_telemetry(v: &Value) -> String {
    let mut out = String::new();
    let list = v["telemetry"].as_array().map(Vec::as_slice).unwrap_or(&[]);
    if list.is_empty() {
        out += "nothing is managed or attached\n";
    } else {
        for item in list {
            out += &describe_telemetry_item(item);
        }
    }
    if v["machine"].is_object() {
        out += &describe_machine(&v["machine"]);
    }
    out
}

pub fn describe_turn_item(v: &Value) -> String {
    let pane = v["pane_name"].as_str().unwrap_or("-");
    let at = v["ended_at"].as_str().unwrap_or("-");
    let reused = match v["prompt"]["reused_share"]["value"].as_f64() {
        Some(r) => format!("{:.0}% reused", r * 100.0),
        None => format!("Not available ({})", v["prompt"]["reused_share"]["reason"].as_str().unwrap_or("unavailable")),
    };
    let cause = match v["prompt"]["known_cause"].as_str() {
        Some(c) => format!(" ({c})"),
        None => String::new(),
    };
    let write_rate = match v["decode"]["tok_s"]["value"].as_f64() {
        Some(r) => format!("{r:.1} tok/s"),
        None => "Not available".into(),
    };
    let ttft = match v["waits"]["first_visible_user_s"]["value"].as_f64() {
        Some(s) => format!("first output {s:.2}s"),
        None => "first output Not available".into(),
    };
    format!("{at}  {pane:<12}  {reused}{cause}  writing {write_rate}  {ttft}  [{}]\n", v["request_id"].as_str().unwrap_or("-"))
}

pub fn describe_turns(v: &Value) -> String {
    let turns = v["turns"].as_array().map(Vec::as_slice).unwrap_or(&[]);
    if turns.is_empty() {
        return "no turns recorded\n".into();
    }
    let mut out = String::new();
    for t in turns {
        out += &describe_turn_item(t);
    }
    out
}

pub fn describe_event_item(v: &Value) -> String {
    let at = v["at"].as_str().unwrap_or("-");
    let pane = v["pane_name"].as_str().unwrap_or("-");
    let sev = v["severity"].as_str().unwrap_or("info");
    let code = v["code"].as_str().unwrap_or("-");
    let msg = v["message"].as_str().unwrap_or("-");
    let held = if v["held_by_harness"] == Value::Bool(true) { " [held by harness]" } else { "" };
    format!("{at}  {pane:<12}  {sev:<7}  {code}: {msg}{held}\n")
}

pub fn describe_events(v: &Value) -> String {
    let events = v["events"].as_array().map(Vec::as_slice).unwrap_or(&[]);
    if events.is_empty() {
        return "no reliability events\n".into();
    }
    let mut out = String::new();
    for e in events {
        out += &describe_event_item(e);
    }
    out
}
