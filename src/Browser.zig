const std = @import("std");
const net = std.Io.net;
const fmt = std.fmt;
const json = std.json;
const log = std.log.scoped(.app);

const Io = std.Io;

const Browser = @This();

io: Io,
process: std.process.Child,
stream: net.Stream,
reader_buf: [reader_buf_size]u8 = undefined,
writer_buf: [writer_buf_size]u8 = undefined,
scratch_buf: [reader_buf_size]u8 = undefined,
scratch_fba: std.heap.FixedBufferAllocator,

const port = 6000;
const reader_buf_size = 1024 * 512;
const writer_buf_size = 1024 * 4;

const InitError = error{
    MissingGreeting,
    BadGreeting,
} || std.process.SpawnError || net.Ip4Address.ParseError || net.Ip6Address.ParseError || net.IpAddress.ConnectError;

pub fn initConnect(self: *Browser, io: Io, profile_path: []const u8) InitError!void {
    self.* = .{
        .io = io,
        .process = try std.process.spawn(io, .{
            .argv = &.{ "firefox", "-start-debugger-server", fmt.comptimePrint("{}", .{port}), "-profile", profile_path },
        }),
        .stream = stream: {
            const client = try net.IpAddress.parse("127.0.0.1", port);
            while (true) {
                const stream = client.connect(io, .{ .mode = .stream }) catch |e| {
                    log.info("[{}] Waiting for Firefox server to start...", .{e});
                    try io.sleep(.fromSeconds(1), .real);
                    continue;
                };
                break :stream stream;
            }
        },
        .scratch_fba = .init(&self.scratch_buf),
    };

    self.scratch_fba.reset();
    const greeting = self.read() catch return error.MissingGreeting;
    if (!greeting.contains("testConnectionPrefix")) return error.BadGreeting;
}

pub fn deinit(self: *Browser) void {
    self.stream.close(self.io);
    self.process.kill(self.io);
}

pub const Addon = struct {
    actor: []const u8,
    id: []const u8,
};

pub fn reloadAddon(self: *Browser, addon: Addon) void {
    self.scratch_fba.reset();
    self.sendMessage(.{ .to = addon.actor, .type = "reload" });
    while (self.readTimeout() != null) {}
}

pub const InstallAddonError = error{
    GetRootFailed,
    BadExtensionPath,
    InstallTemporaryAddonFailed,
    ListAddonsFailed,
    InvalidListAddonsJson,
    AddonActorNotFound,
};

pub fn installAddon(self: *Browser, gpa: std.mem.Allocator, path: []const u8) (InstallAddonError || std.Io.Dir.RealPathFileAllocError)!Addon {
    self.scratch_fba.reset();
    const scratch = self.scratch_fba.allocator();
    self.sendMessage(.{ .to = "root", .type = "getRoot" });
    self.sendMessage(.{
        .to = (self.readField("addonsActor") orelse return error.GetRootFailed).string,
        .type = "installTemporaryAddon",
        .addonPath = try std.Io.Dir.cwd().realPathFileAlloc(self.io, path, scratch),
    });
    const addon_id = (self.readField("addon.id") orelse return error.InstallTemporaryAddonFailed).string;

    self.sendMessage(.{ .to = "root", .type = "listAddons" });
    const addons = json.parseFromValue(
        []const Addon,
        scratch,
        self.readField("addons") orelse return error.ListAddonsFailed,
        .{ .ignore_unknown_fields = true },
    ) catch return error.InvalidListAddonsJson;

    const ext_actor = ext_actor: for (addons.value) |addon| {
        if (std.mem.eql(u8, addon.id, addon_id)) {
            break :ext_actor addon.actor;
        }
    } else return error.AddonActorNotFound;

    return .{
        .actor = gpa.dupe(u8, ext_actor) catch |e| oom(e),
        .id = gpa.dupe(u8, addon_id) catch |e| oom(e),
    };
}

fn sendMessage(self: *Browser, data: anytype) void {
    var writer = self.stream.writer(self.io, &self.writer_buf);
    var buf: [writer_buf_size]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    json.Stringify.value(data, .{}, &w) catch |e| writeFailed(e);

    const msg = w.buffered();
    writer.interface.print("{}:{s}", .{ msg.len, msg }) catch |e| writeFailed(e);
    writer.interface.flush() catch |e| writeFailed(e);
    log.debug(
        \\--- Send {} bytes ---
        \\{s}
        \\---------------------
    , .{ msg.len, msg });
}

fn readField(self: *Browser, comptime key: []const u8) ?json.Value {
    const keys = comptime keys: {
        var keys: [std.mem.countScalar(u8, key, '.') + 1][]const u8 = undefined;
        var i = 0;
        var it = std.mem.splitScalar(u8, key, '.');
        while (it.next()) |k| : (i += 1) {
            keys[i] = k;
        }
        break :keys keys;
    };

    while (true) {
        const r = self.readTimeout() orelse return null;
        var v = r.get(keys[0]) orelse continue;
        inline for (keys[1..]) |k| {
            v = v.object.get(k) orelse comptime continue;
        }
        return v;
    }
    return null;
}

fn readTimeout(self: *Browser) ?json.ObjectMap {
    const ReadResult = union(enum) { data: ReadError!json.ObjectMap, timeout: void };
    var slots: [2]ReadResult = undefined;
    var select: Io.Select(ReadResult) = .init(self.io, &slots);
    defer select.cancelDiscard();

    select.concurrent(.data, read, .{self}) catch unreachable;
    select.concurrent(.timeout, timeoutTask, .{ self.io, Io.Duration.fromSeconds(1) }) catch unreachable;

    return switch (select.await() catch .timeout) {
        .timeout => null,
        .data => |data| data catch |e| {
            log.err("Invalid read: {}", .{e});
            return null;
        },
    };
}

pub const ReadError = error{
    MissingColon,
    InvalidLength,
    PayloadTooLong,
} || json.ParseFromValueError || json.Scanner.NextError || json.Scanner.PeekError || json.Scanner.AllocError;

fn read(self: *Browser) ReadError!json.ObjectMap {
    var reader = self.stream.reader(self.io, &self.reader_buf);
    const byte_len = fmt.parseInt(
        u32,
        (reader.interface.takeDelimiter(':') catch null) orelse return error.MissingColon,
        10,
    ) catch return error.InvalidLength;
    const payload = reader.interface.take(byte_len) catch return error.PayloadTooLong;
    log.debug(
        \\--- Recv {} bytes ---
        \\{s}
        \\---------------------
    , .{ byte_len, payload });
    const v = try json.parseFromSlice(json.Value, self.scratch_fba.allocator(), payload, .{});
    return v.value.object;
}

fn timeoutTask(io: Io, duration: Io.Duration) void {
    io.sleep(duration, .awake) catch {};
}

fn writeFailed(_: error{WriteFailed}) noreturn {
    @panic("Browser stream write buffer is too small");
}

fn oom(_: error{OutOfMemory}) noreturn {
    @panic("Out of memory");
}
