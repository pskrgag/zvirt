//! DeviceBus for x86

const std = @import("std");
const VmConsoleConfig = @import("../../root.zig").VmConsoleConfig;
const DeviceConfig = @import("../../root.zig").DeviceConfig;
const IoResult = @import("kvm").IoResult;
const Vm = @import("../../root.zig").Vm;
const VirtioMmioDevice = @import("../../device/virtio/mmio.zig").VirtioMmioDevice;
const VirtioPciDevice = @import("../../device/virtio/pci.zig").VirtioPciDevice;
const PciDevice = @import("../../device/pci/root.zig").PciDevice;
const RestoreParams = @import("../../device/virtio/root.zig").RestoreParams;
const layout = @import("layout.zig");
const IrqAllocator = @import("vm.zig").IrqAllocator;
const EventSource = @import("../../root.zig").EventSource;
const MmioAlloc = @import("../../device/mmio_alloc.zig").MmioAlloc;
const Device = @import("../../device/root.zig").Device;
const Zgpu = @import("../../device/zgpu/zgpu.zig").ZGpu;

const io_bus_struct = @import("io_bus.zig");
const mmio_bus_struct = @import("mmio_bus.zig");

io_bus: io_bus_struct,
mmio_bus: *mmio_bus_struct,

const Self = @This();

pub fn lookup_device(self: *Self, name: []const u8) ?Device {
    for (self.mmio_bus.virtio_devs.items) |entry| {
        const dev = switch (entry) {
            inline else => |transport| transport.device.device(),
        };

        if (std.mem.eql(u8, dev.name, name))
            return dev;
    }

    if (self.io_bus.pci_bus()) |bus| {
        for (bus.devices) |slot| {
            const dev = switch (slot orelse continue) {
                .Brigde => continue,
                .Virtio => |dev| switch (dev) {
                    inline else => |transport| transport.device.device(),
                },
                .Zgpu => |dev| blk: {
                    var d = dev;
                    break :blk d.device();
                },
            };

            if (std.mem.eql(u8, dev.name, name))
                return dev;
        }
    }

    return null;
}

pub const State = struct {
    io: io_bus_struct.State = .{},
    mmio: mmio_bus_struct.State = .{},

    pub fn deinit(self: *State, alloc: std.mem.Allocator) void {
        self.io.deinit(alloc);
        self.mmio.deinit(alloc);
    }
};

pub fn snapshot(self: *Self, alloc: std.mem.Allocator, io: std.Io) !State {
    return .{
        .io = try self.io_bus.snapshot(alloc, io),
        .mmio = try self.mmio_bus.snapshot(alloc),
    };
}

pub fn attach_console(
    self: *Self,
    console: *const VmConsoleConfig,
    vm: *Vm,
    state: ?*const State,
    alloc: std.mem.Allocator,
) !void {
    const io_state = if (state) |snapshot_state| &snapshot_state.io else null;

    try self.io_bus.attach_console(console, vm, io_state, alloc);
}

pub fn deinit(self: *Self, alloc: std.mem.Allocator, io: std.Io) void {
    self.mmio_bus.deinit(alloc, io);
    self.io_bus.deinit(alloc, io);
}

pub fn handle_event(
    self: *Self,
    source: EventSource,
    id: u10,
    ctx: u19,
    io: std.Io,
) !void {
    switch (source) {
        .io_bus => try self.io_bus.handle_event(id, io),
        .virtio => try self.mmio_bus.handle_event(id, ctx, io),
        .pci => {
            const bus = self.io_bus.pci_bus() orelse return error.UnknownPciDevice;

            if (id >= bus.devices.len)
                return error.UnknownPciDevice;

            const dev = bus.device(id) orelse return error.UnknownPciDevice;
            try dev.handle_event(ctx, io);
        },
        else => unreachable,
    }
}

pub fn handle_io(self: *Self, io_request: anytype, io: std.Io) !void {
    return self.io_bus.handle_io(io_request, io);
}

pub fn handle_mmio(self: *Self, mmio_request: anytype, io: std.Io) !?IoResult {
    return self.mmio_bus.handle_mmio(mmio_request, io);
}

pub fn from_snapshot(
    state: *const State,
    alloc: std.mem.Allocator,
    io: std.Io,
) !Self {
    var mmio_bus = try mmio_bus_struct.from_snapshot(&state.mmio, alloc);
    errdefer mmio_bus.deinit(alloc, io);

    return .{
        .mmio_bus = mmio_bus,
        .io_bus = try io_bus_struct.from_snapshot(&state.io, alloc, io),
    };
}

pub fn restore_devices(
    self: *Self,
    state: *const State,
    config: *const DeviceConfig,
    vm: *Vm,
    alloc: std.mem.Allocator,
    io: std.Io,
) !void {
    try self.mmio_bus.restore_devices(&state.mmio, config, vm, alloc, io);

    if (state.io.pci) |*saved_bus| {
        const bus = self.io_bus.pci_bus() orelse return error.InvalidSnapshot;

        for (saved_bus.devices.list.items, 0..) |*entry, slot| {
            const params: ?RestoreParams = switch (entry.*) {
                .Brigde => null,
                .Virtio => |*device| switch (device.*) {
                    .block => blk: {
                        if (config.block_device.path.len == 0) {
                            return error.MissingBlockDevicePath;
                        }
                        break :blk .{ .block = .{ .path = config.block_device.path } };
                    },
                    .net => return error.UnsupportedSnapshotDevice,
                },
            };

            // TODO: when more devices appear add sane ID allocator.
            const name: []const u8 = switch (entry.*) {
                .Brigde => "",
                .Virtio => |device| switch (device) {
                    .block => "block0",
                    .net => "net0",
                },
            };

            const dev = try PciDevice.from_snapshot(name, entry, params, bus, vm, alloc, io);
            const stored = bus.attach(dev, slot) catch |err| {
                var owned = dev;
                owned.deinit(alloc, io);
                return err;
            };

            for (0..stored.num_bars()) |i| {
                if (stored.bar_mmio(i)) |bar| {
                    try self.mmio_bus.register_range(bar.base, bar.size, "Restored PCI BAR", bar.dev);
                }
            }
            try stored.register_events(vm, @intCast(slot));
        }
    }
}

pub fn new(pci_range: ?layout.MemorySlot, alloc: std.mem.Allocator, io: std.Io) !Self {
    var mmio_bus = try mmio_bus_struct.new(alloc);
    errdefer mmio_bus.deinit(alloc, io);

    return .{
        .mmio_bus = mmio_bus,
        .io_bus = try io_bus_struct.new(pci_range, alloc),
    };
}

pub fn setup_devices(
    self: *Self,
    config: *const DeviceConfig,
    mmio_alloc: *MmioAlloc,
    vm: *Vm,
    irq_alloc: *IrqAllocator,
    alloc: std.mem.Allocator,
    io: std.Io,
) !void {
    if (config.block_device.path.len != 0) {
        if (!config.pci) {
            const base = mmio_alloc.alloc_page();
            const irq = irq_alloc.allocate() orelse return error.CannotAllocateIrq;

            errdefer irq_alloc.free(irq);

            var dev = try VirtioMmioDevice.new(
                "block0",
                base,
                .{ .BlockDevice = .{
                    .path = config.block_device.path,
                    .async = config.block_device.async,
                } },
                vm,
                @truncate(irq),
                alloc,
                io,
            );
            errdefer dev.deinit(alloc, io);

            try self.mmio_bus.register_device(vm, dev);
        } else {
            var dev = try VirtioPciDevice.new(
                "block0",
                .{ .BlockDevice = .{
                    .path = config.block_device.path,
                    .async = config.block_device.async,
                } },
                self.io_bus.pci_bus().?,
                vm,
                alloc,
                io,
            );
            const pci_dev = self.io_bus.attach_pci_device(PciDevice{ .Virtio = dev }, 1) catch |err| {
                dev.deinit(alloc, io);
                return err;
            };
            const bars = pci_dev.num_bars();

            for (0..bars) |i| {
                if (pci_dev.bar_mmio(i)) |bar|
                    try self.mmio_bus.register_range(bar.base, bar.size, "PCI BAR block", bar.dev);
            }

            try pci_dev.register_events(vm, 1);
        }
    }

    if (config.network) |net| {
        if (!config.pci) {
            const base = mmio_alloc.alloc_page();
            const irq = irq_alloc.allocate() orelse return error.CannotAllocateIrq;

            errdefer irq_alloc.free(irq);

            var dev = try VirtioMmioDevice.new(
                "net0",
                base,
                .{ .NetDevice = .{ .mac = net.mac, .iface = net.iface } },
                vm,
                @truncate(irq),
                alloc,
                io,
            );
            errdefer dev.deinit(alloc, io);

            try self.mmio_bus.register_device(vm, dev);
        } else {
            var dev = try VirtioPciDevice.new(
                "net0",
                .{ .NetDevice = .{ .mac = net.mac, .iface = net.iface } },
                self.io_bus.pci_bus().?,
                vm,
                alloc,
                io,
            );
            const pci_dev = self.io_bus.attach_pci_device(PciDevice{ .Virtio = dev }, 2) catch |err| {
                dev.deinit(alloc, io);
                return err;
            };
            const bars = pci_dev.num_bars();

            for (0..bars) |i| {
                if (pci_dev.bar_mmio(i)) |bar|
                    try self.mmio_bus.register_range(bar.base, bar.size, "PCI BAR net", bar.dev);
            }

            try pci_dev.register_events(vm, 2);
        }
    }

    if (config.gpu) |_| {
        if (config.pci == false)
            @panic("Gpu only works with PCI");

        var g = try Zgpu.new(self.io_bus.pci_bus().?, vm, alloc, io);

        const pci_dev = self.io_bus.attach_pci_device(PciDevice{ .Zgpu = g }, 3) catch |err| {
            g.deinit(alloc);
            return err;
        };

        const bars = pci_dev.num_bars();

        for (0..bars) |i| {
            if (pci_dev.bar_mmio(i)) |bar|
                try self.mmio_bus.register_range(bar.base, bar.size, "PCI BAR gpu", bar.dev);
        }

        try pci_dev.register_events(vm, 3);
    }
}
