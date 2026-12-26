const std = @import("std");
const Dir = std.Io.Dir;
const linux = std.os.linux;
const posix = std.posix;
const commands = @import("commands");

const Descriptor = extern struct {
    start: u64,
    size: u32,
    id: u32,
};
const Get = enum(u32) {
    width = linux.IOCTL.IOR('|', 0x82, u32),
    height = linux.IOCTL.IOR('|', 0x83, u32),
    stride = linux.IOCTL.IOR('|', 0x84, u32),
    vram_size = linux.IOCTL.IOR('|', 0x85, u64),
    status = linux.IOCTL.IOR('|', 0x86, u64),
};

const Set = enum(u32) {
    queue_tail = linux.IOCTL.IOW('|', 0x87, u64),
    ring_start = linux.IOCTL.IOW('|', 0x88, u64),
    ring_size = linux.IOCTL.IOW('|', 0x89, u64),
    queue_enable = linux.IOCTL.IOW('|', 0x8a, u32),
};

fn get(fd: posix.fd_t, cmd: Get) !u32 {
    var value: u32 = undefined;

    if (linux.ioctl(fd, @backingInt(cmd), @intFromPtr(&value)) != 0)
        return error.IoctlFailed;

    return value;
}

fn set(fd: posix.fd_t, cmd: Set, value: u64) !void {
    if (linux.ioctl(fd, @backingInt(cmd), @intFromPtr(&value)) != 0)
        return error.IoctlFailed;
}

var Init: std.process.Init.Minimal = undefined;

pub fn main(init: std.process.Init.Minimal) !void {
    Init = init;
    const io = std.Io.Threaded.global_single_threaded.io();

    const gpu = try Dir.cwd().openFile(io, "/dev/zgpu0", .{ .mode = .read_write });
    defer gpu.close(io);

    const fd = gpu.handle;
    const heigth = try get(fd, .height);
    const stride_bytes = try get(fd, .stride);
    const fb_size = stride_bytes * heigth;
    const vram_size = try get(fd, .vram_size);

    const vram = try posix.mmap(
        null,
        vram_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        fd,
        0,
    );

    try set(fd, .ring_start, 0);
    try set(fd, .ring_size, 4096 + 4);
    try set(fd, .queue_enable, 1);

    const size = try commands.marshal(&.{
        .{ .BeginRenderPass = .{ .load_op = .Clear, .clear_color = 0 } },
        .{ .DrawTriangle = .{
            .{ .x = 320, .y = 80, .color = 0x00FF0000 },
            .{ .x = 520, .y = 400, .color = 0x00FF0000 },
            .{ .x = 120, .y = 400, .color = 0x00FF0000 },
        } },
        .EndRenderPass,
        .Present,
    }, vram[6000..]);

    const queue: []volatile Descriptor = @ptrCast(
        @alignCast(@volatileCast(vram[64..])),
    );

    queue[0] = Descriptor{ .start = 6000, .size = @intCast(size), .id = 0 };

    try set(fd, .queue_tail, 1);
    _ = fb_size;
}
