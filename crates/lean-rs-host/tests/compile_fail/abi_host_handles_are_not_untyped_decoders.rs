use lean_rs::abi::traits::TryFromLean;
use lean_rs_host_native::host_bridge::{HostEnvironment, HostEvidence};

fn safe_decoder<'lean, T: TryFromLean<'lean>>() {}

fn main() {
    safe_decoder::<HostEnvironment<'static>>();
    safe_decoder::<HostEvidence<'static>>();
}
