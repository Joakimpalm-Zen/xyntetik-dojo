#[cfg(unix)]
#[test]
fn scripted_worker() {
    let result = std::process::Command::new("python3")
        .arg("tests/worker.py")
        .env("DESHI_BIN", env!("CARGO_BIN_EXE_deshi"))
        .status()
        .unwrap();
    assert!(result.success());
}
