//! Runtime glue for the `no_std` static library: heap via the C allocator, abort on panic.
#[cfg(not(test))]
mod imp {
    use core::alloc::{GlobalAlloc, Layout};
    extern "C" {
        fn malloc(n: usize) -> *mut u8;
        fn calloc(n: usize, size: usize) -> *mut u8;
        fn free(p: *mut u8);
        fn posix_memalign(p: *mut *mut u8, align: usize, n: usize) -> i32;
        fn abort() -> !;
    }
    struct CAlloc;
    unsafe impl GlobalAlloc for CAlloc {
        unsafe fn alloc(&self, l: Layout) -> *mut u8 {
            if l.align() <= 16 {
                malloc(l.size().max(1))
            } else {
                let mut p = core::ptr::null_mut();
                if posix_memalign(&mut p, l.align(), l.size().max(1)) != 0 { core::ptr::null_mut() } else { p }
            }
        }
        unsafe fn alloc_zeroed(&self, l: Layout) -> *mut u8 {
            if l.align() <= 16 {
                calloc(1, l.size().max(1))
            } else {
                let p = self.alloc(l);
                if !p.is_null() { core::ptr::write_bytes(p, 0, l.size()); }
                p
            }
        }
        unsafe fn dealloc(&self, p: *mut u8, _l: Layout) { free(p) }
    }
    #[global_allocator]
    static ALLOC: CAlloc = CAlloc;

    #[panic_handler]
    fn panic(_: &core::panic::PanicInfo) -> ! { unsafe { abort() } }

    /// Referenced by a prebuilt `alloc` compiled for unwinding (a plain `cargo build` with stable
    /// Rust). Panics abort, so nothing ever unwinds into it.
    #[no_mangle]
    pub extern "C" fn rust_eh_personality() {}
}
