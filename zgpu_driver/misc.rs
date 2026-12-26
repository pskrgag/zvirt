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

#[repr(u32)]
enum ZgpuCommands {
    GetVersion = _IOR::<u32>(ZGPU_MAGIC, 0x81),
    GetWidth = _IOR::<u32>(ZGPU_MAGIC, 0x82),
    GetHeight = _IOR::<u32>(ZGPU_MAGIC, 0x83),
    GetStride = _IOR::<u32>(ZGPU_MAGIC, 0x84),
    GetVramSize = _IOR::<u64>(ZGPU_MAGIC, 0x85),
    GetStatus = _IOR::<u64>(ZGPU_MAGIC, 0x86),
    SetQueueTail = _IOW::<u64>(ZGPU_MAGIC, 0x87),
    SetRingStart = _IOW::<u64>(ZGPU_MAGIC, 0x88),
    SetRingSize = _IOW::<u64>(ZGPU_MAGIC, 0x89),
    SetQueueEnable = _IOW::<u32>(ZGPU_MAGIC, 0x8a),
}

impl TryFrom<u32> for ZgpuCommands {
    type Error = kernel::error::Error;

    fn try_from(cmd: u32) -> Result<Self> {
        match cmd {
            n if n == Self::GetVersion as u32 => Ok(Self::GetVersion),
            n if n == Self::GetWidth as u32 => Ok(Self::GetWidth),
            n if n == Self::GetHeight as u32 => Ok(Self::GetHeight),
            n if n == Self::GetStride as u32 => Ok(Self::GetStride),
            n if n == Self::SetQueueTail as u32 => Ok(Self::SetQueueTail),
            n if n == Self::SetRingStart as u32 => Ok(Self::SetRingStart),
            n if n == Self::SetRingSize as u32 => Ok(Self::SetRingSize),
            n if n == Self::GetVramSize as u32 => Ok(Self::GetVramSize),
            n if n == Self::GetStatus as u32 => Ok(Self::GetStatus),
            n if n == Self::SetQueueEnable as u32 => Ok(Self::SetQueueEnable),
            _ => Err(ENOTTY),
        }
    }
}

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
        let bar = device.bar0.try_access().ok_or(ENODEV)?;

        let value = match cmd.try_into()? {
            ZgpuCommands::GetVersion => bar.read(regs::VERSION).into_raw(),
            ZgpuCommands::GetWidth => bar.read(regs::WIDTH).into_raw(),
            ZgpuCommands::GetHeight => bar.read(regs::HEIGHT).into_raw(),
            ZgpuCommands::GetStride => bar.read(regs::STRIDE).into_raw(),
            ZgpuCommands::GetStatus => {
                let status = u64::from(bar.read(regs::STATUS).into_raw());
                drop(bar);

                writer.write(&status)?;
                return Ok(0);
            }
            ZgpuCommands::SetQueueEnable => {
                let enable = reader.read::<u32>()?;

                if enable > 1 {
                    return Err(EINVAL);
                }

                bar.write(regs::QUEUE_ENABLE, regs::QUEUE_ENABLE::from_raw(enable));
                return Ok(0);
            }
            ZgpuCommands::SetRingSize => {
                bar.try_write(
                    regs::RING_SIZE,
                    regs::RING_SIZE::from_raw(reader.read::<u64>()?),
                )?;

                return Ok(0);
            }
            ZgpuCommands::SetRingStart => {
                bar.try_write(
                    regs::RING_START,
                    regs::RING_START::from_raw(reader.read::<u64>()?),
                )?;

                return Ok(0);
            }
            ZgpuCommands::SetQueueTail => {
                bar.try_write(
                    regs::RING_TAIL,
                    regs::RING_TAIL::from_raw(reader.read::<u64>()?),
                )?;

                return Ok(0);
            },
            ZgpuCommands::GetVramSize => {
                let size = device.vram_size;

                writer.write(&size)?;
                return Ok(0);
            },
        };

        writer.write(&value)?;
        Ok(0)
    }

    fn mmap(device: ArcBorrow<'_, ZgpuShared>, _file: &File, vma: &VmaNew) -> Result {
        vma.set_dontcopy();

        // set WC for VRAM
        unsafe {
            let vma = vma.as_ptr();

            (*vma).vm_page_prot = bindings::pgprot_writecombine((*vma).vm_page_prot);
            let res = bindings::vm_iomap_memory(vma, device.vram_start, device.vram_size as _);

            if res < 0 {
                return Err(ENOTTY);
            }
        }

        Ok(())
    }
}
