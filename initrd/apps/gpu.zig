const posix = std.posix;
const std = @import("std");
const Dir = std.Io.Dir;

const linux = std.os.linux;

var Init: std.process.Init.Minimal = undefined;

const Get = enum(u32) {
    width = linux.IOCTL.IOR('|', 0x82, u32),
    height = linux.IOCTL.IOR('|', 0x83, u32),
    stride = linux.IOCTL.IOR('|', 0x84, u32),
    fb_size = linux.IOCTL.IOR('|', 0x85, u32),
    display_fb = linux.IOCTL.IOR('|', 0x86, u32),
    request_fb = linux.IOCTL.IOR('|', 0x87, u32),
    present_fb = linux.IOCTL.IOR('|', 0x88, u32),
};

const Pixel = struct {
    samples: [4]u32 = @splat(0),
};

const Tile = struct {
    x: u32,
    y: u32,
    pixels: [4 * 4]Pixel = @splat(Pixel{}),

    fn rectangle(self: *const Tile) Rectangle {
        return .{
            .a = .{ .x = self.x, .y = self.y },
            .d = .{ .x = self.x + 4, .y = self.y + 4 },
        };
    }
};

// A --- B
// |     |
// |     |
// C-----D
const Rectangle = struct {
    a: Point,
    d: Point,

    fn instersect(self: *const Rectangle, other: *const Rectangle) bool {
        return (self.a.x < other.d.x and other.a.x < self.d.x) and
            (self.a.y < other.d.y and other.a.y < self.d.y);
    }
};

const Triangle = struct {
    a: VertexFp,
    b: VertexFp,
    c: VertexFp,
    bounds: Rectangle,

    fn new(a: Vertex, b: Vertex, c: Vertex) !Triangle {
        var self = Triangle{
            .a = a.as_fp(),
            .b = b.as_fp(),
            .c = c.as_fp(),
            .bounds = Rectangle{
                .a = .{ .x = @min(a.pos.x, b.pos.x, c.pos.x), .y = @min(a.pos.y, b.pos.y, c.pos.y) },
                .d = .{ .x = @max(a.pos.x, b.pos.x, c.pos.x), .y = @max(a.pos.y, b.pos.y, c.pos.y) },
            },
        };

        //      C
        //     /
        //    /
        //   /
        //  A--------B
        //
        const cross = cross_product(vector_from_points(a.pos, b.pos), vector_from_points(a.pos, c.pos));
        if (cross == 0)
            return error.InvalidTriangle;

        if (cross < 0)
            std.mem.swap(VertexFp, &self.b, &self.c);

        return self;
    }

    fn draw(
        t: Triangle,
        tile: *Tile,
    ) void {
        if (!t.bounds.instersect(&tile.rectangle()))
            return;

        for (0..4) |i| {
            for (0..4) |j| {
                const f = point_color(t.a.point(), t.b.point(), t.c.point(), .{
                    .x = tile.x + @as(u32, @intCast(j)),
                    .y = tile.y + @as(u32, @intCast(i)),
                });

                for (f, 0..) |colors, idx| {
                    if (!std.mem.allEqual(f32, &colors, 0.0)) {
                        tile.pixels[i * 4 + j].samples[idx] = blendPacked(3, .{ t.a.color, t.b.color, t.c.color }, colors);
                    }
                }
            }
        }
    }

    fn rotate(self: *Triangle, by: u32) void {
        const center = PointFp{
            .x = (self.a.pos.x + self.b.pos.x + self.c.pos.x) / 3.0,
            .y = (self.a.pos.y + self.b.pos.y + self.c.pos.y) / 3.0,
        };

        self.a.pos = center.add(rotate_point_by(self.a.pos.sub(center), by));
        self.b.pos = center.add(rotate_point_by(self.b.pos.sub(center), by));
        self.c.pos = center.add(rotate_point_by(self.c.pos.sub(center), by));

        self.bounds = Rectangle{
            .a = .{
                .x = @intFromFloat(@min(self.a.pos.x, self.b.pos.x, self.c.pos.x)),
                .y = @intFromFloat(@min(self.a.pos.y, self.b.pos.y, self.c.pos.y)),
            },
            .d = .{
                .x = @intFromFloat(@max(self.a.pos.x, self.b.pos.x, self.c.pos.x)),
                .y = @intFromFloat(@max(self.a.pos.y, self.b.pos.y, self.c.pos.y)),
            },
        };
    }
};

fn get(fd: posix.fd_t, cmd: Get) !u32 {
    var value: u32 = undefined;

    if (linux.ioctl(fd, @backingInt(cmd), @intFromPtr(&value)) != 0)
        return error.IoctlFailed;

    return value;
}

fn circle(
    fb: []volatile u32,
    x: u32,
    y: u32,
    r: u32,
    heigth: usize,
    width: usize,
    stride: usize,
) void {
    std.debug.print("drawing at {} {} {}\n", .{ x, y, @TypeOf(y) });

    for (0..heigth) |j| {
        for (0..width) |i| {
            const dx = @as(i32, @intCast(i)) - @as(i32, @intCast(x));
            const dy = @as(i32, @intCast(j)) - @as(i32, @intCast(y));

            if (dx * dx + dy * dy <= r * r) {
                fb[j * stride + i] = @intCast(0xFF0000);
            }
        }
    }
}

fn bounding_circle(fd: posix.fd_t, width: u32, heigth: u32, stride: u32, fbs: [2][]volatile u32) !void {
    const r = 100;
    const speed = 50;

    var dx: isize = -speed;
    var dy: isize = -speed;
    var x: usize = width / 2;
    var y: usize = heigth / 2;

    while (true) {
        const current = try get(fd, .display_fb);
        const fb = fbs[current ^ 1];

        circle(fb, x, y, 100, heigth, width, stride);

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

fn get_k() !u32 {
    var it = Init.args.iterate();

    _ = it.skip();
    const arg = it.next() orelse return error.MissingArgument;
    return try std.fmt.parseInt(u32, arg, 10);
}

fn build_freq(fd: posix.fd_t, fbs: [2][]volatile u32, width: u32, heigth: u32, stride: u32) !void {
    var fb_idx = try get(fd, .display_fb) ^ 1;
    var fb = fbs[fb_idx];
    const k = try get_k() catch blk: {
        break :blk 4;
    };

    for (0..heigth) |i| {
        for (0..width) |j| {
            const k_f: f32 = @floatFromInt(k);
            const j_f: f32 = @floatFromInt(j);
            const w_f: f32 = @floatFromInt(width);
            const part = (1.0 + std.math.sin(2.0 * std.math.pi * k_f * j_f / w_f)) / 2.0;
            const value: u32 = @intFromFloat(255 * part);

            fb[i * stride + j] = value | (value << 8) | (value << 16);
        }
    }

    if (linux.ioctl(fd, linux.IOCTL.IOW('|', 0x88, u32), @intFromPtr(&fb_idx)) != 0)
        return error.IoctlFailed;
}

const Curve = struct {
    f: *const fn (f32) f32,
    color: u32,
};

const start_x = 10;

fn build_axes(
    fb: []volatile u32,
    width: u32,
    heigth: u32,
    stride: u32,
    color: u32,
) void {
    const r = 5;
    const start_y = heigth / 2;

    for (0..heigth) |i| {
        for (0..width) |j| {
            if (j >= start_x - r / 2 and j <= start_x + r / 2)
                fb[i * stride + j] = color;

            if (i >= start_y - r / 2 and i <= start_y + r / 2)
                fb[i * stride + j] = color;
        }
    }
}

fn build_graph(
    fb: []volatile u32,
    width: u32,
    heigth: u32,
    stride: u32,
    curves: []const Curve,
) void {
    const start_y = heigth / 2;
    const x_points = 20;
    const point_diff = (width - start_x) / x_points;

    for (start_x..width) |i| {
        const fi: f32 = @floatFromInt(i - start_x);
        const fdiff: f32 = @floatFromInt(point_diff);

        for (curves) |curve| {
            const y_cord = start_y -% @as(u32, @bitCast(@as(i32, @intFromFloat(curve.f(fi / fdiff) * fdiff))));
            if (y_cord < heigth)
                fb[y_cord * stride + i] = curve.color;
        }
    }
}

fn sin(x: f32) f32 {
    return std.math.sin(x);
}

fn sin_1(x: f32) f32 {
    return std.math.sin(x * 3.0) / 3.0;
}

fn sum_2(x: f32) f32 {
    var res: f32 = 0.0;

    for (0..2) |i| {
        const i_f: f32 = @floatFromInt(i);
        const mapped = i_f * 2.0 + 1.0;

        res += (1.0 / mapped) * std.math.sin(x * mapped);
    }

    return res;
}

fn sum_16(x: f32) f32 {
    var res: f32 = 0.0;

    for (0..16) |i| {
        const i_f: f32 = @floatFromInt(i);
        const mapped = i_f * 2.0 + 1.0;

        res += (1.0 / mapped) * std.math.sin(x * mapped);
    }

    return res;
}

fn sum_32(x: f32) f32 {
    var res: f32 = 0.0;

    for (0..32) |i| {
        const i_f: f32 = @floatFromInt(i);
        const mapped = i_f * 2.0 + 1.0;

        res += (1.0 / mapped) * std.math.sin(x * mapped);
    }

    return res;
}

const Vertex = struct {
    pos: Point,
    color: u32,

    fn as_fp(self: *const Vertex) VertexFp {
        return .{
            .pos = .{ .y = @floatFromInt(self.pos.y), .x = @floatFromInt(self.pos.x) },
            .color = self.color,
        };
    }
};

const VertexFp = struct {
    pos: PointFp,
    color: u32,

    fn point(self: *const VertexFp) Point {
        return .{ .x = @intFromFloat(self.pos.x), .y = @intFromFloat(self.pos.y) };
    }
};

const Point = struct {
    x: u32,
    y: u32,

    fn scale(self: *const Point, by: u32) Point {
        return .{ .x = self.x * by, .y = self.y * by };
    }
};

const PointFp = struct {
    x: f32,
    y: f32,

    fn as_point(self: *const PointFp) Point {
        return .{ .x = @intFromFloat(self.x), .y = @intFromFloat(self.y) };
    }

    fn sub(self: *const PointFp, other: PointFp) PointFp {
        return .{ .x = self.x - other.x, .y = self.y - other.y };
    }

    fn add(self: *const PointFp, other: PointFp) PointFp {
        return .{ .x = self.x + other.x, .y = self.y + other.y };
    }
};

const Vector = struct {
    dx: i32,
    dy: i32,
};

fn cross_product(v1: Vector, v2: Vector) i32 {
    return v1.dx * v2.dy - v2.dx * v1.dy;
}

fn vector_from_points(a: Point, b: Point) Vector {
    return Vector{ .dx = @bitCast(b.x -% a.x), .dy = @bitCast(b.y -% a.y) };
}

fn include_edge(cross: i32, v: Vector) bool {
    return cross == 0 and ((v.dy == 0 and v.dx < 0) or v.dy < 0);
}

fn frac(p: i32, sum: i32) f32 {
    return @as(f32, @floatFromInt(p)) / (@as(f32, @floatFromInt(sum)));
}

fn blendPacked(comptime N: usize, colors: [N]u32, w: [N]f32) u32 {
    var r: f32 = 0;
    var g: f32 = 0;
    var b: f32 = 0;

    for (0..N) |k| {
        r += @as(f32, @floatFromInt((colors[k] >> 16) & 0xFF)) * w[k];
        g += @as(f32, @floatFromInt((colors[k] >> 8) & 0xFF)) * w[k];
        b += @as(f32, @floatFromInt(colors[k] & 0xFF)) * w[k];
    }

    const r_u32: u32 = @intFromFloat(r);
    const g_u32: u32 = @intFromFloat(g);
    const b_u32: u32 = @intFromFloat(b);

    return (0xFF << 24) | (r_u32 << 16) | (g_u32 << 8) | b_u32;
}

// Expects clock-wise traversal
fn point_color_at(a: Point, b: Point, c: Point, p: Point) [3]f32 {
    const ab = vector_from_points(a, b);
    const bc = vector_from_points(b, c);
    const ca = vector_from_points(c, a);

    const p1 = cross_product(ab, vector_from_points(a, p));
    const p2 = cross_product(bc, vector_from_points(b, p));
    const p3 = cross_product(ca, vector_from_points(c, p));

    if ((p1 > 0 or include_edge(p1, ab)) and
        (p2 > 0 or include_edge(p2, bc)) and
        (p3 > 0 or include_edge(p3, ca)))
        return .{ frac(p2, p1 + p2 + p3), frac(p3, p1 + p2 + p3), frac(p1, p1 + p2 + p3) };

    return .{ 0.0, 0.0, 0.0 };
}

fn point_color(a: Point, b: Point, c: Point, p: Point) [4][3]f32 {
    const a_scaled = a.scale(4);
    const b_scaled = b.scale(4);
    const c_scaled = c.scale(4);
    const p_scaled = p.scale(4);

    const res1 = point_color_at(
        a_scaled,
        b_scaled,
        c_scaled,
        Point{ .x = p_scaled.x + 1, .y = p_scaled.y + 1 },
    );
    const res2 = point_color_at(
        a_scaled,
        b_scaled,
        c_scaled,
        Point{ .x = p_scaled.x + 3, .y = p_scaled.y + 1 },
    );
    const res3 = point_color_at(
        a_scaled,
        b_scaled,
        c_scaled,
        Point{ .x = p_scaled.x + 1, .y = p_scaled.y + 3 },
    );
    const res4 = point_color_at(
        a_scaled,
        b_scaled,
        c_scaled,
        Point{ .x = p_scaled.x + 3, .y = p_scaled.y + 3 },
    );

    return .{ res1, res2, res3, res4 };
}

// Each vertex follows a circle. So x = r * cos(a), y = r * sin(a).
//
// Next rotation moves x and y by A degrees, so x' = r * cos(a + A), y = r * sin(a + A)
//
// r * cos(a + A) = r * cos(a) * cos(A) - r * sin(a) * sin(A)
// r * sin(a + A) = r * sin(a) * cos(A) + r * cos(a) * sin(A)
//
// x' = x * cos(a) - y * sin(a)
// y' = y * cos(a) + x * sin(a)
fn rotate_point_by(p: PointFp, degree: u32) PointFp {
    const d = @as(f32, @floatFromInt(degree)) * std.math.pi / 180.0;

    const new_x = p.x * std.math.cos(d) - p.y * std.math.sin(d);
    const new_y = p.y * std.math.cos(d) + p.x * std.math.sin(d);

    return .{ .x = new_x, .y = new_y };
}

fn draw_with_tiles(
    fd: std.posix.fd_t,
    fbs: [2][]volatile u32,
    heigth: u32,
    width: u32,
    stride: u32,
    ctx: anytype,
) !void {
    const fb_idx = try get(fd, .display_fb) ^ 1;
    const fb = fbs[fb_idx];

    for (0..heigth / 4) |i| {
        for (0..width / 4) |j| {
            var tile = Tile{ .x = @intCast(j * 4), .y = @intCast(i * 4) };

            ctx.draw(&tile);

            for (0..4) |ti| {
                for (0..4) |tj| {
                    const idx = ti * 4 + tj;

                    fb[(tile.y + ti) * stride + tile.x + tj] = blendPacked(
                        4,
                        .{
                            tile.pixels[idx].samples[0],
                            tile.pixels[idx].samples[1],
                            tile.pixels[idx].samples[2],
                            tile.pixels[idx].samples[3],
                        },
                        .{ 0.25, 0.25, 0.25, 0.25 },
                    );
                }
            }
        }
    }

    if (linux.ioctl(fd, linux.IOCTL.IOW('|', 0x88, u32), @intFromPtr(&fb_idx)) != 0)
        return error.IoctlFailed;
}

pub fn main(init: std.process.Init.Minimal) !void {
    Init = init;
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

    if (bar_size < fb_size * 2) {
        @panic("fb is broken bro");
    }

    if (fb_size % 4 != 0)
        @panic("gpu is broken bro");

    const fb0: []volatile u32 = std.mem.bytesAsSlice(u32, bar1_map[0..fb_size]);
    const fb1: []volatile u32 = @ptrCast(
        @alignCast(@volatileCast(bar1_map[fb_size .. fb_size * 2])),
    );
    const fbs = [_][]volatile u32{ fb0, fb1 };

    if (false)
        try bounding_circle(fd, width, heigth, stride, fbs);

    if (false)
        try build_freq(fd, fbs, width, heigth, stride);

    if (false) {
        const fb_idx = try get(fd, .display_fb) ^ 1;
        const fb = fbs[fb_idx];
        @memset(fb, 0);

        build_axes(fb, width, heigth, stride, 0x00606060);
        build_graph(fb, width, heigth, stride, &.{
            .{ .f = sin, .color = 0x00FF0000 },
        });
        build_graph(fb, width, heigth, stride, &.{
            .{ .f = sum_2, .color = 0x000000FF },
        });
        build_graph(fb, width, heigth, stride, &.{
            .{ .f = sum_16, .color = 0x0000FFFF },
        });
        build_graph(fb, width, heigth, stride, &.{
            .{ .f = sum_32, .color = 0x00FF00FF },
        });

        if (linux.ioctl(fd, linux.IOCTL.IOW('|', 0x88, u32), @intFromPtr(&fb_idx)) != 0)
            return error.IoctlFailed;
    }

    if (false) {
        const size = 200;

        const t1 = try Triangle.new(
            .{ .pos = .{ .x = width / 2 - size, .y = heigth / 2 + size }, .color = 0x000000FF },
            .{ .pos = .{ .x = width / 2 + size, .y = heigth / 2 - size }, .color = 0x0000FF00 },
            .{ .pos = .{ .x = width / 2 + size, .y = heigth / 2 + size }, .color = 0x00FF0000 },
        );
        const t2 = try Triangle.new(
            .{ .pos = .{ .x = width / 2 - size, .y = heigth / 2 + size }, .color = 0x00FF0000 },
            .{ .pos = .{ .x = width / 2 + size, .y = heigth / 2 - size }, .color = 0x0000FF00 },
            .{ .pos = .{ .x = width / 2 - size, .y = heigth / 2 - size }, .color = 0x000000FF },
        );

        const Scene = struct {
            t1: Triangle,
            t2: Triangle,

            fn draw(self: *const @This(), tile: *Tile) void {
                self.t1.draw(tile);
                self.t2.draw(tile);
            }
        };

        try draw_with_tiles(fd, fbs, heigth, width, stride, Scene{
            .t1 = t1,
            .t2 = t2,
        });
    }

    if (true) {
        const size = 100;
        const degree = 5;

        // std.debug.print("here {} {} {} {}\n", .{b.y, a.y, b.y -% a.y, (b.y -% a.y)});

        const t1 = try Triangle.new(
            .{ .pos = .{ .x = width / 2 - size, .y = heigth / 2 + size }, .color = 0x000000FF },
            .{ .pos = .{ .x = width / 2 + size, .y = heigth / 2 - size }, .color = 0x0000FF00 },
            .{ .pos = .{ .x = width / 2 + size, .y = heigth / 2 + size }, .color = 0x00FF0000 },
        );
        const t2 = try Triangle.new(
            .{ .pos = .{ .x = width / 2 - size, .y = heigth / 2 + size }, .color = 0x00FF0000 },
            .{ .pos = .{ .x = width / 2 + size, .y = heigth / 2 - size }, .color = 0x0000FF00 },
            .{ .pos = .{ .x = width / 2 - size, .y = heigth / 2 - size }, .color = 0x000000FF },
        );

        const Scene = struct {
            t1: Triangle,
            t2: Triangle,

            fn draw(self: *@This(), tile: *Tile) void {
                self.t1.draw(tile);
                self.t2.draw(tile);
            }
        };

        var sc = Scene{ .t1 = t1, .t2 = t2 };

        while (true) {
            try draw_with_tiles(fd, fbs, heigth, width, stride, &sc);

            sc.t1.rotate(degree);
            sc.t2.rotate(degree);
        }
    }
}
