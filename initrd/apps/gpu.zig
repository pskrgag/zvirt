const posix = std.posix;
const std = @import("std");
const Dir = std.Io.Dir;

fn draw_cicle_at(
    fb: []volatile u32,
    x: usize,
    y: usize,
    r: usize,
    heigth: usize,
    width: usize,
    stride: usize,
) void {
    for (0..heigth) |j| {
        for (0..width) |i| {
            const dx = @as(isize, @bitCast(i)) - @as(isize, @bitCast(x));
            const dy = @as(isize, @bitCast(j)) - @as(isize, @bitCast(y));

            if (dx * dx + dy * dy <= r * r) {
                fb[j * stride + i] = @intCast(0xFF0000);
            } else {
                fb[j * stride + i] = @intCast(0xFFFFFF);
            }
        }
    }
}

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

    const r = 100;
    const speed = 7;

    var dx: isize = -speed;
    var dy: isize = -speed;
    var x: usize = width / 2;
    var y: usize = heigth / 2;

    while (true) {
        draw_cicle_at(fb, x, y, 100, heigth, width, stride);
        try io.sleep(.fromMilliseconds(16), .awake);

        if (x <= r or x + r >= width)
            dx = -dx;

        if (y <= r or y + r >= heigth)
            dy = -dy;

        x +%= @bitCast(dx);
        y +%= @bitCast(dy);
    }
}
