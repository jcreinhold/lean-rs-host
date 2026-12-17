---
name: bump-toolchain
description: Update the host Lean release, binding requirements, shim output keys and worker checks.
---

# Change the Lean release used by lean-rs-host

The root `lean-toolchain` pins the one Lean release used by this workspace. The binding repository owns the supported
header digests, ABI mirrors, required symbols and link tests. Host support also needs compatible shims, a worker
qualification on each platform and a shipped template that can open the prepared shims.

## Select compatible bindings

1. Confirm the candidate is supported by the intended binding version. If support is missing, qualify it in `lean-rs`
   first under that repository's `bump-toolchain` procedure. For work in both repositories, test the local candidates
   together before pushing or tagging either change.
2. Review the registry requirements in `Cargo.toml`, `fixtures/metadata-qualification/app/Cargo.toml` and
   `templates/shipped-lean-crate/Cargo.toml`. Use compatible versions for every binding dependency. Review changes to
   `Cargo.lock` and the qualification app's lockfile.
3. Install the named release with Elan on each supported platform. Set `candidate` to the new Lean release number. Run
   from the host repository root.

```sh
current=$(sed 's|^leanprover/lean4:v||' lean-toolchain)
candidate=X.Y.Z
elan toolchain install "leanprover/lean4:v$candidate"
prefix=$(scripts/lean-release-prefix.sh "$candidate")
case "$(uname -s):$(uname -m)" in
  Darwin:arm64) runtime=libleanshared.dylib ;;
  Linux:x86_64) runtime=libleanshared.so ;;
  *) echo "No worker qualification for this platform" >&2; exit 1 ;;
esac
shasum -a 256 "$prefix/bin/lean" "$prefix/bin/lake" "$prefix/lib/lean/$runtime"
```

Compare the three SHA-256 digests with the trusted release for that platform. The qualifier checks the binaries selected
by Elan before any worker runs. Never copy a toolchain into the checkout or relax a check to accept a different
installation.

## Update the pins and shims

- List the tracked pins with `git ls-files '*lean-toolchain'`. Update the root, both bundled shim packages, fixture pins
  and `templates/shipped-lean-crate/lean/lean-toolchain` to the same named release.
- Under `crates/lean-rs-host/shims/`, update the version checks and output key `lean-X.Y.Z` in both
  `lean-rs-host-shims/lakefile.lean` and `lean-rs-interop-shims/lakefile.lean`. Keep
  `lean_rs_host_contract::shim_output_key` in `crates/lean-rs-host-contract/src/lib.rs` and the tests using that key in
  sync. The template requires a keyed output. The interop package must match the binding candidate byte for byte,
  including its pin and Lake files.
- In `scripts/qualify_metadata.py` update `GENERATED_OUTPUT_KEY`, the versioned output references and the `lean`, `lake`
  and `runtime` hashes in `DARWIN_ARM64_PINS` and `LINUX_X86_64_PINS`. Each group needs its own measurements. The old
  version string alone cannot locate these hashes.
- Review `fixtures/metadata-qualification/lean/lakefile.lean` and the app's `src/lib.rs`, `src/bin/prepare.rs` and
  `seal.py`. Keep generated pins, output keys and checks of the toolchain fingerprint consistent. Update the fixed
  fixture tests and qualification tests that name this release.
- Replace both lists in `jobs.check.strategy.matrix.lean_version` and the release conditions in
  `.github/workflows/ci.yml`. Update the release test matrix and `LEAN_VERSION_HEAD` in `release.yml`,
  `release-recover.yml`, `sanitizer.yml` and `compile-fail.yml`. Check `scripts/Dockerfile.prerelease` and
  `scripts/test-all-toolchains.sh`. The prerelease script reads its default from the root pin.
- Update the version matrix in `README.md`. Check `git grep -nF "$current"`, preserving dated history. Explain the
  change in `CHANGELOG.md`. Dropping working support requires a minor version bump while the host crates are 0.x.

## Validate

For unpublished bindings, run the following from the host root. Use the same prefix on affected checks as described in
the host `release-lean-rs` skill. The wrapper supplies a temporary registry.

```sh
python3 -B scripts/with_bindings.py ../lean-rs -- cargo build --locked
```

Commit the changed fixture sources and lockfile before qualification. Run the checks in `AGENTS.md` with the candidate
installed. Point any explicit `LEAN_SYSROOT` at the same Elan release. The contract tests check binding names and
fingerprints. The prerelease run checks the selected shims and the full worker suite.

```sh
export LEAN_SYSROOT="$prefix"
cargo nextest run -p lean-rs-host-contract
scripts/prerelease.sh
```

Keep other builds and cleans out of the checkout during qualification. Confirm the broken-import control, typed
sessions, remaining worker tests and shipped-template loader checks used the selected release. Run
`python3 -B scripts/check_package_docsrs.py` on the release sources with published binding dependencies. CI and release
jobs use those registry dependencies directly.

Record the Lean version, binding versions, platform-specific pins and platforms actually tested. A local
`scripts/test-all-toolchains.sh` sweep defaults to the root pin, skips missing releases and runs quick checks. Only
report host support for the platforms where the worker qualification passed.
