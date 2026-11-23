const std = @import("std");
const net = std.Io.net;
const fmt = std.fmt;
const json = std.json;

const Io = std.Io;

const Browser = @This();

io: Io,
process: std.process.Child,
stream: net.Stream,
reader_buf: [1024 * 512]u8 = undefined,
writer_buf: [1024 * 512]u8 = undefined,

const InitError = std.process.SpawnError || net.Ip4Address.ParseError || net.Ip6Address.ParseError || net.IpAddress.ConnectError;

pub fn initConnect(self: *Browser, io: Io, profile_path: []const u8) InitError!void {
    const port = 6000;
    self.* = .{
        .io = io,
        .process = try std.process.spawn(io, .{
            .argv = &.{ "firefox", "-start-debugger-server", fmt.comptimePrint("{}", .{port}), "-profile", profile_path },
        }),
        .stream = stream: {
            const client = try net.IpAddress.parse("127.0.0.1", port);
            while (true) {
                const stream = client.connect(io, .{ .mode = .stream }) catch |e| {
                    std.log.info("[{}] Waiting for Firefox server to start...", .{e});
                    try io.sleep(.fromSeconds(1), .real);
                    continue;
                };
                break :stream stream;
            }
        },
    };
}

pub fn deinit(self: *Browser) void {
    self.stream.close(self.io);
    self.process.kill(self.io);
}

var scratch_buf: [1024 * 512]u8 = undefined;
var scratch_fba = std.heap.FixedBufferAllocator.init(&scratch_buf);
const scratch = scratch_fba.allocator();

const Addon = struct {
    actor: []const u8,
    id: []const u8,
};

pub fn reloadAddon(self: *Browser, addon: Addon) !void {
    try self.sendMessage(.{ .to = addon.actor, .type = "reload" });
    while (true) {
        _ = self.readTimeout() catch |e| if (e == error.Timeout) break else return e;
    }
}

pub fn installAddon(self: *Browser, gpa: std.mem.Allocator, path: []const u8) !Addon {
    scratch_fba.reset();
    const greeting = try self.read();
    if (!greeting.contains("testConnectionPrefix")) return error.ExpectedGreeting;

    try self.sendMessage(.{ .to = "root", .type = "getRoot" });
    try self.sendMessage(.{
        .to = (self.readField("addonsActor") orelse return error.GetRootFailed).string,
        .type = "installTemporaryAddon",
        .addonPath = path,
    });
    const addon_id = (self.readField("addon.id") orelse return error.InstallTemporaryAddonFailed).string;

    try self.sendMessage(.{ .to = "root", .type = "listAddons" });
    const addons = try json.parseFromValue(
        []const Addon,
        scratch,
        self.readField("addons") orelse return error.ListAddonsFailed,
        .{ .ignore_unknown_fields = true },
    );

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

fn sendMessage(self: *Browser, data: anytype) !void {
    var writer = self.stream.writer(self.io, &self.writer_buf);
    var buf: [1024 * 10]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try json.Stringify.value(data, .{}, &w);

    const msg = w.buffered();
    try writer.interface.print("{}:{s}", .{ msg.len, msg });
    try writer.interface.flush();
    std.log.debug(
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
        const r = self.readTimeout() catch return null;
        var v = r.get(keys[0]) orelse continue;
        inline for (keys[1..]) |k| {
            v = v.object.get(k) orelse comptime continue;
        }
        return v;
    }
    return null;
}

fn readTimeout(self: *Browser) (ReadError || error{Timeout})!json.ObjectMap {
    const Outcome = union(enum) { read: ReadError!json.ObjectMap, timeout: void };

    var slots: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(self.io, &slots);
    defer select.cancelDiscard();

    try select.concurrent(.read, read, .{self});
    try select.concurrent(.timeout, timeoutTask, .{ self.io, Io.Duration.fromSeconds(1) });

    switch (try select.await()) {
        .read => |r| return r,
        .timeout => return error.Timeout,
    }
}

const ReadError = error{
    Canceled,
    ConcurrencyUnavailable,
    MalformedMessage,
    ReadFailed,
    StreamTooLong,
    EndOfStream,
} || fmt.ParseIntError || json.ParseFromValueError || json.Scanner.NextError || json.Scanner.PeekError || json.Scanner.AllocError;

fn read(self: *Browser) ReadError!json.ObjectMap {
    var reader = self.stream.reader(self.io, &self.reader_buf);
    const byte_len = try fmt.parseInt(u32, try reader.interface.takeDelimiter(':') orelse return error.MalformedMessage, 10);
    const payload = try reader.interface.take(byte_len);
    std.log.debug(
        \\--- Recv {} bytes ---
        \\{s}
        \\---------------------
    , .{ byte_len, payload });
    const v = try json.parseFromSlice(json.Value, scratch, payload, .{});
    return v.value.object;
}

fn timeoutTask(io: Io, duration: Io.Duration) void {
    io.sleep(duration, .awake) catch {};
}

fn oom(_: error{OutOfMemory}) noreturn {
    @panic("Out of memory");
}
