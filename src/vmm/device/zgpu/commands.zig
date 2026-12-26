//! ZGPU commands parser

const std = @import("std");

const Opcode = enum(u16) {
    BeginRenderPass = 1,
    DrawTriangle = 2,
    Present = 3,
    EndRenderPass = 4,

    fn payload_size(self: *const Opcode) usize {
        return switch (self.*) {
            .BeginRenderPass => @sizeOf(RenderPass),
            .DrawTriangle => @sizeOf([3]Vertex),
            .Present, .EndRenderPass => 0,
        };
    }
};

const CommandHeader = extern struct {
    opcode: u16,
    length: u16,
};

pub const Vertex = extern struct {
    x: f32,
    y: f32,
    color: u32,
};

pub const LoadOp = enum(u32) {
    Clear = 0,
    Load = 1,
};

pub const RenderPass = extern struct {
    load_op: LoadOp,
    clear_color: u32,
};

pub const Command = union(Opcode) {
    BeginRenderPass: RenderPass,
    DrawTriangle: [3]Vertex,
    Present,
    EndRenderPass,
};

pub fn marshal(cmds: []const Command, buffer: []u8) !usize {
    var writer = std.Io.Writer.fixed(buffer);
    var in_pass = false;

    for (cmds) |c| {
        const op = switch (c) {
            .Present => Opcode.Present,
            .EndRenderPass => Opcode.EndRenderPass,
            .BeginRenderPass => Opcode.BeginRenderPass,
            .DrawTriangle => Opcode.DrawTriangle,
        };

        try writer.writeStruct(
            CommandHeader{
                .length = @intCast(op.payload_size() + @sizeOf(CommandHeader)),
                .opcode = @backingInt(op),
            },
            .little,
        );

        switch (op) {
            .BeginRenderPass => {
                if (in_pass)
                    return error.NestedRenderPass;

                try writer.writeStruct(c.BeginRenderPass, .little);
                in_pass = true;
            },
            .DrawTriangle => {
                if (!in_pass)
                    return error.DrawOutsideRenderPass;

                for (c.DrawTriangle) |i| {
                    if (!std.math.isFinite(i.x) or !std.math.isFinite(i.y))
                        return error.InvalidVertex;

                    try writer.writeStruct(i, .little);
                }
            },
            .EndRenderPass => {
                in_pass = false;
            },
            else => {},
        }
    }

    return writer.end;
}

pub fn parse(data: []const u8, alloc: std.mem.Allocator) ![]Command {
    var reader = std.Io.Reader.fixed(data);
    var commands: std.ArrayList(Command) = .empty;
    errdefer commands.deinit(alloc);

    var in_pass = false;

    while (reader.bufferedLen() != 0) {
        const header = try reader.takeStruct(CommandHeader, .little);
        const opcode = std.enums.fromInt(Opcode, header.opcode) orelse
            return error.InvalidOpcode;
        const payload_size = opcode.payload_size();

        if (header.length != @sizeOf(CommandHeader) + payload_size)
            return error.InvalidLength;

        switch (opcode) {
            .BeginRenderPass => {
                if (in_pass)
                    return error.NestedRenderPass;

                const load_op = std.enums.fromInt(LoadOp, try reader.takeInt(u32, .little)) orelse
                    return error.InvalidLoadOp;

                try commands.append(alloc, .{ .BeginRenderPass = .{
                    .load_op = load_op,
                    .clear_color = try reader.takeInt(u32, .little),
                } });
                in_pass = true;
            },
            .DrawTriangle => {
                if (!in_pass)
                    return error.DrawOutsideRenderPass;

                var vertices: [3]Vertex = undefined;

                for (&vertices) |*vertex| {
                    vertex.* = try reader.takeStruct(Vertex, .little);

                    if (!std.math.isFinite(vertex.x) or !std.math.isFinite(vertex.y))
                        return error.InvalidVertex;
                }

                try commands.append(alloc, .{ .DrawTriangle = vertices });
            },
            .EndRenderPass => {
                if (!in_pass)
                    return error.UnexpectedEndRenderPass;

                try commands.append(alloc, .EndRenderPass);
                in_pass = false;
            },
            .Present => {
                if (in_pass or reader.bufferedLen() != 0)
                    return error.InvalidPresent;

                try commands.append(alloc, .Present);
            },
        }
    }

    if (in_pass)
        return error.UnclosedRenderPass;

    return commands.toOwnedSlice(alloc);
}

test "zgpu command buffer" {
    const alloc = std.testing.allocator;
    const begin = "\x01\x00\x0c\x00";
    const clear = begin ++ "\x00\x00\x00\x00\x33\x22\x11\x00";
    const load = begin ++ "\x01\x00\x00\x00\x00\x00\x00\x00";
    const end = "\x04\x00\x04\x00";
    const triangle = "\x02\x00\x28\x00" ++ @as([32]u8, @splat(0)) ++ "\xff\x00\x00\x00";
    const present = "\x03\x00\x04\x00";

    const commands = try parse(clear ++ triangle ++ end ++ present, alloc);
    defer alloc.free(commands);

    try std.testing.expectEqual(4, commands.len);
    try std.testing.expectEqual(0x112233, commands[0].BeginRenderPass.clear_color);
    try std.testing.expectEqual(0xff, commands[1].DrawTriangle[2].color);
    try std.testing.expect(commands[2] == .EndRenderPass);
    try std.testing.expect(commands[3] == .Present);

    const passes = try parse(clear ++ end ++ load ++ triangle ++ end, alloc);
    defer alloc.free(passes);

    try std.testing.expectEqual(LoadOp.Load, passes[2].BeginRenderPass.load_op);
    try std.testing.expectError(error.InvalidOpcode, parse("\x05\x00\x04\x00", alloc));
    try std.testing.expectError(error.InvalidLength, parse("\x01\x00\x04\x00", alloc));
    try std.testing.expectError(error.EndOfStream, parse(clear ++ triangle[0..39], alloc));
    try std.testing.expectError(error.InvalidLoadOp, parse(begin ++ "\x02\x00\x00\x00", alloc));
    try std.testing.expectError(error.InvalidPresent, parse(present ++ present, alloc));
    try std.testing.expectError(error.InvalidPresent, parse(clear ++ present, alloc));
    try std.testing.expectError(error.NestedRenderPass, parse(clear ++ load, alloc));
    try std.testing.expectError(error.DrawOutsideRenderPass, parse(triangle, alloc));
    try std.testing.expectError(error.UnexpectedEndRenderPass, parse(end, alloc));
    try std.testing.expectError(error.UnclosedRenderPass, parse(clear, alloc));
}
