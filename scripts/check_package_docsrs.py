#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import tomllib

from package_workspaces import BINDINGS, ORDER as CRATES, ROOT, package_workspaces


def crate_manifest(crate: str) -> pathlib.Path:
    return ROOT / "crates" / crate / "Cargo.toml"


def fail(message: str) -> None:
    print(f"package check: {message}", file=sys.stderr)
    raise SystemExit(1)


def run(
    command: list[str], *, env: dict[str, str] | None = None, capture: bool = False
) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            command,
            cwd=ROOT,
            env=env,
            text=True,
            stdout=subprocess.PIPE if capture else None,
            stderr=subprocess.PIPE if capture else None,
            check=True,
        )
    except subprocess.CalledProcessError as error:
        if error.stdout:
            sys.stdout.write(error.stdout)
        if error.stderr:
            sys.stderr.write(error.stderr)
        raise


def read_toml(path: pathlib.Path) -> dict:
    with path.open("rb") as fh:
        return tomllib.load(fh)


def check_docs_rs_metadata() -> str:
    root_manifest = read_toml(ROOT / "Cargo.toml")
    version = root_manifest["workspace"]["package"]["version"]

    for crate in CRATES:
        manifest = read_toml(crate_manifest(crate))
        metadata = manifest["package"].get("metadata", {})
        docs_rs = metadata.get("docs", {}).get("rs")
        if not docs_rs:
            fail(f"{crate} is missing [package.metadata.docs.rs]")
        if docs_rs.get("default-target") != "x86_64-unknown-linux-gnu":
            fail(f"{crate} must set docs.rs default-target to x86_64-unknown-linux-gnu")
        if docs_rs.get("targets") != []:
            fail(
                f"{crate} must set docs.rs targets = [] to avoid cross-target doc builds"
            )

    return version


def package_contents(version: str, package_dir: pathlib.Path) -> None:
    required = {
        "lean-rs-host-contract": [
            "Cargo.toml",
            "README.md",
            "src/lib.rs",
            "src/host_shim_abi.rs",
        ],
        "lean-rs-host-native": [
            "Cargo.toml",
            "LICENSE-APACHE",
            "LICENSE-MIT",
            "README.md",
            "build.rs",
            "src/lib.rs",
            "src/host_bridge.rs",
            "src/host_bridge/import_transaction.rs",
            "src/module/trusted.rs",
            "src/module/worker_bindings.rs",
        ],
        "lean-rs-host": [
            "Cargo.toml",
            "README.md",
            "build.rs",
            "benches/session.rs",
            "examples/tour.rs",
            "shims/lean-rs-host-shims/LeanRsHostShims.lean",
            "shims/lean-rs-host-shims/lakefile.lean",
            "shims/lean-rs-interop-shims/LeanRsInterop.lean",
            "src/host/mod.rs",
            "tests/progress.rs",
        ],
        "lean-rs-worker-protocol": [
            "Cargo.toml",
            "README.md",
            "src/lib.rs",
            "src/protocol.rs",
            "src/types.rs",
        ],
        "lean-rs-worker-parent": [
            "Cargo.toml",
            "README.md",
            "src/capability.rs",
            "src/lib.rs",
        ],
        "lean-rs-worker-child": [
            "Cargo.toml",
            "README.md",
            "build.rs",
            "examples/memory_cycling.rs",
            "src/bin/lean-rs-worker-child.rs",
            "src/child.rs",
            "src/lib.rs",
            "tests/host_handle.rs",
            "tests/loader_regressions.rs",
        ],
    }

    for crate in CRATES:
        package = package_dir / f"{crate}-{version}.crate"
        if not package.is_file():
            fail(f"missing packaged tarball {package}")
        with tarfile.open(package) as tar:
            names = set(tar.getnames())
        prefix = f"{crate}-{version}/"
        for rel in required[crate]:
            if prefix + rel not in names:
                fail(f"{crate} package is missing {rel}")


def template_package_contents() -> None:
    result = run(
        [
            "cargo",
            "package",
            "--manifest-path",
            "templates/shipped-lean-crate/Cargo.toml",
            "--allow-dirty",
            "--list",
        ],
        capture=True,
    )
    sys.stdout.write(result.stderr)
    template_files = set(result.stdout.splitlines())
    for rel in [
        "build.rs",
        "examples/worker.rs",
        "lean/ShipLeanDemo.lean",
        "lean/lakefile.lean",
        "lean/lean-toolchain",
        "lean/lake-manifest.json",
        "src/bin/shipped_lean_crate_worker.rs",
        "src/main.rs",
    ]:
        if rel not in template_files:
            fail(f"shipped-lean-crate package list is missing {rel}")


def release_docs_exist() -> None:
    baselines = [f"docs/api-review/{crate}-public.txt" for crate in CRATES if crate != "lean-rs-abi"]
    for rel in ["docs/architecture.md", *baselines]:
        if not (ROOT / rel).is_file():
            fail(f"release documentation is missing {rel}")


def native_environment(target: pathlib.Path) -> dict[str, str]:
    # The extension deliberately panics. As in the native test suite, avoid
    # walking the Lean stack in the default Rust panic hook on Linux.
    env = dict(os.environ, CARGO_TARGET_DIR=str(target), RUST_BACKTRACE="0")
    for key in list(env):
        if key.startswith(("LEAN_RS_TEST_", "DYLD_")) or key in {
            "LD_LIBRARY_PATH", "LD_PRELOAD", "LEAN_PATH", "LEAN_SRC_PATH", "DOCS_RS"
        }:
            del env[key]
    return env


def check_resolution(
    label: str, graph: dict, expected: dict[str, pathlib.Path]
) -> None:
    """Reject registry fallbacks, duplicate runtime packages and extra native link owners."""
    actual = sorted(
        (pkg["name"], pathlib.Path(pkg["manifest_path"]).parent)
        for pkg in graph["packages"]
        if pkg["name"].startswith("lean-rs") or pkg["name"] == "lean-toolchain"
    )
    if actual != sorted(expected.items()):
        fail(f"{label} selected the wrong candidate packages: {actual}")
    links = [pkg["name"] for pkg in graph["packages"] if pkg["links"] == "leanshared"]
    if links != ["lean-rs-sys"]:
        fail(f"{label} has unexpected leanshared link owners: {links}")
    # Use package IDs so renamed dependencies still identify their real owner.
    names = {pkg["id"]: pkg["name"] for pkg in graph["packages"]}
    required = {
        "lean-rs": {"lean-rs-runtime"},
        "lean-rs-runtime": {"lean-rs-sys"},
        "lean-rs-host-native": {"lean-rs-runtime", "lean-rs-host-contract"},
        "lean-rs-host": {"lean-rs-host-native"},
        "lean-rs-worker-child": {"lean-rs-host-native"},
    }
    for node in graph["resolve"]["nodes"]:
        crate = names[node["id"]]
        if crate in required:
            direct = {
                names[dep["pkg"]] for dep in node["deps"]
                if any(kind["kind"] is None for kind in dep["dep_kinds"])
            }
            if missing := required[crate] - direct:
                fail(f"{label}: {crate} lacks direct dependencies {sorted(missing)}")


def build_binary(workspace: pathlib.Path, env: dict[str, str], name: str) -> pathlib.Path:
    """Use the selected build's executable even when Cargo has a target triple configured."""
    output = subprocess.check_output(
        ["cargo", "build", "--locked", "-p", name, "--bin", name, "--message-format=json-render-diagnostics"],
        cwd=workspace, env=env,
    )
    binaries = [
        pathlib.Path(row["executable"])
        for row in map(json.loads, output.splitlines())
        if row["reason"] == "compiler-artifact" and row["target"]["name"] == name and row["executable"]
    ]
    if len(binaries) != 1 or not binaries[0].is_file():
        fail(f"expected one built executable for {name}, got {binaries}")
    return binaries[0]


def unpack_workspace(root: pathlib.Path, version: str, package_dir: pathlib.Path) -> None:
    patches = []
    for crate in CRATES:
        with tarfile.open(package_dir / f"{crate}-{version}.crate") as tar:
            tar.extractall(root, filter="data")
        patches.append(f'{crate} = {{ path = "{crate}-{version}" }}')
    members = json.dumps([f"{name}-{version}" for name in CRATES])
    (root / "Cargo.toml").write_text(
        f'[workspace]\nresolver = "3"\nmembers = {members}\n\n[patch.crates-io]\n'
        + "\n".join(patches) + "\n"
    )


def check_link_free(graph: dict) -> None:
    packages = {pkg["id"]: pkg for pkg in graph["packages"]}
    # Follow both build and normal edges. A feature enabled only by the
    # child must never pull in the native link on the parent side.
    nodes = {node["id"]: node for node in graph["resolve"]["nodes"]}
    native = {"lean-rs", "lean-rs-runtime", "lean-rs-sys", "lean-rs-host-native", "lean-rs-host"}
    link_free = {"lean-rs-worker-parent", "lean-rs-worker-protocol", "lean-rs-host-contract"}
    pending = {key for key in graph["workspace_members"] if packages[key]["name"] in link_free}
    if len(pending) != len(link_free):
        fail("missing a link-free member of the host workspace")
    seen = set()
    while pending:
        key = pending.pop()
        seen.add(key)
        if packages[key]["links"] == "leanshared" or packages[key]["name"] in native:
            fail(f"native dependency in parent, protocol or contract: {key}")
        for dep in nodes[key]["deps"]:
            if dep["pkg"] not in seen and any(k["kind"] != "dev" for k in dep["dep_kinds"]):
                pending.add(dep["pkg"])


def check_workspaces(version: str, package_dir: pathlib.Path, *, skip_docs: bool) -> None:
    with tempfile.TemporaryDirectory(dir=package_dir.parent, prefix="package-docsrs-") as tmp:
        workspace = pathlib.Path(tmp)
        unpack_workspace(workspace, version, package_dir)
        cargo_path = shutil.which("cargo")
        if not cargo_path:
            fail("could not locate cargo for packaged workspace checks")
        cargo = pathlib.Path(cargo_path)
        native = native_environment(package_dir.parent)
        paths = {crate: workspace / f"{crate}-{version}" for crate in CRATES}
        metadata = [str(cargo), "metadata", "--format-version", "1"]
        graph = json.loads(subprocess.check_output(metadata, cwd=workspace, env=native))
        for name in BINDINGS:
            selected = [pkg for pkg in graph["packages"] if pkg["name"] == name]
            if len(selected) != 1 or not (selected[0]["source"] or "").startswith("registry+"):
                fail(f"Expected one registry release of {name}")
            paths[name] = pathlib.Path(selected[0]["manifest_path"]).parent
        check_resolution("packaged host", graph, paths)
        check_link_free(graph)
        build_binary(workspace, native, "lean-rs-worker-child")
        print("package check: host and worker built against one runtime")
        if skip_docs:
            return

        cargo_bin = str(cargo.parent)
        safe_path = os.pathsep.join([cargo_bin, "/usr/bin", "/bin"])
        env = {
            "CARGO_HOME": os.environ.get(
                "CARGO_HOME", str(pathlib.Path.home() / ".cargo")
            ),
            "RUSTUP_HOME": os.environ.get(
                "RUSTUP_HOME", str(pathlib.Path.home() / ".rustup")
            ),
            "HOME": os.environ.get("HOME", str(pathlib.Path.home())),
            "PATH": safe_path,
            "DOCS_RS": "1",
            "CARGO_TARGET_DIR": str(package_dir.parent),
            "RUSTDOCFLAGS": "-D warnings",
            "CARGO_TERM_COLOR": os.environ.get("CARGO_TERM_COLOR", "always"),
        }

        # Keep registry access on machines that need a proxy, without inheriting
        # Lean paths or loader settings that would invalidate this check.
        for name in (
            "CARGO_BUILD_JOBS",
            "CARGO_NET_OFFLINE",
            "TMPDIR",
            "CARGO_HTTP_PROXY",
            "HTTP_PROXY",
            "HTTPS_PROXY",
            "ALL_PROXY",
            "NO_PROXY",
            "http_proxy",
            "https_proxy",
            "all_proxy",
            "no_proxy",
        ):
            if name in os.environ:
                env[name] = os.environ[name]

        for crate in CRATES:
            subprocess.run(
                [
                    str(cargo),
                    "doc",
                    "--locked",
                    "--manifest-path",
                    str(workspace / "Cargo.toml"),
                    "--no-deps",
                    "-p",
                    crate,
                ],
                env=env,
                check=True,
            )


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Check lean-rs package contents and docs.rs-mode docs from tarballs."
    )
    parser.add_argument(
        "--allow-dirty",
        action="store_true",
        help="pass --allow-dirty to cargo package; intended for local verification before committing",
    )
    parser.add_argument("--skip-docs", action="store_true", help="check the workspace without building docs")
    args = parser.parse_args()

    version = check_docs_rs_metadata()
    package_dir = package_workspaces(args.allow_dirty)
    package_contents(version, package_dir)
    template_package_contents()
    release_docs_exist()
    check_workspaces(version, package_dir, skip_docs=args.skip_docs)
    if not args.skip_docs:
        print("package check: docs.rs tarball simulation passed")


if __name__ == "__main__":
    main()
