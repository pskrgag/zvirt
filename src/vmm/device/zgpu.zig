//! ZGPU
const sdl = @import("sdl");
const std = @import("std");
const PciDeviceCore = @import("pci/root.zig").PciDeviceCore;
const PciBus = @import("pci/root.zig").PciBus;
const Device = @import("root.zig").Device;
const LatencyStat = @import("../stat/root.zig").LatencyStat;
const Vm = @import("../root.zig").Vm;
const log = std.log.scoped(.gpu);
const mmap = @import("test_utils").mmap;

const StopFlag = std.atomic.Value(bool);

// In hertz
const FREQUENCY = 60;

const ZGPU_VENDOR_ID = 0xCAFE;
const ZGPU_DEVICE_ID = 0xCAFE;
const ZGPU_DEVICE_SUBCLASS = 0x80;

const HEIGTH = 720;
const WIDTH = 1280;

const Bar0 = packed struct {
    version: u32 = 1,
    width: u32,
    heigth: u32,
    stride: u32,
    fb_size: u32,
};

pub const ZGpu = struct {
    pci: *PciDeviceCore,
    bar0: Bar0,
    window: *sdl.SDL_Window,
    texture: *sdl.SDL_Texture,
    renderer: *sdl.SDL_Renderer,
    fb: []align(4096) u8,
    thread: std.Thread,
    stop: StopFlag,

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
            .fb_size = WIDTH * HEIGTH * 4,
        };

        self.fb = try mmap.mmap(
            null,
            try std.math.ceilPowerOfTwo(usize, self.bar0.fb_size),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        errdefer mmap.munmap(self.fb);

        _ = try self.pci.allocate_bar(vm, self.bar0.fb_size, .{ .Ram = self.fb }, alloc);

        self.stop = .init(false);

        // NOTE: SDL allocates per-thread rendering context, so we have to initialize everything on
        // a thread that will draw.
        var startup: Startup = .{};
        self.thread = try std.Thread.spawn(.{}, Self.background, .{ self, io, &startup });

        errdefer self.thread.join();
        startup.ready.waitUncancelable(io);

        try startup.result;
        return self;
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

        startup.ready.set(io);

        while (!self.stop.load(.monotonic)) {
            var event: sdl.SDL_Event = undefined;
            while (sdl.SDL_PollEvent(&event) != 0) {}

            _ = sdl.SDL_UpdateTexture(self.texture, null, self.fb.ptr, WIDTH * 4);
            _ = sdl.SDL_RenderClear(self.renderer);
            _ = sdl.SDL_RenderCopy(self.renderer, self.texture, null, null);
            sdl.SDL_RenderPresent(self.renderer);

            try io.sleep(.fromMilliseconds(1000 / FREQUENCY), .awake);
        }
    }

    fn read_bar0(s: *anyopaque, offset: usize, data: []u8, _: std.Io) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(s));
        const can_read = @min(@sizeOf(Bar0) -| offset, data.len);

        @memcpy(data[0..can_read], std.mem.asBytes(&self.bar0)[offset .. offset + can_read]);

        if (can_read != data.len)
            @memset(data[can_read..], 0);
    }

    fn write_bar0(_: *anyopaque, _: usize, _: []const u8, _: std.Io) anyerror!void {
        // Bar0 is readonly
    }

    pub fn pci_core(self: *Self) *PciDeviceCore {
        return self.pci;
    }

    pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
        self.stop.store(true, .monotonic);
        self.thread.join();

        self.pci.deinit(alloc);

        // Will be handled by guest memory
        // mmap.munmap(self.fb);
        alloc.destroy(self);
    }

    fn read_latency(_: *anyopaque, _: []const u8, _: std.Io) !LatencyStat.Latency {
        return error.UnsupportedLatency;
    }

    pub fn device(self: *Self) Device {
        return .{ .name = "zgpu", .context = self, .read_latency = Self.read_latency };
    }
};
