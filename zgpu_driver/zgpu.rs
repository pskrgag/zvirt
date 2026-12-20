// SPDX-License-Identifier: GPL-2.0

use kernel::alloc::flags::GFP_KERNEL;
use kernel::bindings;
use kernel::device::Core;
use kernel::io::*;
use kernel::miscdevice::{MiscDeviceOptions, MiscDeviceRegistration};
use kernel::pci;
use kernel::prelude::*;
use kernel::sync::Arc;

const ZGPU_VENDOR: pci::Vendor = unsafe { core::mem::transmute(0xCAFEu16) };

mod misc;

kernel::module_pci_driver! {
    type: Zgpu,
    name: "zgpu_pci",
    authors: ["Pavel Skripkin"],
    description: "Rust zgpu driver",
    license: "GPL v2",
}

mod regs {
    pub(super) const END: usize = 0x1c;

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

        pub(super) FB_SIZE(u32) @ 0x10 {
            31:0 fb_size;
        }

        pub(super) DISPLAY_FB(u32) @ 0x14 {
            31:0 display_fb;
        }

        pub(super) REQUEST_FB(u32) @ 0x18 {
            0:0 request_fb;
        }
    }
}

type Bar0<'bound> = pci::Bar<'bound, { regs::END }>;

struct Zgpu;

struct ZgpuShared {
    bar0: pci::DevresBar<{ regs::END }>,
    fb_start: u64,
    fb_size: u64,
}

#[pin_data]
struct ZgpuDriverData {
    #[pin]
    _misc: MiscDeviceRegistration<misc::ZgpuMisc>,
}

impl ZgpuDriverData {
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

        Ok(Arc::new(
            ZgpuShared {
                bar0: bar0.into_devres()?,
                fb_start: pdev.resource_start(1)?,
                fb_size: pdev.resource_len(1)?,
            },
            GFP_KERNEL,
        )?)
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
    type Data<'bound> = ZgpuDriverData;

    const ID_TABLE: pci::IdTable<Self::IdInfo> = &PCI_TABLE;

    fn probe<'bound>(
        pdev: &'bound pci::Device<Core<'_>>,
        _info: Option<&'bound Self::IdInfo>,
    ) -> impl PinInit<Self::Data<'bound>, Error> + 'bound {
        pr_info!("zgpu probe\n");

        let opts = MiscDeviceOptions { name: c"zgpu0" };
        try_pin_init!(ZgpuDriverData {
            _misc <- {
                let shared = ZgpuDriverData::setup(pdev)?;

                // SAFETY: PCI core drops this pinned registration on unbind.
                // Open files retain only the shared state.
                unsafe { MiscDeviceRegistration::register(opts, Ok(misc::ZgpuMisc { shared })) }
            },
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
