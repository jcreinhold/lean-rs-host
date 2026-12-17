#!/usr/bin/env python3
"""Run a host command against a local release candidate, without editing Cargo manifests."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import tomllib

from package_workspaces import BINDINGS, ROOT, index_entry


def mirror_dependencies(registry, lockfile):
    """Fetch the exact third-party archives even before the binding release exists."""
    lock = tomllib.loads(lockfile.read_text())
    checksums = {
        (p["name"], p["version"]): p["checksum"] for p in lock["package"]
        if "checksum" in p and p["name"] not in BINDINGS
    }
    # Ask Cargo to download locked versions without resolving the unpublished SDK.
    with tempfile.TemporaryDirectory(dir=registry.parent) as tmp:
        root = Path(tmp)
        deps = [
            f'dep{i} = {{ package = "{name}", version = "={version}", default-features = false }}'
            for i, (name, version) in enumerate(checksums)
        ]
        (root / "lib.rs").touch()
        (root / "Cargo.toml").write_text(
            '[workspace]\n[package]\nname = "mirror"\nversion = "0.0.0"\nedition = "2024"\n'
            '[lib]\npath = "lib.rs"\n[dependencies]\n' + "\n".join(deps) + "\n"
        )
        graph = json.loads(subprocess.check_output(["cargo", "metadata", "--format-version", "1"], cwd=root))
        for pkg in graph["packages"]:
            key = pkg["name"], pkg["version"]
            if key not in checksums:
                continue
            src = Path(pkg["manifest_path"]).parents[1]
            archive = src.parents[1] / "cache" / src.name / f"{pkg['name']}-{pkg['version']}.crate"
            if not (registry / archive.name).exists():
                index_entry(registry, pkg, archive, checksums[key])


def payload(crate):
    path = crate / "shims/lean-rs-interop-shims"
    return {p.relative_to(path): p.read_bytes() for p in path.rglob("*")
            if p.is_file() and ".lake" not in p.relative_to(path).parts}


def package_checkout(bindings, env, allow_dirty):
    canonical = payload(bindings / "crates/lean-rs")
    if not canonical or canonical != payload(ROOT / "crates/lean-rs-host"):
        raise SystemExit("The bundled interop shims differ from the binding candidate")
    command = ["cargo", "package", "--locked", "--workspace", "--no-verify", "--registry", "crates-io"]
    if allow_dirty:
        command.append("--allow-dirty")
    subprocess.run(command, cwd=bindings, env=env, check=True)
    return Path(env["CARGO_TARGET_DIR"]) / "package"


def add_archives(registry, directory, env):
    """Read the normalized manifests. No path dependency or checkout is used."""
    versions = tomllib.loads((ROOT / "Cargo.toml").read_text())["workspace"]["dependencies"]
    version = versions["lean-rs"]["version"]
    for name in BINDINGS:
        stem = f"{name}-{version}"
        archive = registry.parent / (stem + ".crate")
        # A nested host packaging run can rewrite target/package.
        archive.write_bytes((directory / archive.name).read_bytes())
        with tarfile.open(archive) as tar:
            tar.extractall(registry.parent, filter="data")
        project = registry.parent / stem
        # Keep Cargo from discovering the enclosing host workspace.
        with (project / "Cargo.toml").open("a") as manifest:
            manifest.write("\n[workspace]\n")
        graph = json.loads(subprocess.check_output(
            ["cargo", "metadata", "--no-deps", "--format-version", "1"], cwd=project, env=env
        ))
        pkg, = graph["packages"]
        if (pkg["name"], pkg["version"]) != (name, version):
            raise SystemExit(f"Unexpected package in {archive.name}")
        index_entry(registry, pkg, archive, hashlib.sha256(archive.read_bytes()).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--allow-dirty", action="store_true", help="package uncommitted binding changes")
    parser.add_argument("--archives", action="store_true", help="use a directory of packaged .crate files")
    parser.add_argument("bindings", type=Path)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not args.command:
        parser.error("expected a command after the binding checkout")
    bindings = args.bindings.resolve()
    target = Path(os.environ.get("CARGO_TARGET_DIR", ROOT / "target")).resolve()
    target.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CARGO_TARGET_DIR=str(target))
    directory = bindings if args.archives else package_checkout(bindings, env, args.allow_dirty)
    with tempfile.TemporaryDirectory(dir=target, prefix="binding-home-") as tmp:
        home = Path(tmp)
        registry = home / "candidates"
        add_archives(registry, directory, env)
        for lock in [ROOT / "Cargo.lock", ROOT / "fixtures/metadata-qualification/app/Cargo.lock"]:
            mirror_dependencies(registry, lock)
        (home / "config.toml").write_text(
            '[source.crates-io]\nreplace-with = "candidate"\n'
            f'[source.candidate]\nlocal-registry = {json.dumps(str(registry))}\n'
        )
        env.update(CARGO_HOME=tmp, CARGO_NET_OFFLINE="true", LEAN_RS_BINDING_REGISTRY=str(registry))
        raise SystemExit(subprocess.run(args.command, cwd=ROOT, env=env).returncode)


if __name__ == "__main__":
    main()
