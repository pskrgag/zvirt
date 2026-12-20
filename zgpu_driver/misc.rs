// SPDX-License-Identifier: GPL-2.0

use kernel::bindings;
use kernel::fs::File;
use kernel::io::Io;
use kernel::ioctl::{_IOC_SIZE, _IOR, _IOW};
use kernel::miscdevice::{MiscDevice, MiscDeviceRegistration};
use kernel::mm::virt::VmaNew;
use kernel::prelude::*;
use kernel::sync::{Arc, ArcBorrow};
use kernel::uaccess::UserSlice;

use super::{regs, ZgpuShared};

pub(super) struct ZgpuMisc {
    pub(super) shared: Arc<ZgpuShared>,
}

const ZGPU_MAGIC: u32 = b'|' as u32;
const ZGPU_GET_VERSION: u32 = _IOR::<u32>(ZGPU_MAGIC, 0x81);
const ZGPU_GET_WIDTH: u32 = _IOR::<u32>(ZGPU_MAGIC, 0x82);
const ZGPU_GET_HEIGHT: u32 = _IOR::<u32>(ZGPU_MAGIC, 0x83);
const ZGPU_GET_STRIDE: u32 = _IOR::<u32>(ZGPU_MAGIC, 0x84);
const ZGPU_GET_FB_SIZE: u32 = _IOR::<u32>(ZGPU_MAGIC, 0x85);
const ZGPU_GET_DISPLAY_FB: u32 = _IOR::<u32>(ZGPU_MAGIC, 0x86);
const ZGPU_GET_REQUEST_FB: u32 = _IOR::<u32>(ZGPU_MAGIC, 0x87);
const ZGPU_PRESENT_FB: u32 = _IOW::<u32>(ZGPU_MAGIC, 0x88);

#[vtable]
impl MiscDevice for ZgpuMisc {
    type File = Arc<ZgpuShared>;

    fn open(_file: &File, misc: &MiscDeviceRegistration<Self>) -> Result<Self::File> {
        Ok(misc.shared.clone())
    }

    fn ioctl(
        device: ArcBorrow<'_, ZgpuShared>,
        _file: &File,
        cmd: u32,
        arg: usize,
    ) -> Result<isize> {
        let user = UserSlice::new(UserPtr::from_addr(arg), _IOC_SIZE(cmd));
        let (mut reader, mut writer) = user.reader_writer();

        let value = if cmd == ZGPU_PRESENT_FB {
            let index = reader.read::<u32>()?;

            if index > 1 {
                return Err(EINVAL);
            }

            let bar = device.bar0.try_access().ok_or(ENODEV)?;
            let disp = bar.read(regs::DISPLAY_FB).into_raw();

            if disp == index {
                return Ok(0);
            }

            bar.write(regs::REQUEST_FB, regs::REQUEST_FB::from_raw(index));
            drop(bar);

            device.completeion.wait();
            index ^ 1
        } else {
            let bar = device.bar0.try_access().ok_or(ENODEV)?;

            match cmd {
                ZGPU_GET_VERSION => bar.read(regs::VERSION).into_raw(),
                ZGPU_GET_WIDTH => bar.read(regs::WIDTH).into_raw(),
                ZGPU_GET_HEIGHT => bar.read(regs::HEIGHT).into_raw(),
                ZGPU_GET_STRIDE => bar.read(regs::STRIDE).into_raw(),
                ZGPU_GET_FB_SIZE => device.fb_size as _,
                ZGPU_GET_DISPLAY_FB => bar.read(regs::DISPLAY_FB).into_raw(),
                ZGPU_GET_REQUEST_FB => bar.read(regs::REQUEST_FB).into_raw(),
                _ => return Err(ENOTTY),
            }
        };

        writer.write(&value)?;
        Ok(0)
    }

    fn mmap(device: ArcBorrow<'_, ZgpuShared>, _file: &File, vma: &VmaNew) -> Result {
        vma.set_dontcopy();

        // set WC for BAR1
        unsafe {
            let vma = vma.as_ptr();

            (*vma).vm_page_prot = bindings::pgprot_writecombine((*vma).vm_page_prot);
            let res = bindings::vm_iomap_memory(vma, device.fb_start, device.fb_size as _);

            if res < 0 {
                return Err(ENOTTY);
            }
        }

        Ok(())
    }
}
