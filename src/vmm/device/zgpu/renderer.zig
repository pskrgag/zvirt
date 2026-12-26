//! Rendering backend

const commands = @import("commands.zig");
const std = @import("std");

pub const Fb = struct {
    pixels: []u32,
    width: u32,
    heigth: u32,
    stride: u32,
};

const Color = struct {
    r: u8,
    g: u8,
    b: u8,

    fn from_xrgb8888(val: u32) Color {
        return .{ .b = @truncate(val), .g = @truncate(val >> 8), .r = @truncate(val >> 16) };
    }

    fn xrgb8888(self: *const Color) u32 {
        return (@as(u32, self.r) << 16) | (@as(u32, self.g) << 8) | self.b;
    }

    fn blend(comptime N: usize, colors: [N]Color, w: [N]f32) Color {
        var r: f32 = 0;
        var g: f32 = 0;
        var b: f32 = 0;

        for (0..N) |k| {
            r += @as(f32, @floatFromInt(colors[k].r)) * w[k];
            g += @as(f32, @floatFromInt(colors[k].g)) * w[k];
            b += @as(f32, @floatFromInt(colors[k].b)) * w[k];
        }

        const r_u32: u8 = @intFromFloat(r);
        const g_u32: u8 = @intFromFloat(g);
        const b_u32: u8 = @intFromFloat(b);

        return .{ .r = r_u32, .b = b_u32, .g = g_u32 };
    }
};

const Vector = struct {
    dx: i64,
    dy: i64,

    fn from_points(a: Point, b: Point) Vector {
        return .{ .dx = b.x - a.x, .dy = b.y - a.y };
    }

    fn cross_product(v1: *const Vector, v2: Vector) i64 {
        return v1.dx * v2.dy - v2.dx * v1.dy;
    }
};

const Pixel = struct {
    samples: [4]Color,
};

const Tile = struct {
    x: u32,
    y: u32,
    pixels: [4 * 4]Pixel = undefined,

    fn rectangle(self: *const Tile) Rectangle {
        return .{
            .a = .{ .x = self.x * 4, .y = self.y * 4 },
            .d = .{ .x = (self.x + 4) * 4, .y = (self.y + 4) * 4 },
        };
    }
};

const Point = struct {
    x: i64,
    y: i64,
};

const Rectangle = struct {
    a: Point,
    d: Point,

    fn intersect(self: *const Rectangle, other: *const Rectangle) bool {
        return (self.a.x < other.d.x and other.a.x < self.d.x) and
            (self.a.y < other.d.y and other.a.y < self.d.y);
    }
};

const Vertex = struct {
    pos: Point,
    color: Color,

    fn new(v: commands.Vertex) ?Vertex {
        if (@abs(v.x) > 0x10000000 or @abs(v.y) > 0x10000000)
            return null;

        return .{
            .pos = .{ .x = @intFromFloat(@round(v.x * 4)), .y = @intFromFloat(@round(v.y * 4)) },
            .color = Color.from_xrgb8888(v.color),
        };
    }
};

const Triangle = struct {
    a: Vertex,
    b: Vertex,
    c: Vertex,
    bounds: Rectangle,

    fn new(vertices: [3]commands.Vertex) ?Triangle {
        const a = Vertex.new(vertices[0]) orelse return null;
        const b = Vertex.new(vertices[1]) orelse return null;
        const c = Vertex.new(vertices[2]) orelse return null;

        var self = Triangle{
            .a = a,
            .b = b,
            .c = c,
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
        const cross = Vector.from_points(a.pos, b.pos).cross_product(Vector.from_points(a.pos, c.pos));
        if (cross == 0)
            return null;

        if (cross < 0)
            std.mem.swap(Vertex, &self.b, &self.c);

        return self;
    }

    fn include_edge(cross: i64, v: Vector) bool {
        return cross == 0 and ((v.dy == 0 and v.dx < 0) or v.dy < 0);
    }

    fn color_at_point(self: *const Triangle, p: Point) ?Color {
        const ab = Vector.from_points(self.a.pos, self.b.pos);
        const bc = Vector.from_points(self.b.pos, self.c.pos);
        const ca = Vector.from_points(self.c.pos, self.a.pos);

        const p1 = ab.cross_product(Vector.from_points(self.a.pos, p));
        const p2 = bc.cross_product(Vector.from_points(self.b.pos, p));
        const p3 = ca.cross_product(Vector.from_points(self.c.pos, p));

        if (!(p1 > 0 or include_edge(p1, ab)) or
            !(p2 > 0 or include_edge(p2, bc)) or
            !(p3 > 0 or include_edge(p3, ca)))
            return null;

        const area: f32 = @floatFromInt(p1 + p2 + p3);

        return Color.blend(3, .{ self.a.color, self.b.color, self.c.color }, .{
            @as(f32, @floatFromInt(p2)) / area,
            @as(f32, @floatFromInt(p3)) / area,
            @as(f32, @floatFromInt(p1)) / area,
        });
    }

    fn draw(self: *const Triangle, tile: *Tile) void {
        if (!self.bounds.intersect(&tile.rectangle()))
            return;

        for (&tile.pixels, 0..) |*pixel, i| {
            const x = (tile.x + i % 4) * 4;
            const y = (tile.y + i / 4) * 4;

            for (&pixel.samples, 0..) |*sample, j| {
                sample.* = self.color_at_point(.{
                    .x = @intCast(x + 1 + 2 * (j % 2)),
                    .y = @intCast(y + 1 + 2 * (j / 2)),
                }) orelse continue;
            }
        }
    }
};

fn render_pass(fb: Fb, pass: commands.RenderPass, draws: []const commands.Command) void {
    var y: u32 = 0;

    while (y < fb.heigth) : (y += 4) {
        var x: u32 = 0;

        while (x < fb.width) : (x += 4) {
            var tile = Tile{ .x = x, .y = y };

            for (&tile.pixels, 0..) |*pixel, i| {
                const px = x + i % 4;
                const py = y + i / 4;

                const color = switch (pass.load_op) {
                    .Clear => pass.clear_color,
                    .Load => if (px < fb.width and py < fb.heigth)
                        fb.pixels[py * fb.stride + px]
                    else
                        0,
                };

                pixel.samples = @splat(Color.from_xrgb8888(color));
            }

            for (draws) |draw| {
                const triangle = Triangle.new(draw.DrawTriangle) orelse continue;

                triangle.draw(&tile);
            }

            for (&tile.pixels, 0..) |*pixel, i| {
                const px = x + i % 4;
                const py = y + i / 4;

                if (px >= fb.width or py >= fb.heigth)
                    continue;

                fb.pixels[py * fb.stride + px] = Color.blend(4, pixel.samples, @splat(0.25)).xrgb8888();
            }
        }
    }
}

pub fn execute(fb: Fb, cmds: []const commands.Command) bool {
    var start: usize = 0;

    for (cmds, 0..) |cmd, i| {
        switch (cmd) {
            .BeginRenderPass => start = i,
            .DrawTriangle => {},
            .EndRenderPass => render_pass(fb, cmds[start].BeginRenderPass, cmds[start + 1 .. i]),
            .Present => return true,
        }
    }

    return false;
}
