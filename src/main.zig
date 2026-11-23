const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const log = std.log.scoped(.app);

const DirWatch = @import("DirWatch.zig");
const Browser = @import("Browser.zig");

var paths_buf: [std.Io.Dir.max_path_bytes * 4096]u8 = undefined;
var path_fba = std.heap.FixedBufferAllocator.init(&paths_buf);
const path_alloc = path_fba.allocator();

var stdout: *std.Io.Writer = undefined;

pub fn main(init: std.process.Init) !void {
    var stdout_buf: [512]u8 = undefined;
    var stdoutf = std.Io.File.stdout().writer(init.io, &stdout_buf);
    stdout = &stdoutf.interface;

    const cargs = init.minimal.args.toSlice(init.arena.allocator()) catch |e| {
        log.err("Failed to parse command arguments: {}", .{e});
        return;
    };
    const args = Args.init(cargs) catch return Args.writeUsage(cargs[0]);

    var browser = try init.gpa.create(Browser);
    try browser.initConnect(init.io, args.profile);
    defer browser.deinit();

    const addon = try browser.installAddon(init.arena.allocator(), args.ext);
    std.log.debug("Addon '{s}' actor '{s}'", .{ addon.id, addon.actor });

    var dir_watch = DirWatch.init(init.gpa, path_alloc, init.io, args.watch) catch |e| {
        log.err("Failed to initialize dir watch: {}", .{e});
        return;
    };
    defer dir_watch.deinit();

    log.info(ansi("\nWatching directory: ", "1") ++ ansi("{s}", "93"), .{args.watch});
    log.info(ansi("Extension: ", "1") ++ ansi("{s}", "93"), .{args.ext});
    log.info(ansi("Ctrl-C", "1;93") ++ " to exit\n", .{});

    while (true) {
        if (dir_watch.waitChange()) {
            try browser.reloadAddon(addon);
        }
    }
}

pub const Args = struct {
    watch: [:0]const u8,
    profile: [:0]const u8,
    ext: [:0]const u8,

    const field_names = @typeInfo(Args).@"struct".field_names;
    pub const E = error{ MissingArgValue, MissingArg };

    pub fn init(args: []const [:0]const u8) E!Args {
        var ret: Args = .{ .watch = "", .ext = "", .profile = "" };
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            inline for (field_names) |name| {
                if (@field(ret, name).len != 0) comptime continue;
                if (std.mem.eql(u8, arg, "-" ++ name[0..1]) or std.mem.eql(u8, arg, "--" ++ name)) {
                    i += 1;
                    if (i >= args.len) {
                        log.err("Missing value for '{s}'", .{name});
                        return error.MissingArgValue;
                    }
                    @field(ret, name) = args[i];
                    break;
                }
            }
        }

        inline for (field_names) |name| {
            if (@field(ret, name).len == 0) {
                log.err("Missing arg --{s}", .{name});
                return error.MissingArg;
            }
        }

        return ret;
    }

    pub fn writeUsage(bin_name: []const u8) void {
        const options = Args{
            .watch = "Directory to watch",
            .ext = "Path to extension file",
            .profile = "Path to firefox profile",
        };
        log.info(ansi("Usage:", "1"), .{});
        log.info("  {s} [options]", .{bin_name});
        log.info(ansi("Required options:", "1"), .{});
        inline for (field_names) |name| {
            log.info("  -{u}, --{s}\n    {s}", .{ name[0], name, @field(options, name) });
        }
    }
};

pub fn ansi(comptime txt: []const u8, comptime styles: []const u8) []const u8 {
    return "\x1b[" ++ styles ++ "m" ++ txt ++ "\x1b[0m";
}

pub fn logFn(comptime lvl: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    if (scope != .app) return std.log.defaultLog(lvl, scope, fmt, args);

    const text = comptime switch (lvl) {
        .err => ansi(fmt, "1;38;5;210"),
        .warn => ansi(fmt, "1;38;5;220"),
        .info => fmt,
        .debug => ansi(fmt, "38;5;244"),
    } ++ "\n";

    if (lvl == .info) {
        stdout.print(text, args) catch {};
        stdout.flush() catch {};
    } else {
        std.debug.print(text, args);
    }
}

pub const std_options: std.Options = .{
    .log_level = if (builtin.mode == .debug) .debug else .info,
    .log_scope_levels = &.{.{ .level = if (builtin.mode == .debug) .debug else .info, .scope = .app }},
    .logFn = logFn,
};
