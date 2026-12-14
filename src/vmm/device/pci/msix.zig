//! MSI-X interrupts support

const std = @import("std");
const PciDeviceCore = @import("root.zig").PciDeviceCore;
const PciBus = @import("root.zig").PciBus;
const Vm = @import("../../root.zig").Vm;
const MmioDevice = @import("../root.zig").MmioDevice;

const log = std.log.scoped(.pci_msix);

const MessageControl = packed struct(u16) {
    table_count: u11,
    _reserved: u3 = 0,
    mask_all: u1 = 0,
    msix_enalbe: u1 = 0,
};

pub const TableEntry = packed struct {
    address_low: u32 = 0,
    address_high: u32 = 0,
    data: u32 = 0,

    // Masked by default
    vector: u32 = 1,
};

const pci_msix_cap = packed struct {
    cap_vndr: u8 = 0x11,
    cap_next: u8 = 0,
    msg_control: MessageControl,
    table: u32,
    pending_bit_array: u32,
};

const TableCountType = @FieldType(MessageControl, "table_count");
const MAX_IRQS = std.math.maxInt(TableCountType);

fn pba_size(irqs: usize) !usize {
    return (try std.math.divCeil(usize, irqs, 64)) * 8;
}

pub const Msix = struct {
    max_irqs: usize,
    table: [MAX_IRQS]TableEntry = @splat(.{}),
    cap: usize,
    mutex: std.Io.Mutex = .init,
    pba: [pba_size(MAX_IRQS) catch @compileError("Fix constant")]u8 = @splat(0),
    pci: *PciDeviceCore,
    bar: u8,

    const Self = @This();

    pub const State = struct {
        max_irqs: usize,
        table: [MAX_IRQS]TableEntry,
        cap: usize,
        pba: [pba_size(MAX_IRQS) catch @compileError("Fix constant")]u8,
        bar: u8,
    };

    pub fn snapshot(self: *const Self) State {
        return .{
            .max_irqs = self.max_irqs,
            .table = self.table,
            .cap = self.cap,
            .pba = self.pba,
            .bar = self.bar,
        };
    }

    pub fn from_snapshot(state: *const State, pci: *PciDeviceCore, alloc: std.mem.Allocator) !*Self {
        const self = try alloc.create(Self);

        self.* = .{
            .max_irqs = state.max_irqs,
            .table = state.table,
            .cap = state.cap,
            .pba = state.pba,
            .pci = pci,
            .bar = state.bar,
        };

        return self;
    }

    pub fn mmio_device(self: *Self) MmioDevice {
        return .{ .context = self, .read_fn = mmio_read, .write_fn = mmio_write };
    }

    pub fn new(pci: *PciDeviceCore, vm: *Vm, max_irqs: usize, alloc: std.mem.Allocator) !*Self {
        const self = try alloc.create(Self);
        errdefer alloc.destroy(self);

        if (max_irqs > MAX_IRQS)
            return error.InvalidNumberOfIrqs;

        const bar: u8 = try pci.allocate_bar(vm, 4096, .{ .Mmio = .{
            .context = self,
            .read_fn = mmio_read,
            .write_fn = mmio_write,
        } }, alloc);

        const table_size = max_irqs * @sizeOf(TableEntry);

        std.debug.assert(table_size % 8 == 0);

        const cap = pci_msix_cap{
            .msg_control = .{
                .table_count = @as(TableCountType, @truncate(max_irqs)) - 1,
            },
            .table = bar,
            .pending_bit_array = bar | @as(u32, @truncate(table_size)),
        };

        self.* = .{
            .max_irqs = max_irqs,
            .cap = try pci.config.add_capability(std.mem.asBytes(&cap)),
            .pci = pci,
            .bar = bar,
        };

        pci.config.set_write_write_mask(u16, 3 << 14, self.cap + 2);
        return self;
    }

    pub fn is_enabled(self: *Self, core: *PciDeviceCore, io: std.Io) bool {
        const control = core.read_config(u16, @intCast(self.cap + 2), io) catch {
            @panic("Corrupted config space?");
        };

        return (control & (1 << 15)) != 0 and (control & (1 << 14)) == 0;
    }

    fn signal_unsafe(self: *Self, idx: usize, lock: bool, io: std.Io) !bool {
        if (idx >= self.table.len)
            return error.OutOfBounds;

        const entry = blk: {
            if (lock) {
                try self.mutex.lock(io);
            }

            defer {
                if (lock) {
                    self.mutex.unlock(io);
                }
            }

            const entry = self.table[idx];

            if (entry.vector & 1 != 0 or !self.is_enabled(self.pci, io)) {
                const index = idx / 8;
                const offset = idx % 8;

                self.pba[index] |= @as(u8, 1) << @intCast(offset);
                return false;
            }

            break :blk self.table[idx];
        };

        try self.pci.vm.msi_signal(entry.address_low, entry.address_high, entry.data);
        return true;
    }

    pub fn signal(self: *Self, idx: usize, io: std.Io) !void {
        _ = try self.signal_unsafe(idx, true, io);
    }

    fn handle_table_write(self: *Self, offset: usize, data: []const u8, io: std.Io) !void {
        // only one entry for now
        std.debug.assert(offset % 4 == 0);
        std.debug.assert(data.len == 4);

        try self.mutex.lock(io);
        defer self.mutex.unlock(io);

        const val = std.mem.readInt(u32, data[0..@sizeOf(u32)], .little);

        const idx = offset / @sizeOf(TableEntry);
        const off = offset % @sizeOf(TableEntry);

        switch (off) {
            0 => self.table[idx].address_low = val,
            4 => self.table[idx].address_high = val,
            8 => self.table[idx].data = val,
            12 => {
                const pba_index = idx / 8;
                const pba_offset = idx % 8;
                const bit = @as(u8, 1) << @intCast(pba_offset);

                self.table[idx].vector = val;

                if (val & 1 == 0 and self.pba[pba_index] & bit != 0) {
                    // Clear the bit only if it was signaled.
                    if (try self.signal_unsafe(idx, false, io))
                        self.pba[pba_index] &= ~bit;
                }
            },
            else => unreachable,
        }
    }

    fn handle_table_read(self: *Self, offset: usize, io: std.Io) !u32 {
        // only one entry for now
        std.debug.assert(offset % 4 == 0);

        try self.mutex.lock(io);
        defer self.mutex.unlock(io);

        const idx = offset / @sizeOf(TableEntry);
        const off = offset % @sizeOf(TableEntry);

        return std.mem.readInt(u32, std.mem.asBytes(&self.table[idx])[off..][0..4], .little);
    }

    fn mmio_read(_self: *anyopaque, offset: usize, data: []u8, io: std.Io) !void {
        var self: *Self = @ptrCast(@alignCast(_self));
        const pba_offset = self.max_irqs * @sizeOf(TableEntry);
        const pba_sz = pba_size(self.max_irqs) catch unreachable;

        std.debug.assert(data.len == 4);
        log.debug("read from 0x{x}, data {x}\n", .{ offset, data });

        const val = if (offset < pba_offset)
            try self.handle_table_read(offset, io)
        else blk: {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);

            const real_offset = offset - pba_offset;

            if (real_offset + data.len > pba_sz)
                return error.InvalidRead;

            break :blk std.mem.readInt(u32, self.pba[real_offset..][0..4], .little);
        };

        std.mem.writeInt(u32, data[0..4], val, .little);
    }

    fn mmio_write(_self: *anyopaque, offset: usize, data: []const u8, io: std.Io) !void {
        var self: *Self = @ptrCast(@alignCast(_self));
        const pba_offset = self.max_irqs * @sizeOf(TableEntry);

        log.debug("write from 0x{x}, data {x}\n", .{ offset, data });
        if (offset < pba_offset) {
            try self.handle_table_write(offset, data, io);
        } else {
            // PBA is read-only
        }
    }

    pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
        alloc.destroy(self);
    }
};

comptime {
    std.debug.assert(@sizeOf(TableEntry) == 16);
}
