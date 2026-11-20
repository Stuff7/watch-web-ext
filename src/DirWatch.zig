const std = @import("std");
const linux = std.os.linux;
const log = std.log.scoped(.app);
const IN = linux.IN;
const inotify_add_watch = linux.inotify_add_watch;

const inotify_event = linux.inotify_event;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

const DirWatch = @This();

fd: linux.fd_t,
watch_map: std.array_hash_map.Auto(linux.fd_t, []const u8),
map_alloc: Allocator,
path_alloc: Allocator,

const event_size = @sizeOf(inotify_event) + Dir.max_name_bytes + 1;
const watch_flags = [_][]const u8{
    "CREATE",
    "MODIFY",
    "CLOSE_WRITE",
    "MOVED_FROM",
    "MOVED_TO",
    "MOVE_SELF",
    "DELETE",
    "DELETE_SELF",
};
const watch_mask = mask: {
    var mask: u32 = 0;
    for (watch_flags) |f| mask |= @field(IN, f);
    break :mask mask;
};
var event_buf: [1024 * event_size]u8 align(@alignOf(inotify_event)) = undefined;
var name_buf: [Dir.max_path_bytes]u8 = undefined;

pub const E = error{Errno};
pub const DirError = E || Dir.OpenError || Dir.Iterator.Error;

pub fn init(map_alloc: Allocator, path_alloc: Allocator, io: std.Io, path: [:0]const u8) DirError!DirWatch {
    var ret = DirWatch{
        .fd = @intCast(try errnoError(linux.inotify_init1(0), "inotify_init1")),
        .map_alloc = map_alloc,
        .path_alloc = path_alloc,
        .watch_map = .empty,
    };
    try ret.watchDirDeep(io, path);

    return ret;
}

pub fn deinit(self: *DirWatch) void {
    _ = errnoError(linux.close(self.fd), "inotify close") catch {};
    self.watch_map.deinit(self.map_alloc);
}

pub fn waitChange(self: *DirWatch) bool {
    const size = errnoError(linux.read(self.fd, &event_buf, event_buf.len), "inotify read") catch return false;
    var mask: u32 = 0;
    var move_state: union(enum) { none: void, cookie: u32, rename: [:0]const u8 } = .none;
    var i: usize = 0;
    var ev: *inotify_event = undefined;

    while (i < size) : (i += @sizeOf(inotify_event) + ev.len) {
        ev = @ptrCast(@alignCast(&event_buf[i]));
        mask |= ev.mask;

        if (ev.mask & IN.IGNORED != 0) {
            if (self.watch_map.fetchSwapRemove(ev.wd)) |entry| {
                log.info("Unwatch {} => {s}", .{ entry.key, entry.value });
            }
        }
        if (ev.mask & IN.MOVE_SELF != 0 and move_state == .rename and self.watch_map.contains(ev.wd)) {
            const r = self.watch_map.getOrPut(self.map_alloc, ev.wd) catch |e| oom(e);
            if (r.found_existing) {
                self.path_alloc.free(r.value_ptr.*);
            }
            r.value_ptr.* = move_state.rename;
            move_state = .none;
        }
        if (ev.len > 0 and ev.mask & IN.ISDIR != 0) {
            const name = ev.getName() orelse continue;
            const dir = self.watch_map.get(ev.wd) orelse continue;
            const path = std.fmt.bufPrintSentinel(&name_buf, "{f}", .{Dir.path.fmtJoin(&.{ dir, name })}, 0) catch continue;

            if (ev.mask & IN.MOVED_FROM != 0) {
                move_state = .{ .cookie = ev.cookie };
            }
            if (ev.mask & IN.MOVED_TO != 0 and move_state == .cookie and move_state.cookie == ev.cookie) {
                move_state = .{ .rename = self.path_alloc.dupeSentinel(u8, path, 0) catch |e| oom(e) };
            }
            if (ev.mask & IN.CREATE != 0) {
                self.watchDir(path) catch |e| {
                    log.err("Watch failed for '{s}': {}", .{ path, e });
                    continue;
                };
            }
        }
    }

    return mask & DirWatch.IN.MODIFY != 0;
}

fn watchDirDeep(self: *DirWatch, io: std.Io, path: [:0]const u8) DirError!void {
    try self.watchDir(path);
    const dir = try Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            const subdir = Dir.path.joinZ(self.path_alloc, &.{ path, entry.name }) catch |e| oom(e);
            try self.watchDirDeep(io, subdir);
        }
    }
}

fn watchDir(self: *DirWatch, path: [:0]const u8) E!void {
    const wd: linux.fd_t = @intCast(try errnoError(inotify_add_watch(self.fd, path.ptr, watch_mask), "inotify_add_watch"));
    self.watch_map.put(self.map_alloc, wd, path) catch |e| oom(e);
    log.info("Watch {} => {s}", .{ wd, path });
}

fn errnoError(rc: usize, err_label: []const u8) E!usize {
    const errno = linux.errno(rc);
    if (errno != .SUCCESS) {
        log.err("{s}: {s}", .{ err_label, @tagName(errno) });
        return error.Errno;
    }
    return rc;
}

fn oom(_: error{OutOfMemory}) noreturn {
    @panic("Out of memory");
}
