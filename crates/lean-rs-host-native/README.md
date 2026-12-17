# lean-rs-host-native

[`lean-rs-host`](https://docs.rs/lean-rs-host) and [`lean-rs-worker-child`](https://docs.rs/lean-rs-worker-child)
use this crate for trusted imports, native shim calls and worker export contracts. Both share the binding runtime and
a single import lock within each process. The application verifies the native images and approves each import scope.

Dual-licensed under MIT or Apache-2.0 at your option.
