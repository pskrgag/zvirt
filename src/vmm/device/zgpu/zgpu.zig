//! ZGPU
const sdl = @import("sdl");
const std = @import("std");
const PciDeviceCore = @import("../pci/root.zig").PciDeviceCore;
const PciBus = @import("../pci/root.zig").PciBus;
const Device = @import("../root.zig").Device;
const LatencyStat = @import("../../stat/root.zig").LatencyStat;
const Vm = @import("../../root.zig").Vm;
const log = std.log.scoped(.gpu);
const mmap = @import("test_utils").mmap;
const commads = @import("commands.zig");
const renderer = @import("renderer.zig");

const StopFlag = std.atomic.Value(bool);
const FbIndex = std.atomic.Value(u32);
const VramPtr = u64;

// In hertz
const FREQUENCY = 60;

const DISPLAY_STOPPED = std.math.maxInt(u32);

const ZGPU_VENDOR_ID = 0xCAFE;
const ZGPU_DEVICE_ID = 0xCAFE;
const ZGPU_DEVICE_SUBCLASS = 0x80;

const HEIGTH = 720;
const WIDTH = 1280;

const VRAM_SIZE = 1 << 30;

const QueueStatus = enum(u32) {
    disabled = 0,
    ready = 1,
    invalid_start = 2,
    invalid_size = 3,
    invalid_tail = 4,
};

const Descriptor = extern struct {
    start: VramPtr,
    size: u32,
    id: u32,
};

const Bar0 = extern struct {
    version: u32 = 1,
    width: u32,
    heigth: u32,
    stride: u32,
    _pad: u32 = 0,
    status: QueueStatus = .disabled,

    ring_tail: u64 = 0,
    ring_start: VramPtr = 0,
    ring_size: VramPtr = 0,
    queue_enable: u32 = 0,
    padding: u32 = 0,

    fn enable(self: *Bar0, vram_len: usize) QueueStatus {
        // Cache line boundary
        const header_bytes = 64;
        const descriptor_bytes = @sizeOf(Descriptor);

        if (self.ring_start >= vram_len or self.ring_start % header_bytes != 0)
            return .invalid_start;

        // Capacity is in descriptors, not bytes.
        const available = (vram_len - self.ring_start) -| header_bytes;

        if (self.ring_size == 0 or self.ring_size > available / descriptor_bytes)
            return .invalid_size;

        return .ready;
    }
};

pub const ZGpu = struct {
    pci: *PciDeviceCore,
    bar0: Bar0,
    ring_head: u64 = 0,
    request_fb: FbIndex,
    display_fb: FbIndex,
    window: *sdl.SDL_Window,
    texture: *sdl.SDL_Texture,
    renderer: *sdl.SDL_Renderer,
    fb: []align(4096) u8,
    vram: []align(4096) u8,
    thread: std.Thread,
    stop: StopFlag,
    lock: std.Io.Mutex,
    alloc: std.mem.Allocator,

    const Self = @This();

    const Startup = struct {
        ready: std.Io.Event = .unset,
        result: anyerror!void = {},
    };

    pub fn new(bus: *PciBus, vm: *Vm, alloc: std.mem.Allocator, io: std.Io) !*Self {
        const self = try alloc.create(Self);
        errdefer alloc.destroy(self);

        self.pci = try PciDeviceCore.new_device(
            ZGPU_VENDOR_ID,
            ZGPU_DEVICE_ID,
            .Display,
            ZGPU_DEVICE_SUBCLASS,
            vm,
            bus,
            alloc,
        );
        errdefer self.pci.deinit(alloc);

        _ = try self.pci.allocate_bar(vm, @sizeOf(Bar0), .{ .Mmio = .{
            .context = self,
            .read_fn = read_bar0,
            .write_fn = write_bar0,
        } }, alloc);

        self.bar0 = .{
            .width = WIDTH,
            .heigth = HEIGTH,
            .stride = WIDTH * 4,
        };
        self.ring_head = 0;
        self.request_fb = .init(0);
        self.display_fb = .init(0);

        const one_fb = self.bar0.stride * self.bar0.heigth;
        const fb_size = try std.math.ceilPowerOfTwo(usize, one_fb * 2);

        self.fb = try mmap.mmap(
            null,
            fb_size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        errdefer mmap.munmap(self.fb);

        {
            self.vram = try mmap.mmap(
                null,
                VRAM_SIZE,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
            errdefer mmap.munmap(self.vram);

            _ = try self.pci.allocate_bar(vm, self.vram.len, .{ .Ram = self.vram }, alloc);
        }

        // This allocates BAR, so must be the last.
        try self.pci.init_msix(vm, 1, alloc);

        self.stop = .init(false);
        self.lock = .init;
        self.alloc = alloc;

        // NOTE: SDL allocates per-thread rendering context, so we have to initialize everything on
        // a thread that will draw.
        var startup: Startup = .{};
        self.thread = try std.Thread.spawn(.{}, Self.background, .{ self, io, &startup });

        errdefer self.thread.join();
        startup.ready.waitUncancelable(io);

        try startup.result;
        return self;
    }

    fn get_fb_sdl(self: *Self, io: std.Io) ![]u8 {
        const one_fb = self.bar0.stride * self.bar0.heigth;
        const request = self.request_fb.load(.acquire);

        if (request != self.display_fb.load(.monotonic)) {
            self.display_fb.store(request, .release);
            io.futexWake(u32, &self.display_fb.raw, 1);
            try self.pci.signal_vector(0, io);
        }

        return switch (request) {
            0 => self.fb[0..one_fb],
            1 => self.fb[one_fb .. one_fb * 2],
            else => @panic("Invalid fb"),
        };
    }

    fn get_fb_render(self: *Self, io: std.Io) ?[]u8 {
        const request = self.request_fb.load(.monotonic);

        while (true) {
            const display = self.display_fb.load(.acquire);

            if (display == DISPLAY_STOPPED)
                return null;

            if (display == request)
                break;

            io.futexWaitUncancelable(u32, &self.display_fb.raw, display);
        }

        const one_fb = self.bar0.stride * self.bar0.heigth;

        return switch (request ^ 1) {
            0 => self.fb[0..one_fb],
            1 => self.fb[one_fb .. one_fb * 2],
            else => @panic("Invalid fb"),
        };
    }

    fn init_sdl(self: *Self) !void {
        if (sdl.SDL_Init(sdl.SDL_INIT_VIDEO) != 0) {
            log.err("Failed to init SDL\n", .{});
            return error.SdlInit;
        }

        errdefer sdl.SDL_Quit();

        self.window = sdl.SDL_CreateWindow(
            "zgpu",
            sdl.SDL_WINDOWPOS_CENTERED,
            sdl.SDL_WINDOWPOS_CENTERED,
            WIDTH,
            HEIGTH,
            0,
        ) orelse return error.WindowCreation;

        errdefer sdl.SDL_DestroyWindow(self.window);

        self.renderer = sdl.SDL_CreateRenderer(
            self.window,
            -1,
            sdl.SDL_RENDERER_ACCELERATED,
        ) orelse return error.RenderCreation;

        errdefer sdl.SDL_DestroyRenderer(self.renderer);

        self.texture = sdl.SDL_CreateTexture(
            self.renderer,
            sdl.SDL_PIXELFORMAT_XRGB8888,
            sdl.SDL_TEXTUREACCESS_STREAMING,
            WIDTH,
            HEIGTH,
        ) orelse return error.TextureCreation;

        _ = sdl.SDL_SetRenderDrawColor(self.renderer, 255, 0, 0, 255);
        _ = sdl.SDL_RenderClear(self.renderer);
        sdl.SDL_RenderPresent(self.renderer);

        log.warn("gpu starts\n", .{});
    }

    fn background(self: *Self, io: std.Io, startup: *Startup) !void {
        self.init_sdl() catch |err| {
            startup.result = err;
            startup.ready.set(io);
            return;
        };

        defer sdl.SDL_Quit();
        defer sdl.SDL_DestroyWindow(self.window);
        defer sdl.SDL_DestroyRenderer(self.renderer);
        defer sdl.SDL_DestroyTexture(self.texture);
        defer {
            self.display_fb.store(DISPLAY_STOPPED, .release);
            io.futexWake(u32, &self.display_fb.raw, 1);
        }

        startup.ready.set(io);

        while (!self.stop.load(.monotonic)) {
            var event: sdl.SDL_Event = undefined;

            while (sdl.SDL_PollEvent(&event) != 0) {}

            const fb = try self.get_fb_sdl(io);
            _ = sdl.SDL_UpdateTexture(self.texture, null, fb.ptr, WIDTH * 4);
            _ = sdl.SDL_RenderClear(self.renderer);
            _ = sdl.SDL_RenderCopy(self.renderer, self.texture, null, null);
            sdl.SDL_RenderPresent(self.renderer);

            try io.sleep(.fromMilliseconds(1000 / FREQUENCY), .awake);
        }
    }

    fn read_bar0(s: *anyopaque, offset: usize, data: []u8, io: std.Io) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(s));

        if (offset >= @sizeOf(Bar0))
            return @memset(data, 0);

        const can_read = @min(@sizeOf(Bar0) - offset, data.len);

        {
            try self.lock.lock(io);
            defer self.lock.unlock(io);

            var bar0 = self.bar0;
            @memcpy(data[0..can_read], std.mem.asBytes(&bar0)[offset .. offset + can_read]);
        }

        if (can_read != data.len)
            @memset(data[can_read..], 0);
    }

    fn set_queue_enable(self: *Self, enable: u32) void {
        switch (enable) {
            0 => {
                self.bar0.queue_enable = 0;
                self.bar0.status = .disabled;
                self.bar0.ring_tail = 0;
                self.ring_head = 0;
            },
            1 => {
                if (self.bar0.status != .disabled)
                    return;

                self.bar0.status = self.bar0.enable(self.vram.len);
                self.bar0.queue_enable = @intFromBool(self.bar0.status == .ready);
            },
            else => {},
        }
    }

    fn execute(self: *Self, upto: u64, io: std.Io) void {
        const queue: []volatile Descriptor = @ptrCast(
            @alignCast(@volatileCast(self.vram[self.bar0.ring_start + 64 ..])),
        );

        while (self.ring_head != upto) {
            const desc = queue[self.ring_head % self.bar0.ring_size];

            if (desc.start + desc.size > self.vram.len) {
                @panic("guest is fucked");
            }

            const cmds = commads.parse(self.vram[desc.start .. desc.start + desc.size], self.alloc) catch {
                @panic("guest is fucked");
            };
            defer self.alloc.free(cmds);

            const fb = self.get_fb_render(io) orelse return;
            const present = renderer.execute(.{
                .pixels = @ptrCast(@alignCast(fb)),
                .width = self.bar0.width,
                .heigth = self.bar0.heigth,
                .stride = self.bar0.stride / 4,
            }, cmds);

            if (present)
                self.request_fb.store(self.request_fb.load(.monotonic) ^ 1, .release);

            self.ring_head +%= 1;
        }
    }

    fn write_bar0(s: *anyopaque, offset: usize, data: []const u8, io: std.Io) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(s));

        try self.lock.lock(io);
        defer self.lock.unlock(io);

        switch (offset) {
            @offsetOf(Bar0, "queue_enable") => {
                if (data.len != @sizeOf(u32))
                    return;

                self.set_queue_enable(std.mem.readInt(u32, data[0..4], .little));
            },
            @offsetOf(Bar0, "ring_start") => {
                if (data.len != @sizeOf(u64) or self.bar0.status != .disabled)
                    return;

                self.bar0.ring_start = std.mem.readInt(u64, data[0..8], .little);
            },
            @offsetOf(Bar0, "ring_size") => {
                if (data.len != @sizeOf(u64) or self.bar0.status != .disabled)
                    return;

                self.bar0.ring_size = std.mem.readInt(u64, data[0..8], .little);
            },
            @offsetOf(Bar0, "ring_tail") => {
                if (data.len != @sizeOf(u64) or self.bar0.status != .ready)
                    return;

                const tail = std.mem.readInt(u64, data[0..8], .little);
                const used = self.bar0.ring_tail -% self.ring_head;

                if (tail -% self.bar0.ring_tail > self.bar0.ring_size - used) {
                    self.bar0.status = .invalid_tail;
                    try self.pci.signal_vector(0, io);
                    return;
                }

                self.bar0.ring_tail = tail;
                self.execute(tail, io);
            },
            else => {},
        }
    }

    pub fn pci_core(self: *Self) *PciDeviceCore {
        return self.pci;
    }

    pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
        self.stop.store(true, .monotonic);
        self.thread.join();

        self.pci.deinit(alloc);

        mmap.munmap(self.fb);
        alloc.destroy(self);
    }

    fn read_latency(_: *anyopaque, _: []const u8, _: std.Io) !LatencyStat.Latency {
        return error.UnsupportedLatency;
    }

    pub fn device(self: *Self) Device {
        return .{ .name = "zgpu", .context = self, .read_latency = Self.read_latency };
    }
};
