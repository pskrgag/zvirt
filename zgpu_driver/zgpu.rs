// SPDX-License-Identifier: GPL-2.0

use kernel::alloc::flags::GFP_KERNEL;
use kernel::bindings;
use kernel::device::Core;
use kernel::io::*;
use kernel::miscdevice::{MiscDeviceOptions, MiscDeviceRegistration};
use kernel::pci::IrqVectorRegistration;
use kernel::pci::{self, IrqType};
use kernel::prelude::*;
use kernel::sync::Arc;

const ZGPU_VENDOR: pci::Vendor = unsafe { core::mem::transmute(0xCAFEu16) };

mod completion;
mod misc;

kernel::module_pci_driver! {
    type: Zgpu,
    name: "zgpu_pci",
    authors: ["Pavel Skripkin"],
    description: "Rust zgpu driver",
    license: "GPL v2",
}

mod regs {
    pub(super) const END: usize = 0x34;

    kernel::register! {
        base: kernel::io::Region<END>;

        pub(super) VERSION(u32) @ 0x00 {
            31:0 version;
        }

        pub(super) WIDTH(u32) @ 0x04 {
            31:0 width;
        }

        pub(super) HEIGHT(u32) @ 0x08 {
            31:0 height;
        }

        pub(super) STRIDE(u32) @ 0x0c {
            31:0 stride;
        }

        pub(super) DISPLAY_FB(u32) @ 0x10 {
            31:0 display_fb;
        }

        pub(super) STATUS(u32) @ 0x14 {
            31:0 status;
        }

        pub(super) RING_TAIL(u64) @ 0x18 {
            63:0 ring_tail;
        }

        pub(super) RING_START(u64) @ 0x20 {
            63:0 ring_start;
        }

        pub(super) RING_SIZE(u64) @ 0x28 {
            63:0 ring_size;
        }

        pub(super) QUEUE_ENABLE(u32) @ 0x30 {
            0:0 enabled;
        }
    }
}

type Bar0<'bound> = pci::Bar<'bound, { regs::END }>;

struct Zgpu;

struct ZgpuIrq {
    shared: Arc<ZgpuShared>,
}

#[pin_data]
struct ZgpuShared {
    bar0: pci::DevresBar<{ regs::END }>,
    vram_start: u64,
    vram_size: u64,

    #[pin]
    completeion: completion::Completion,
}

#[pin_data]
struct ZgpuDriverData<'a> {
    #[pin]
    _misc: MiscDeviceRegistration<misc::ZgpuMisc>,

    #[pin]
    irq: kernel::irq::ThreadedRegistration<'a, ZgpuIrq>,

    #[pin]
    vectors: IrqVectorRegistration<'a>,
}

impl kernel::irq::ThreadedHandler for ZgpuIrq {
    fn handle_threaded(&self) -> kernel::irq::IrqReturn {
        self.shared.completeion.complete();
        kernel::irq::IrqReturn::Handled
    }
}

impl ZgpuDriverData<'_> {
    fn setup(pdev: &pci::Device<Core<'_>>) -> Result<Arc<ZgpuShared>> {
        pdev.enable_device_mem()?;

        let bar0 = pdev.iomap_region_sized::<{ regs::END }>(0, c"zgpu_bar0")?;
        ZgpuDriverData::testdev(&bar0)?;

        let raw = core::ptr::from_ref(pdev)
            .cast::<bindings::pci_dev>()
            .cast_mut();

        let res = unsafe { bindings::pcim_request_region(raw, 1, c"zgpu_bar1".as_char_ptr()) };

        if res < 0 {
            pr_err!("Failed to request BAR1");
            return Err(ENODEV);
        }

        Arc::pin_init(
            try_pin_init!(ZgpuShared {
                bar0: bar0.into_devres()?,
                vram_start: pdev.resource_start(1)?,
                vram_size: pdev.resource_len(1)?,
                completeion <- completion::Completion::new(),
            }),
            GFP_KERNEL,
        )
    }

    fn testdev(bar: &Bar0<'_>) -> Result<()> {
        let version = bar.read(regs::VERSION).into_raw();

        if version != 1 {
            pr_err!("Invalid zgpu version. Expected 1, found {version:?}\n");
            return Err(ENODEV);
        }

        Ok(())
    }
}

kernel::pci_device_table!(
    PCI_TABLE,
    <Zgpu as pci::Driver>::IdInfo,
    [(pci::DeviceId::from_id(ZGPU_VENDOR, 0xCAFE), (),)]
);

impl pci::Driver for Zgpu {
    type IdInfo = ();
    type Data<'bound> = ZgpuDriverData<'bound>;

    const ID_TABLE: pci::IdTable<Self::IdInfo> = &PCI_TABLE;

    fn probe<'bound>(
        pdev: &'bound pci::Device<Core<'_>>,
        _info: Option<&'bound Self::IdInfo>,
    ) -> impl PinInit<Self::Data<'bound>, Error> + 'bound {
        pr_info!("zgpu probe\n");

        let opts = MiscDeviceOptions { name: c"zgpu0" };

        pdev.set_master();

        pin_init::pin_init_scope(move || {
            let shared = ZgpuDriverData::setup(pdev)?;

            Ok(try_pin_init!(ZgpuDriverData {
                _misc <- {
                    // SAFETY: PCI core drops this pinned registration on unbind.
                    // Open files retain only the shared state.
                    unsafe { MiscDeviceRegistration::register(opts, Ok(misc::ZgpuMisc { shared: shared.clone() })) }
                },
                vectors <- {
                    pdev.alloc_irq_vectors(1, 1, IrqType::MsiX.into())?
                },
                irq <- {
                    let vectors = unsafe {
                        &*core::ptr::from_ref(vectors.as_ref().get_ref())
                    };

                    unsafe {
                        kernel::irq::ThreadedRegistration::new(
                            vectors.index(0)?.into(),
                            kernel::irq::Flags::TRIGGER_NONE,
                            c"zgpu",
                            Ok(ZgpuIrq { shared }),
                        )
                    }
                }
            }))
        })
    }

    fn unbind<'bound>(_pdev: &'bound pci::Device<Core<'_>>, _this: Pin<&Self::Data<'bound>>) {
        pr_info!("zgpu unbind\n");
    }
}

impl kernel::Module for Zgpu {
    fn init(_module: &'static ThisModule) -> Result<Self> {
        pr_info!("zgpu loaded!\n");
        Ok(Self)
    }
}

impl Drop for Zgpu {
    fn drop(&mut self) {
        pr_info!("zgpu unloaded!\n");
    }
}
