const posix = std.posix;
const std = @import("std");
const Dir = std.Io.Dir;

pub fn main() !void {
    const io = std.Io.Threaded.global_single_threaded.io();

    const bar0 = try Dir.cwd().openFile(io, "/sys/bus/pci/devices/0000:00:03.0/resource0", .{});
    defer bar0.close(io);

    const bar1 = try Dir.cwd().openFile(io, "/sys/bus/pci/devices/0000:00:03.0/resource1", .{
        .mode = .read_write,
    });
    defer bar1.close(io);

    const bar0_stat = try bar0.stat(io);
    const bar1_stat = try bar1.stat(io);

    const bar0_map = try posix.mmap(
        null,
        bar0_stat.size,
        .{ .READ = true },
        .{ .TYPE = .SHARED },
        bar0.handle,
        0,
    );

    const bar1_map = try posix.mmap(
        null,
        bar1_stat.size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        bar1.handle,
        0,
    );

    const regs: []volatile u32 = std.mem.bytesAsSlice(u32, bar0_map);
    const fb: []volatile u32 = std.mem.bytesAsSlice(u32, bar1_map);

    const width = regs[1];
    const heigth = regs[2];
    const stride = regs[3] / @sizeOf(u32);

    for (0..heigth) |j| {
        for (0..width) |i| {
            const red = 256 * i / width;
            const green = 256 * j / heigth;

            fb[j * stride  + i] = @intCast(red << 16 | green << 8 | 0x00);
        }
    }
}
