use kernel::types::Opaque;
use kernel::bindings;
use kernel::prelude::*;


#[pin_data]
pub struct Completion {
    #[pin]
    inner: Opaque<bindings::completion>,
}

unsafe impl Send for Completion {}
unsafe impl Sync for Completion {}

impl Completion {
    pub(crate) fn new() -> impl PinInit<Self> {
        pin_init!(Self {
            inner <- Opaque::ffi_init(|slot| {
                unsafe { bindings::init_completion(slot) };
            }),
        })
    }

    pub(crate) fn complete(&self) {
        unsafe { bindings::complete(self.inner.get()) };
    }

    pub(crate) fn wait(&self) {
        unsafe { bindings::wait_for_completion(self.inner.get()) };
    }
}
