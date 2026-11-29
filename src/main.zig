const std = @import("std");
const builtin = @import("builtin");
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
    if (args.help) Args.writeUsage(cargs[0]);

    var browser = try init.gpa.create(Browser);
    try browser.initConnect(init.io, args.profile);
    defer browser.deinit();

    var addon_buf: [std.Io.Dir.max_path_bytes * 2]u8 = undefined;
    var addon_fba = std.heap.FixedBufferAllocator.init(&addon_buf);
    var addon = installAddon(addon_fba.allocator(), browser, args.ext);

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
            if (args.cmd) |cmd| {
                var argc: usize = 0;
                var argv: [4096][]const u8 = undefined;
                var split = std.mem.splitScalar(u8, cmd, ' ');
                while (split.next()) |a| : (argc += 1) {
                    argv[argc] = a;
                }
                var cmd_proc = try std.process.spawn(init.io, .{ .argv = argv[0..argc], .stderr = .pipe });
                var cmd_stderr: [1024]u8 = undefined;
                var r = cmd_proc.stderr.?.reader(init.io, &cmd_stderr);
                _ = try r.interface.streamRemaining(stdout);
                try stdout.flush();
                const has_error = switch (try cmd_proc.wait(init.io)) {
                    .exited => |code| code != 0,
                    else => true,
                };
                if (has_error) {
                    continue;
                }
            }

            if (addon == null) {
                addon_fba.reset();
                addon = installAddon(addon_fba.allocator(), browser, args.ext);
            }

            if (addon) |a| {
                browser.reloadAddon(a);
            }
        }
    }
}

fn installAddon(allocator: std.mem.Allocator, browser: *Browser, path: []const u8) ?Browser.Addon {
    if (browser.installAddon(allocator, path)) |a| {
        log.info("Addon '{s}' installed", .{a.id});
        return a;
    } else |e| {
        log.err("Could not install addon '{s}': {}", .{ path, e });
        return null;
    }
}

pub const Args = struct {
    watch: [:0]const u8,
    profile: [:0]const u8,
    ext: [:0]const u8,
    cmd: ?[:0]const u8 = null,
    help: bool = false,

    const fields = ret: {
        const type_info = @typeInfo(Args).@"struct";
        var field_infos: [type_info.field_names.len]struct {
            name: []const u8,
            required: bool,
            positional: bool,
            description: []const u8,
        } = undefined;

        for (type_info.field_names, type_info.field_attrs, &field_infos) |name, attr, *field| {
            const Field = @FieldType(Args, name);
            const field_type_info = @typeInfo(Field);
            const T = switch (field_type_info) {
                .array => |info| info.child,
                .vector => |info| info.child,
                .pointer => |info| info.child,
                .optional => |info| info.child,
                else => Field,
            };

            field.* = .{
                .name = name,
                .required = field_type_info != .optional and attr.default_value_ptr == null,
                .positional = T != bool,
                .description = switch (std.meta.stringToEnum(std.meta.FieldEnum(Args), name).?) {
                    .watch => "directory to watch",
                    .ext => "path to extension file",
                    .profile => "path to firefox profile",
                    .cmd => "command to run on file changes",
                    .help => "display this help and exit",
                },
            };
        }
        break :ret field_infos;
    };

    pub const E = error{ MissingArgValue, MissingArg };

    pub fn init(args: []const [:0]const u8) E!Args {
        var ret: Args = .{ .watch = "", .ext = "", .profile = "" };
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            inline for (fields) |f| {
                if (std.mem.eql(u8, arg, "-" ++ f.name[0..1]) or std.mem.eql(u8, arg, "--" ++ f.name)) {
                    if (f.positional) {
                        i += 1;
                        if (i >= args.len) {
                            log.err("Missing value for '{s}'", .{f.name});
                            return error.MissingArgValue;
                        }
                        @field(ret, f.name) = args[i];
                    } else {
                        @field(ret, f.name) = true;
                    }
                    break;
                }
            }
        }

        inline for (fields) |f| {
            if (f.required and @field(ret, f.name).len == 0) {
                log.err("Missing arg --{s}", .{f.name});
                return error.MissingArg;
            }
        }

        return ret;
    }

    pub fn writeUsage(bin_name: []const u8) void {
        log.info(ansi("Usage:", "1"), .{});
        log.info("  {s} [options]", .{bin_name});
        log.info(ansi("Required:", "1"), .{});
        inline for (fields) |f| {
            if (f.required) {
                log.info("  -{u}, --{s}\n    {s}", .{ f.name[0], f.name, f.description });
            }
        }
        log.info(ansi("Optional:", "1"), .{});
        inline for (fields) |f| {
            if (!f.required) {
                log.info("  -{u}, --{s}\n    {s}", .{ f.name[0], f.name, f.description });
            }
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
