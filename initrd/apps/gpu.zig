const posix = std.posix;
const std = @import("std");
const Dir = std.Io.Dir;

const Bar0 = extern struct {
    version: u32 = 1,
    width: u32,
    heigth: u32,
    stride: u32,
    fb_size: u32,
    display_fb: u32,
    request_fb: u32,
};

fn draw_cicle_at(
    io: std.Io,
    fb: []volatile u32,
    x: usize,
    y: usize,
    r: usize,
    heigth: usize,
    width: usize,
    stride: usize,
) !void {
    for (0..heigth) |j| {
        for (0..width) |i| {
            const dx = @as(isize, @bitCast(i)) - @as(isize, @bitCast(x));
            const dy = @as(isize, @bitCast(j)) - @as(isize, @bitCast(y));

            if (dx * dx + dy * dy <= r * r) {
                fb[j * stride + i] = @intCast(0xFF0000);
            } else {
                fb[j * stride + i] = @intCast(0xFFFFFF);
            }

            if (i == heigth / 2 and j == width / 2)
                try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
}

pub fn main() !void {
    const io = std.Io.Threaded.global_single_threaded.io();

    const bar0 = try Dir.cwd().openFile(io, "/sys/bus/pci/devices/0000:00:03.0/resource0", .{
        .mode = .read_write,
    });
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
        .{ .READ = true, .WRITE = true },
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

    const bar0_regs: *volatile Bar0 = @ptrCast(bar0_map);
    const fb_size = bar0_regs.fb_size;

    if (bar1_stat.size < fb_size * 2)
        @panic("fb is broken bro");

    if (fb_size % 4 != 0)
        @panic("gpu is broken bro");

    const fb0: []volatile u32 = std.mem.bytesAsSlice(u32, bar1_map[0..fb_size]);
    const fb1: []volatile u32 = @ptrCast(
        @alignCast(@volatileCast(bar1_map[fb_size .. fb_size * 2])),
    );
    const fbs = [_][]volatile u32{ fb0, fb1 };

    const width = bar0_regs.width;
    const heigth = bar0_regs.heigth;
    const stride = bar0_regs.stride / @sizeOf(u32);

    const r = 100;
    const speed = 200;

    var dx: isize = -speed;
    var dy: isize = -speed;
    var x: usize = width / 2;
    var y: usize = heigth / 2;

    while (true) {
        // Poll while gpu is drawing previous request
        while (bar0_regs.request_fb != bar0_regs.display_fb) {}

        const current = bar0_regs.display_fb;
        const fb = fbs[current ^ 1];

        try draw_cicle_at(io, fb, x, y, 100, heigth, width, stride);
        try io.sleep(.fromMilliseconds(16), .awake);

        if (x <= r or x + r >= width)
            dx = -dx;

        if (y <= r or y + r >= heigth)
            dy = -dy;

        x +%= @bitCast(dx);
        y +%= @bitCast(dy);

        bar0_regs.request_fb = current ^ 1;
    }
}
