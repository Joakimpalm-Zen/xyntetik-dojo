//! `contract/status.json` is the contract as both sides read it. The Swift tests read the same file, and the
//! two answers to a look, `look-none.json` and `look-refused.json`, which are this program's lines as it writes them.
use dojo_runner::contract::*;
use serde::{Serialize, de::DeserializeOwned};
use serde_json::{Value, json};

/// Reads every object of the list as `T` and gets the same JSON back: no name differs, and no field is left
/// out or added.
fn same<T: Serialize + DeserializeOwned>(list: &Value) {
    for v in list.as_array().unwrap() {
        let read: T = serde_json::from_value(v.clone()).unwrap_or_else(|e| panic!("{e}: {v}"));
        assert_eq!(&json!(read), v);
    }
}

#[test]
fn every_object_is_as_the_file_has_it() {
    let status: Value = serde_json::from_str(include_str!("contract/status.json")).unwrap();
    same::<SupervisorInfo>(&json!([status["supervisor"]]));
    same::<Instance>(&status["instances"]);
    same::<Endpoint>(&status["endpoints"]);
    same::<Operation>(&status["operations"]);
    let telemetry: Value = serde_json::from_str(include_str!("contract/telemetry.json")).unwrap();
    same::<dojo_runner::telemetry::TelemetryResponse>(&json!([telemetry]));
    let turns: Value = serde_json::from_str(include_str!("contract/turns.json")).unwrap();
    same::<dojo_runner::telemetry::TurnListResponse>(&json!([turns]));
    let events: Value = serde_json::from_str(include_str!("contract/events.json")).unwrap();
    same::<dojo_runner::telemetry::EventListResponse>(&json!([events]));
}

#[test]
fn a_field_from_a_later_version_is_ignored() {
    let status: Value = serde_json::from_str(include_str!("contract/status.json")).unwrap();
    let mut v = status["endpoints"][0].clone();
    v["colour"] = json!("red");
    let e: Endpoint = serde_json::from_value(v).unwrap();
    assert_eq!(json!(e), status["endpoints"][0]);
}

/// The app's look reads these two files as its fixtures. They are the lines this program writes, byte for byte:
/// the keys in the order of the alphabet, one line, with its end.
#[test]
fn the_answers_to_a_look_are_as_the_files_have_them() {
    let line = |r: Result<Value, ApiError>| format!("{}\n", answer(None, &r));
    assert_eq!(line(Ok(json!({"supervisor": null}))), include_str!("contract/look-none.json"));
    let refused: Value = serde_json::from_str(include_str!("contract/look-refused.json")).unwrap();
    let error: ApiError = serde_json::from_value(refused["error"].clone()).unwrap();
    assert_eq!(line(Err(error)), include_str!("contract/look-refused.json"));
}
