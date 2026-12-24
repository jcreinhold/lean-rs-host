# lean-rs-host

Use Lean 4 from Rust to import modules, elaborate terms, check proofs in the kernel and query declarations.
[lean-rs-host](crates/lean-rs-host/README.md) runs these services in your process. For deadlines and recovery from a
Lean abort, run them in a [supervised worker](crates/lean-rs-worker-parent/README.md). Only the child process needs to
link Lean in that setup.

The Rust and Lean bindings live in [lean-rs](https://github.com/jcreinhold/lean-rs). This repository builds and releases
the host and worker crates independently.

## Example

The [session test](crates/lean-rs-worker-child/tests/session_adapter.rs)
`elaboration_and_kernel_adapter_match_status_shape` asks Lean to elaborate a term and check a theorem. Once the worker
opens the session, the two requests look like this.

```rust
let opts = LeanWorkerElabOptions::new();
let term = session.elaborate("(1 + 1 : Nat)", &opts, None, None)?;
assert!(term.success);
let proof = session.kernel_check(
    "theorem lean_rs_worker_checked : 1 + 1 = 2 := rfl",
    &opts,
    None,
    None,
)?;
assert_eq!(proof.status, LeanWorkerKernelStatus::Checked);
```

Lean returns diagnostics for the incomplete term `1 +` and rejects the same proof of `1 + 1 = 3`. The
[fixture worker](fixtures/metadata-qualification/app/src/bin/metadata-worker.rs) installs a `WorkerAuthority` that
allows the elaboration module and refuses a different import. Applications supply their own authority. The bundled
worker completes its handshake but refuses sessions without one.

See the [worker example](crates/lean-rs-worker-child/README.md#host-example) for the authorization step and
[AGENTS.md](AGENTS.md#worker-tests) for the fixture setup that runs the test. For an in-process example,
[theorem_query.rs](crates/lean-rs-host/examples/theorem_query.rs) takes an existing session and looks up `Nat.add` and
`Nat.add_zero`.

## Building from source

Install [Elan](https://github.com/leanprover/elan), the release in [lean-toolchain](lean-toolchain) and Rust. Run from
the repository root. Normal builds, CI and releases use versioned binding crates from crates.io.

```sh
cargo build --locked
```

The 0.19 host uses the [0.19.1 binding release](https://github.com/jcreinhold/lean-rs/releases/tag/v0.19.1).
Upgrade the host, workers and any direct binding dependencies together so that Cargo selects one Lean runtime.
For applications upgrading from 0.16, see the [import changes](https://github.com/jcreinhold/lean-rs/blob/v0.17.0/README.md#upgrading-from-016).

### Testing a binding candidate

For a joint release rehearsal, a matching `lean-rs` checkout can supply a temporary registry for one command.
The helper checks that the bundled interop shims match. The lockfiles must match the candidate archive checksums.

```sh
python3 -B scripts/with_bindings.py ../lean-rs -- cargo build --locked
```

A machine without a binding checkout can use the five `.crate` files from a verified binding build. Copy them into
a single directory. The lockfiles pin the candidate checksums.

```sh
python3 -B scripts/with_bindings.py --archives /path/to/archives -- cargo build --workspace --locked
python3 -B scripts/with_bindings.py --archives /path/to/archives -- python3 -B scripts/check_package_docsrs.py
```

The same prefix works for local tests. Run `scripts/prerelease.sh` from the host root for the full suite, including the
session example. Use published bindings for release checks. The [contributor guide](AGENTS.md) covers qualification,
packaging and memory limits.

## Crates

| Crate | Role |
| --- | --- |
| [lean-rs-host](crates/lean-rs-host/README.md) | Sessions, elaboration, kernel checks, queries and bounded `MetaM` calls |
| [lean-rs-host-contract](crates/lean-rs-host-contract/README.md) | Shim signatures, fingerprints and limits without a Lean link |
| [lean-rs-host-native](crates/lean-rs-host-native/README.md) | Trusted imports and native operations on the binding runtime |
| [lean-rs-worker-parent](crates/lean-rs-worker-parent/README.md) | Child supervision, cancellation, deadlines and recovery |
| [lean-rs-worker-protocol](crates/lean-rs-worker-protocol/README.md) | Messages shared by parent and child |
| [lean-rs-worker-child](crates/lean-rs-worker-child/README.md) | Lean runtime, session pool and request dispatch in a child process |

The [architecture](docs/architecture.md) describes the guarantees and limits. The [profiling tools](profiling/README.md)
belong to this workspace and stay unpublished.

## Version matrix

| Setting | Supported |
| --- | --- |
| Lean | 4.37.0 |
| Rust | Stable, 1.94 or later |
| Platforms | `x86_64-unknown-linux-gnu`, `aarch64-apple-darwin` |

Host support requires a compatible binding release, [bundled shims](crates/lean-rs-host/shims) built for that Lean
version and [worker checks](scripts/qualify_metadata.py) against the pinned Lean, Lake and runtime binaries on each
platform.

## License

Dual-licensed under [Apache-2.0](LICENSE-APACHE) or [MIT](LICENSE-MIT), at your option.
