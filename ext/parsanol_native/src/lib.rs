//! Parsanol Native Extension
//!
//! This is the native Rust extension for parsanol-ruby.
//! It compiles the parsanol-rs crate with Ruby FFI bindings enabled.

use magnus::{Error, Ruby};

/// Join the parsanol parser worker at a safe point before Ruby hands the
/// process to Windows DLL teardown (parsanol-rs#1106): the worker lives in
/// the calling thread's TLS and its destructor runs under the loader lock
/// at exit, where it can only detach the woken worker — the worker then
/// races the DLL unload (intermittent 0xC0000005 at exit on Ruby 4.1
/// Windows; lutaml/expressir#957). Registered with rb_set_end_proc in init.
unsafe extern "C" fn shutdown_parsanol_worker(_arg: rb_sys::VALUE) {
    parsanol::shutdown_parser_worker();
}

/// Initialize the Parsanol native extension
///
/// This function sets up the Parsanol::Native module with all the
/// functions from parsanol-rs.
#[magnus::init]
fn init(ruby: &Ruby) -> Result<(), Error> {
    // The native surface is Ractor-callable (parsanol-ruby#59): parse
    // state lives in per-thread caches and Mutex-guarded plain-data
    // registries, no shared Ruby objects cross the boundary.
    unsafe {
        rb_sys::rb_ext_ractor_safe(true);
        // The end proc runs at Ruby's end-proc phase, while the loader lock
        // is free (parsanol-rs#1106).
        rb_sys::rb_set_end_proc(Some(shutdown_parsanol_worker), 0);
    }

    // Initialize the parsanol-rs ffi::ruby module
    // This sets up Parsanol::Native with all the functions
    parsanol::ffi::ruby::init(ruby)
}
