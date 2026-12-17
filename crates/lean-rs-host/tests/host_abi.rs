use lean_rs::abi::traits::LeanBoxedAbi;
use lean_rs_host_native::host_bridge::{HostEnvironment, HostEvidence};

#[test]
fn trusted_handles_have_a_native_boxed_representation() {
    fn native<'lean, T: LeanBoxedAbi<'lean>>() {}
    native::<HostEnvironment<'static>>();
    native::<HostEvidence<'static>>();
}
