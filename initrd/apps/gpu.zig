const posix = std.posix;
const std = @import("std");
const Dir = std.Io.Dir;

pub fn main() !void {
    const io = std.Io.Threaded.global_single_threaded.io();

    // const bar0 = try Dir.cwd().openFile(io, "/sys/bus/pci/devices/0000:00:03.0/resource0", .{});
    // defer bar0.close(io);

    const bar1 = try Dir.cwd().openFile(io, "/sys/bus/pci/devices/0000:00:03.0/resource1", .{
        .mode = .read_write,
    });
    defer bar1.close(io);

    // const bar0_stat = try bar0.stat(io);
    const bar1_stat = try bar1.stat(io);

    // const bar0_map = try posix.mmap(
    //     null,
    //     bar0_stat.size,
    //     .{ .READ = true },
    //     .{ .TYPE = .SHARED },
    //     bar0.handle,
    //     0,
    // );

    const bar1_map = try posix.mmap(
        null,
        bar1_stat.size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        bar1.handle,
        0,
    );

    // const regs: []volatile u32 = std.mem.bytesAsSlice(u32, bar0_map);
    const fb: []volatile u32 = std.mem.bytesAsSlice(u32, bar1_map);

    // std.debug.print("{}\n", .{regs[0]});
    // std.debug.print("{}\n", .{regs[1]});
    // std.debug.print("{}\n", .{regs[2]});
    // std.debug.print("{}\n", .{regs[3]});

    @memset(fb, 0x0000FFFF);
    // for (fb) |*pixel| {
    //     pixel.* = 0x0000FFFF;
    // }
}
