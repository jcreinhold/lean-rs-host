#![allow(clippy::expect_used, clippy::panic)]

#[path = "support/shipped_template.rs"]
mod shipped_template;

use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn cargo() -> String {
    std::env::var("CARGO").unwrap_or_else(|_| "cargo".to_owned())
}

fn template_target_debug() -> PathBuf {
    // One package-owned target lets Cargo reuse the template's outputs across test runs.
    Path::new(env!("CARGO_TARGET_TMPDIR"))
        .join("shipped-template")
        .join("debug")
}

fn exe_name(name: &str) -> String {
    let mut name = name.to_owned();
    if !std::env::consts::EXE_SUFFIX.is_empty() {
        name.push_str(std::env::consts::EXE_SUFFIX);
    }
    name
}

fn assert_success(output: Output, context: &str) -> String {
    assert!(
        output.status.success(),
        "{context} failed with status {}\nstdout:\n{}\nstderr:\n{}",
        output.status,
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr),
    );
    String::from_utf8(output.stdout).expect("test command stdout is valid UTF-8")
}

fn build_template() {
    let debug = template_target_debug();
    let output = Command::new(cargo())
        .args(["build", "--jobs", "1", "--manifest-path"])
        .arg("Cargo.toml")
        .current_dir(shipped_template::root())
        .args(["--bins", "--examples", "--target-dir"])
        .arg(debug.parent().expect("debug output has a target directory"))
        .output()
        .expect("cargo build for shipped-lean-crate template starts");
    assert_success(output, "template cargo build");
}

fn clean_loader_env_command(program: impl AsRef<OsStr>) -> Command {
    let mut command = Command::new(program);
    command.env_remove("LD_LIBRARY_PATH");
    command.env_remove("LD_PRELOAD");
    command.env_remove("DYLD_LIBRARY_PATH");
    command.env_remove("DYLD_FALLBACK_LIBRARY_PATH");
    command.env_remove("DYLD_INSERT_LIBRARIES");
    command.env_remove("SHIPPED_LEAN_CRATE_WORKER");
    command
}

#[test]
fn shipped_template_launches_with_clean_loader_environment() {
    build_template();
    let debug = template_target_debug();

    let output = clean_loader_env_command(debug.join(exe_name("shipped-lean-crate")))
        .output()
        .expect("stripped-loader-env shipped-lean-crate binary starts");
    let stdout = assert_success(output, "stripped-loader-env shipped-lean-crate binary");
    assert!(
        stdout.contains("answer=42"),
        "same-process template should call Lean export, stdout={stdout:?}",
    );

    let worker_example = debug.join("examples").join(exe_name("worker"));
    let sibling = debug.join(exe_name("shipped-lean-crate-worker"));
    assert!(sibling.is_file(), "the default worker is installed");
    let output = clean_loader_env_command(&worker_example)
        .output()
        .expect("stripped-loader-env shipped-lean-crate worker example starts");
    let stdout = assert_success(output, "stripped-loader-env shipped-lean-crate worker example");
    assert!(
        stdout.contains("worker host session opened"),
        "worker template should open through the app-owned child, stdout={stdout:?}",
    );

    let missing = debug.join(exe_name("shipped-lean-crate-worker-missing-override"));
    assert!(!missing.try_exists().expect("inspect dedicated missing worker path"));
    let output = clean_loader_env_command(&worker_example)
        .env("SHIPPED_LEAN_CRATE_WORKER", &missing)
        .output()
        .expect("env-override shipped-lean-crate worker example starts");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        !output.status.success(),
        "missing override must not fall back to the valid sibling"
    );
    assert!(
        stderr.contains(missing.to_str().expect("UTF-8 worker override path")),
        "worker startup diagnostic should name the rejected override, stderr={stderr:?}",
    );
    assert!(
        !String::from_utf8_lossy(&output.stdout).contains("worker host session opened"),
        "worker must not open on the rejected override",
    );
}
