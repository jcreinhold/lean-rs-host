# lean-rs-worker-protocol

[`lean-rs-worker-parent`](https://docs.rs/lean-rs-worker-parent) and
[`lean-rs-worker-child`](https://docs.rs/lean-rs-worker-child) share the message types, length-delimited frame codec
and environment variable names in this crate. It does not link `libleanshared`. The parent re-exports the types
that appear in its API.

## Cargo features

Enable `harness` to spawn a child binary and test framed requests and replies. This feature is off by default.

The supported Lean releases are in the [version matrix](https://github.com/jcreinhold/lean-rs-host#version-matrix).

## License

Dual-licensed under MIT or Apache-2.0 at your option.
