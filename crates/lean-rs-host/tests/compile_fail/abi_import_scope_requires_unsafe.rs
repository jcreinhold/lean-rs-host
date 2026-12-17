use lean_rs_host_native::module::TrustedHostCapability;

fn attest_imports(capability: &TrustedHostCapability<'_>) {
    let _ = capability.import_scope(vec![], vec![]);
}

fn main() {}
