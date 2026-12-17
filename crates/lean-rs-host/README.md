# lean-rs-host

Use Lean in one Rust process through the [`lean-rs` bindings](https://docs.rs/lean-rs). A session can elaborate terms,
check proofs in the kernel, query declarations and modules, and run bounded `MetaM` services under `lean_rs_host::meta`.
The crate bundles its host and interop shims. Lake builds them when first needed, so your project declares only its
own library.

```text
LeanHost                opened once per Lean runtime
  └─ LeanCapabilities   loaded once per capability library, or shims only
       └─ LeanSession   one per unit of work
```

[`lean-rs-worker-child`](https://docs.rs/lean-rs-worker-child) runs these services in a worker process.

The supported Lean releases are in the [version matrix](https://github.com/jcreinhold/lean-rs-host#version-matrix).

## License

Dual-licensed under MIT or Apache-2.0 at your option.
