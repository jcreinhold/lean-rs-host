# lean-rs-host

This repository owns Lean prover sessions and supervised workers. Lean owns elaboration, kernel checks, proof objects,
universes and `MetaM`. The separate `lean-rs` repository owns the Rust bindings.

Read [docs/architecture.md](docs/architecture.md) before you change code. It says who owns what and names the tests
behind each invariant. Change an invariant, its tests and its entry together. The `release-lean-rs` and `bump-toolchain`
skills in `.claude/skills/` hold the host release and toolchain procedures.

## Boundaries

- Work from the root [Cargo.toml](Cargo.toml). The six host and worker crates live in `crates/`. The unpublished
  profiler lives in `profiling/`. Use registry versions for binding dependencies, including in fixtures and templates.
- `lean-rs-host` owns the safe session API and bundles both Lean packages in `crates/lean-rs-host/shims/`.
  `lean-rs-host-contract` owns the shim signatures, fingerprints and limits. Keep the contract free of native links.
- `lean-rs-host-native` owns trusted operations, capability checks and the import transaction. Both the safe host and
  worker child use it directly. Share the binding runtime. Leave raw FFI, object ownership, conversions, loading and
  runtime initialization in the binding repository. Safe APIs keep handles opaque.
- `lean-rs-worker-protocol` owns wire messages. `lean-rs-worker-parent` owns supervision and deadlines. Only
  `lean-rs-worker-child` links Lean in the worker stack. The application installs its own `WorkerAuthority`. Keep
  deployment policy out of the SDK and name no downstream project in code or docs.
- Add public API only for a concrete caller. Add a trait when a second concrete type needs it. Keep examples tied to
  operations that run in this checkout.

## Checks

Run these from the repository root before each commit, along with the [worker tests](#worker-tests).

```sh
cargo fmt --all --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --doc --workspace
RUSTDOCFLAGS="-D warnings" cargo doc --no-deps --workspace
python3 -B scripts/check_rust_line_width.py HEAD
```

- Install nextest with `cargo install cargo-nextest --locked`. Nextest gives each test its own process. Lean's
  process-wide tables only grow, so a single `cargo test` process can exhaust memory. Doctests run separately.
- The line-width check compares added and edited Rust lines with `max_width` in `rustfmt.toml`, including strings and
  macro calls that rustfmt leaves long. It sees only files Git knows. Stage new files or mark them with `git add -N`.
  Pass a pull request's base commit to check its whole diff.
- When you change private docs, also run
  `RUSTDOCFLAGS="-D warnings" cargo doc --no-deps --workspace --document-private-items`.
- Run `scripts/prerelease.sh` before a release and after fixture, shim, template or worker changes. Commit changes under
  `fixtures/` first. The qualifier uses tracked inputs and checks scalar fixture sources against `HEAD`. Run no other
  build or clean while it runs. [CI](.github/workflows/ci.yml) lists the gates.
- For a performance change, compare with a saved Criterion baseline on the same toolchain and machine, for example
  `cargo bench -p lean-rs-host --bench session -- <filter> --baseline <name>`. Include the command, revision, workload
  and results in the commit message.

### Memory

- `.config/nextest.toml` runs two processes and reserves every slot for memory tests and tests that build or load the
  shipped template. `.cargo/config.toml` sets `build.jobs = 1`, `RUST_TEST_THREADS=1`, `LEAN_RS_NUM_THREADS=1` and
  `LEAN_RS_LEAN_MAX_MEMORY_KIB=1572864` as each worker child's memory cap. Use `NEXTEST_TEST_THREADS=1` on a small
  machine or container. Raise it or `CARGO_BUILD_JOBS` when memory allows.
- A shell variable overrides Cargo's `[env]` table. For example, `LEAN_RS_NUM_THREADS=8 cargo bench -p lean-rs-host`
  gives a benchmark more Lean threads. An empty `LEAN_RS_NUM_THREADS=` lets Lean choose, with a warning. Unsetting the
  variable restores Cargo's `1`.
- A host session imports the Lean compiler environment, and two fresh imports in one process can take several GiB. So a
  host session refuses to open inside a `cargo test` binary. Run host-session tests under nextest, for example
  `cargo nextest run -p lean-rs-host --test session_leak_loop`. To debug one such test under `cargo test`, set
  `LEAN_RS_ALLOW_CARGO_TEST_HOST_IMPORTS=1` for that test alone and watch its memory.
- Ignored tests run only by name: `cargo nextest run -p <crate> --test <binary> --run-ignored only -E 'test(=<name>)'`.
  The leak loop in `session_leak_loop` also needs `LEAN_RS_RUN_IMPORT_HEAVY_TESTS=1`, so that `--run-ignored all` cannot
  start it by accident; bound it with `LEAN_RS_LEAK_LOOP_ITERS`.
- A worker child that imports the compiler environment several times can outgrow a 7 GB CI runner. Give each new worker
  test the lightest imports that show what it checks: the `Init`-only fixture modules unless it elaborates.

### Worker tests

`scripts/prerelease.sh` runs the full suite. A plain workspace nextest run lacks the protected fixture records. Build
the scalar fixture in `fixtures/lean` with the pinned Elan release. `scripts/qualify_metadata.py` uses the bundled host
shims and the sources in `fixtures/interop-shims` and `fixtures/metadata-qualification`. It builds its private shims
under `target/metadata-qualification/`. Keep the controls and ordinary tests on the same shims.

To run the worker checks separately, install GNU `timeout` (`gtimeout` on macOS) and nextest. Start with committed
fixture sources. The first step runs the broken-import control and the typed tests. The second runs the remaining tests
under nextest with the selected shims and the filter from that run.

```sh
(
  set -eu
  version=$(sed 's|^leanprover/lean4:v||' lean-toolchain)
  LEAN_SYSROOT=$(scripts/lean-release-prefix.sh "$version")
  export LEAN_SYSROOT
  mode=$(python3 -B -c 'import os; print(format(os.stat("fixtures/lean").st_mode & 0o7777, "o"))')
  trap 'chmod "$mode" fixtures/lean' EXIT
  chmod 700 fixtures/lean
  (cd fixtures/lean && lake build)
  cargo fetch --locked --manifest-path fixtures/metadata-qualification/app/Cargo.toml
  selection=$(python3 -B scripts/qualify_metadata.py broken-import \
    --emit-host-selection --run-typed --workspace-shims)
  shims=$(printf '%s\n' "$selection" | sed -n 's/^LEAN_RS_TEST_ORDINARY_HOST_SHIMS=//p')
  filter=$(printf '%s\n' "$selection" | sed -n 's/^LEAN_RS_TEST_REMAINING_FILTER=//p')
  test -n "$shims"
  test -n "$filter"
  export LEAN_RS_TEST_ORDINARY_HOST_SHIMS="$shims"
  if [ "$(uname -s)" = Linux ]; then export LD_PRELOAD=libgcc_s.so.1; fi
  RUST_BACKTRACE=0 python3 -B scripts/qualify_metadata.py workspace-tests "$filter"
)
```

For a metadata, doctor or host-handle change, run the control, then the affected interop cases.

```sh
python3 -B scripts/qualify_metadata.py broken-import --emit-host-selection
python3 -B scripts/qualify_metadata.py interop "$SHIM_MANIFEST" \
  --case runtime_and_capability_metadata_are_separate \
  --case session_import_profile_reaches_child_import
```

Set `SHIM_MANIFEST` to the `shim_manifest_path` in the `LEAN_RS_PREPARED_HOST_ARTIFACTS` line the first command prints.
`interop --help` lists the cases. A failed run keeps its state, and later runs refuse to start until it is gone. Check
that no worker still runs (`pgrep -fl 'metadata-worker|lean-rs-worker-child|qualify_metadata'`) before removing the
failed run's state. Check `broken-import`, `shim-package` and `typed-session` under `target/metadata-qualification/` and
`scalar-entry` and `optional-whnf` under `fixtures/metadata-qualification/app/target/`. Leave `.ordinary.lock`.

### Linux in Docker

`scripts/test_linux_docker.sh` runs tests that need no Lean in a throwaway Linux container on Docker Desktop. By default
it runs the unit tests of `lean-rs-worker-parent`, which start, fail and reap fake children, on `linux/amd64`:

```sh
scripts/test_linux_docker.sh
scripts/test_linux_docker.sh --platform linux/arm64   # when x86-64 emulation is missing or slow
scripts/test_linux_docker.sh --package lean-rs-worker-protocol --lib
scripts/test_linux_docker.sh --filter startup_failure
```

`--package` takes only `lean-rs-worker-protocol` or `lean-rs-worker-parent`; `--test NAME`, `--lib` and `--filter TEXT`
choose the libtest run. It needs Docker Desktop, GNU `timeout` or `gtimeout`, and 30 GiB free on the checkout's disk.
Check the reported test count, since a mistyped filter selects none. It loads no Lean, so it replaces neither nextest
nor the Linux CI jobs.

## Public API

`docs/api-review/<crate>-public.txt` holds the `cargo public-api` output for the six published crates. CI fails on
drift. Update a baseline in the same commit as an intended API change. Never regenerate a file to hide a change you did
not intend. Keep these pins in sync with CI and release checks. Regenerate all six files when a pin moves.

```sh
cargo install cargo-public-api@0.52.0 --locked
rustup toolchain install nightly-2026-06-18 --profile minimal
mkdir -p target/tmp
for crate in lean-rs-host-contract lean-rs-host-native lean-rs-host \
             lean-rs-worker-protocol lean-rs-worker-parent lean-rs-worker-child; do
  cargo +nightly-2026-06-18 public-api --simplified -p "$crate" > target/tmp/public.txt &&
    mv target/tmp/public.txt "docs/api-review/$crate-public.txt" || break
done
```

Before you add public API, check that it owns one clear job, hides ABI and lifetime details, and makes callers pay only
for the work they ask for. Avoid pass-through wrappers, traits with one implementor, broad crate-root re-exports, and
error variants for internal stages of one failure. Each fallible public function documents its errors, and each public
unsafe function states concrete preconditions; "see lean.h" is not one.

## Unsafe code

- The workspace denies `unsafe_code`. The safe host forbids it. Where necessary, allow unsafe code on the smallest scope
  and say why in the commit message.
- Each `unsafe` block has a `// SAFETY:` comment that names its invariant; each public unsafe function has a `# Safety`
  section.
- Test new or reshaped unsafe code against the ways it could fail: focused tests, reference-count stress, Miri,
  sanitizers or fuzzing, as fits.
- A reviewer other than the author signs off on new unsafe code. Do not merge your own.
- Safe callers never take on Lean reference counts or pointer validity.

## Compatibility and releases

- The binding owns the supported Lean header and symbol checks. The host pins the release, shim output key and
  platform-specific worker binaries. See the `bump-toolchain` skill before changing them.
- For work spanning both repositories, test matched local sources before pushing or tagging either change. Run
  `python3 -B scripts/with_bindings.py ../lean-rs -- cargo build --locked` here to use an unpublished binding through a
  temporary registry. Both repositories must bundle the same interop shim sources. For uncommitted binding edits, pass
  `--allow-dirty` before `../lean-rs` for local tests only. Preserve registry requirements in manifests. Never publish a
  version just to test the host.
- Host CI and releases use published binding crates. Verify the packages with
  `python3 -B scripts/check_package_docsrs.py` and rehearse the six uploads with
  `scripts/publish-workspace.sh --dry-run`. Follow the `release-lean-rs` skill for publishing and recovery.
- The package checks use a fresh `CARGO_HOME` under `target/` for each temporary registry. Do the same for manual
  `cargo package` rehearsals. Cargo can reuse sources unpacked for an earlier candidate. Keep the normal registry cache
  intact.

## Storage

- Keep no local evidence or work output by default. If a release or maintainer decision needs a lasting record, commit
  one short note to Git; keep no local archive beside it.
- Never store repository work or evidence in `~/Documents/Codex`, `/private/tmp` or `/tmp`. Put nothing but Git's data
  under `.git`, and do not use another path, an archive, compression, an alias or split files to get around a storage
  limit.
- Use the installed Elan toolchain and one Cargo target directory. Do not copy a Lean release, a toolchain or a target
  directory to keep or reuse.
- Before a command that can write a lot of data, state its output path, its largest size, when it expires and how you
  will remove it, and start only if that fits. Remove transient output when the command ends or the work stops.

## Completion

- Non-test `unwrap()`, `expect()` and `panic!` need a comment that proves they cannot fail. Leave no `TODO`, `todo!()`
  or `unimplemented!()`.
- Fix a cause in the module that owns it. When the design changes, update docs/architecture.md in the same commit, and
  fix stale guidance here.
- Keep each commit to one logical change, and say why it is needed and what checked it. Do not amend a shared commit.
- Report a bug with the Lean version, OS, Rust version and the exact failing command.
