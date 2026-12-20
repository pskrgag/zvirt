const posix = std.posix;
const std = @import("std");
const Dir = std.Io.Dir;

const linux = std.os.linux;

const Get = enum(u32) {
    width = linux.IOCTL.IOR('|', 0x82, u32),
    height = linux.IOCTL.IOR('|', 0x83, u32),
    stride = linux.IOCTL.IOR('|', 0x84, u32),
    fb_size = linux.IOCTL.IOR('|', 0x85, u32),
    display_fb = linux.IOCTL.IOR('|', 0x86, u32),
    request_fb = linux.IOCTL.IOR('|', 0x87, u32),
};

fn get(fd: posix.fd_t, cmd: Get) !u32 {
    var value: u32 = undefined;
    if (linux.ioctl(fd, @intFromEnum(cmd), @intFromPtr(&value)) != 0)
        return error.IoctlFailed;
    return value;
}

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

    const gpu = try Dir.cwd().openFile(io, "/dev/zgpu0", .{ .mode = .read_write });
    defer gpu.close(io);

    const fd = gpu.handle;
    const width = try get(fd, .width);
    const heigth = try get(fd, .height);
    const stride_bytes = try get(fd, .stride);
    const stride = stride_bytes / @sizeOf(u32);
    const fb_size = stride_bytes * heigth;
    const bar_size = try get(fd, .fb_size);

    const bar1_map = try posix.mmap(
        null,
        bar_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        fd,
        0,
    );

    if (bar_size < fb_size * 2)
        @panic("fb is broken bro");

    if (fb_size % 4 != 0)
        @panic("gpu is broken bro");

    const fb0: []volatile u32 = std.mem.bytesAsSlice(u32, bar1_map[0..fb_size]);
    const fb1: []volatile u32 = @ptrCast(
        @alignCast(@volatileCast(bar1_map[fb_size .. fb_size * 2])),
    );
    const fbs = [_][]volatile u32{ fb0, fb1 };

    const r = 100;
    const speed = 50;

    var dx: isize = -speed;
    var dy: isize = -speed;
    var x: usize = width / 2;
    var y: usize = heigth / 2;

    while (true) {
        // Poll while gpu is drawing previous request
        while (try get(fd, .request_fb) != try get(fd, .display_fb)) {}

        const current = try get(fd, .display_fb);
        const fb = fbs[current ^ 1];

        try draw_cicle_at(io, fb, x, y, 100, heigth, width, stride);
        try io.sleep(.fromMilliseconds(16), .awake);

        if (x <= r or x + r >= width)
            dx = -dx;

        if (y <= r or y + r >= heigth)
            dy = -dy;

        x +%= @bitCast(dx);
        y +%= @bitCast(dy);

        const next = current ^ 1;
        if (linux.ioctl(fd, linux.IOCTL.IOW('|', 0x88, u32), @intFromPtr(&next)) != 0)
            return error.IoctlFailed;
    }
}
