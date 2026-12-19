// SPDX-License-Identifier: GPL-2.0

use kernel::prelude::*;

module! {
    type: Zgpu,
    name: "zgpu",
    authors: ["Pavel Skripkin"],
    description: "Virtual GPU driver",
    license: "GPL",
}

struct Zgpu;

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
