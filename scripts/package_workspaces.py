#!/usr/bin/env python3
"""Verify this repository's complete release using Cargo's workspace registry."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
BINDINGS = ["lean-rs-abi", "lean-rs-sys", "lean-toolchain", "lean-rs-runtime", "lean-rs"]
HOST = [
    "lean-rs-host-contract",
    "lean-rs-host-native",
    "lean-rs-host",
    "lean-rs-worker-protocol",
    "lean-rs-worker-parent",
    "lean-rs-worker-child",
]
ORDER = HOST


def index_entry(registry, pkg, archive, checksum):
    """Write a Cargo v2 local-registry entry from the resolved package metadata."""
    name = pkg["name"].lower()
    if len(name) < 3:
        prefix = str(len(name))
    elif len(name) == 3:
        prefix = f"3/{name[0]}"
    else:
        prefix = f"{name[:2]}/{name[2:4]}"
    entry = registry / "index" / prefix / name
    entry.parent.mkdir(parents=True, exist_ok=True)
    deps = [
        {
            "name": dep["rename"] or dep["name"],
            "package": dep["name"] if dep["rename"] else None,
            "req": dep["req"],
            "kind": dep["kind"] or "normal",
            "target": dep["target"],
            "features": dep["features"],
            "optional": dep["optional"],
            "default_features": dep["uses_default_features"],
        }
        for dep in pkg["dependencies"]
    ]
    record = {
        "name": pkg["name"], "vers": pkg["version"], "deps": deps,
        "cksum": checksum, "links": pkg["links"], "rust_version": pkg["rust_version"],
        "features": {}, "features2": pkg["features"], "v": 2, "yanked": False,
    }
    with entry.open("a") as out:
        print(json.dumps(record), file=out)
    (registry / archive.name).symlink_to(archive.resolve(strict=True))


def package_workspaces(allow_dirty=False):
    graph = json.loads(subprocess.check_output(
        ["cargo", "metadata", "--format-version", "1", "--locked"], cwd=ROOT
    ))
    members = {p["name"]: p for p in graph["packages"] if p["id"] in graph["workspace_members"]}
    version = tomllib.loads((ROOT / "Cargo.toml").read_text())["workspace"]["package"]["version"]
    if {name for name, p in members.items() if p["publish"] != []} != set(ORDER):
        raise SystemExit("Release order must cover exactly the publishable workspace members")
    seen = set()
    for name in ORDER:
        pkg = members[name]
        if pkg["version"] != version:
            raise SystemExit(f"Unexpected release version for {name}")
        for dep in pkg["dependencies"]:
            if dep["name"] in ORDER and dep["name"] not in seen and dep["kind"] != "dev":
                raise SystemExit(f"Publish {dep['name']} before {name}")
            if dep["name"] in BINDINGS and not dep["source"]:
                raise SystemExit(f"Expected a released binding dependency: {dep['name']}")
        seen.add(name)
    for pkg in graph["packages"]:
        if pkg["id"] not in graph["workspace_members"] and not pkg["source"]:
            raise SystemExit(f"Path dependency outside the workspace: {pkg['id']}")

    target = Path(graph["target_directory"])
    target.mkdir(exist_ok=True, parents=True)
    # Cargo's workspace registry cannot be layered over source replacement.
    # Verify in publication order, adding only the archives Cargo just checked.
    with tempfile.TemporaryDirectory(dir=target, prefix="package-home-") as tmp:
        home = Path(tmp)
        registry = home / "candidates"
        lock = tomllib.loads((ROOT / "Cargo.lock").read_text())
        checksums = {(p["name"], p["version"]): p["checksum"] for p in lock["package"] if "checksum" in p}
        rehearsal = os.environ.get("LEAN_RS_BINDING_REGISTRY")
        for pkg in graph["packages"]:
            if not pkg["source"]:
                continue
            src = Path(pkg["manifest_path"]).parents[1]
            cache = Path(rehearsal) if rehearsal else src.parents[1] / "cache" / src.name
            archive = cache / f"{pkg['name']}-{pkg['version']}.crate"
            index_entry(registry, pkg, archive, checksums[pkg["name"], pkg["version"]])
        (home / "config.toml").write_text(
            '[source.crates-io]\nreplace-with = "candidate"\n'
            f'[source.candidate]\nlocal-registry = {json.dumps(str(registry))}\n'
        )
        env = dict(os.environ, CARGO_HOME=tmp, CARGO_NET_OFFLINE="true")
        for name in ORDER:
            command = ["cargo", "package", "--registry", "crates-io", "--locked", "-p", name]
            if allow_dirty:
                command.append("--allow-dirty")
            result = subprocess.run(command, cwd=ROOT, env=env, stderr=subprocess.PIPE, text=True)
            if result.returncode or "warning:" in result.stderr:
                raise SystemExit(result.stderr)
            archive = target / "package" / f"{name}-{version}.crate"
            index_entry(registry, members[name], archive, hashlib.sha256(archive.read_bytes()).hexdigest())
            print(f"Verified {archive.name}", flush=True)
    return target / "package"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--allow-dirty", action="store_true")
    args = parser.parse_args()
    package_workspaces(args.allow_dirty)
