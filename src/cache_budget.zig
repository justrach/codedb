//! Best-effort disk budget for rebuildable central indexes. Never follow a
//! project.txt path: all operations stay relative to opened cache directories.
const std = @import("std");
const builtin = @import("builtin");
const cio = @import("cio.zig");
const project_file = @import("project_file.zig");
const root_policy = @import("root_policy.zig");
const Io = std.Io;
const artifacts = [_][]const u8{ "codedb.snapshot", "word.index", "trigram.postings", "trigram.lookup", "pair_freq.bin" };

fn projectsDir(io: Io, iterate: bool) !Io.Dir {
    const home = cio.homeDir() orelse return error.NoHome;
    if (!std.fs.path.isAbsolute(home)) return error.NoHome;
    const base = try Io.Dir.cwd().openDir(io, home, .{});
    defer base.close(io);
    const data = try base.openDir(io, ".codedb", .{ .follow_symlinks = false });
    defer data.close(io);
    return data.openDir(io, "projects", .{ .iterate = iterate, .follow_symlinks = false });
}

fn regular(io: Io, dir: Io.Dir, name: []const u8) ?Io.File.Stat {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
    return if (stat.kind == .file and stat.nlink == 1) stat else null;
}

// The lease inode is never replaced or removed, unlike project.txt and the
// indexes. A newly starting reader waits only for an in-progress eviction;
// cleanup itself never waits for readers or another cleanup pass.
fn acquire(io: Io, dir: Io.Dir, name: []const u8, mode: Io.File.Lock) !Io.File {
    var file = dir.openFile(io, name, .{ .mode = .read_write, .follow_symlinks = false, .resolve_beneath = true }) catch |err| switch (err) {
        error.FileNotFound => dir.createFile(io, name, .{
            .exclusive = true,
            .read = true,
            .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
            .resolve_beneath = true,
        }) catch |e| switch (e) {
            error.PathAlreadyExists => try dir.openFile(io, name, .{ .mode = .read_write, .follow_symlinks = false, .resolve_beneath = true }),
            else => return e,
        },
        else => return err,
    };
    errdefer file.close(io);
    project_file.prepareNoFollowFile(&file);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1) return error.InvalidLock;
    if (mode == .shared) {
        try file.lock(io, mode);
    } else if (!try file.tryLock(io, mode)) return error.Busy;
    return file;
}

fn cacheName(hash: u64, buf: *[16]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{x}", .{hash}) catch unreachable;
}

pub fn pin(io: Io, root: []const u8) ?Io.File {
    if (builtin.is_test) return null;
    const projects = projectsDir(io, false) catch return null;
    defer projects.close(io);
    var buf: [16]u8 = undefined;
    const dir = projects.openDir(io, cacheName(std.hash.Wyhash.hash(0, root), &buf), .{ .follow_symlinks = false }) catch return null;
    defer dir.close(io);
    return acquire(io, dir, "cache.lock", .shared) catch null;
}

const Candidate = struct {
    hash: u64,
    bytes: u64 = 0,
    newest: i128 = std.math.minInt(i128),

    fn older(_: void, a: Candidate, b: Candidate) bool {
        return a.newest < b.newest;
    }
};

fn matches(io: Io, dir: Io.Dir, hash: u64) bool {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const st = regular(io, dir, "project.txt") orelse return false;
    if (st.size == 0 or st.size >= buf.len) return false;
    var file = dir.openFile(io, "project.txt", .{ .mode = .read_write, .follow_symlinks = false, .resolve_beneath = true }) catch return false;
    defer file.close(io);
    project_file.prepareNoFollowFile(&file);
    const opened = file.stat(io) catch return false;
    if (opened.kind != .file or opened.nlink != 1 or opened.inode != st.inode) return false;
    const n = file.readPositionalAll(io, &buf, 0) catch return false;
    const root = buf[0..n];
    return n == st.size and root_policy.isAbsoluteRootRequest(root) and
        std.mem.indexOfScalar(u8, root, 0) == null and std.hash.Wyhash.hash(0, root) == hash;
}

fn trim(io: Io, projects: Io.Dir, current: u64, limit: u64, alloc: std.mem.Allocator) !void {
    var candidates: std.ArrayList(Candidate) = .empty;
    defer candidates.deinit(alloc);
    var total: u64 = 0;
    var buf: [16]u8 = undefined;
    var iter = projects.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory or entry.name.len > buf.len) continue;
        const hash = std.fmt.parseInt(u64, entry.name, 16) catch continue;
        if (!std.mem.eql(u8, entry.name, cacheName(hash, &buf))) continue;
        const dir = projects.openDir(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        if (regular(io, dir, "project.txt") == null) continue;
        var item: Candidate = .{ .hash = hash };
        for (artifacts) |name| {
            const st = regular(io, dir, name) orelse continue;
            item.bytes +|= st.size;
            item.newest = @max(item.newest, st.mtime.nanoseconds);
        }
        if (item.bytes == 0) continue;
        total +|= item.bytes;
        try candidates.append(alloc, item);
    }
    // Under budget, no file contents (even project paths) need to be read.
    if (total <= limit) return;
    for (candidates.items) |*item| {
        const dir = try projects.openDir(io, cacheName(item.hash, &buf), .{ .follow_symlinks = false });
        defer dir.close(io);
        if (!matches(io, dir, item.hash)) {
            total -|= item.bytes;
            item.bytes = 0;
        }
    }
    std.mem.sort(Candidate, candidates.items, {}, Candidate.older);
    for (candidates.items) |item| {
        if (total <= limit) break;
        if (item.hash == current or item.bytes == 0) continue;
        const dir = projects.openDir(io, cacheName(item.hash, &buf), .{ .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        const lock = acquire(io, dir, "cache.lock", .exclusive) catch continue;
        defer lock.close(io);
        if (!matches(io, dir, item.hash)) continue;
        for (artifacts) |name| {
            const st = regular(io, dir, name) orelse continue;
            if (st.mtime.nanoseconds > item.newest) continue;
            dir.deleteFile(io, name) catch continue;
            total -|= st.size;
        }
    }
}

/// Check after cache builds, never on normal cache hits or live file reads.
pub fn enforce(io: Io, current: u64, alloc: std.mem.Allocator) void {
    if (builtin.is_test) return; // Unit tests must never evict real caches.
    const mb = std.fmt.parseInt(u64, cio.posixGetenv("CODEDB_CACHE_MAX_MB") orelse "2048", 10) catch return;
    if (mb == 0) return;
    const projects = projectsDir(io, true) catch return;
    defer projects.close(io);
    const sweep = acquire(io, projects, "trim.lock", .exclusive) catch return;
    defer sweep.close(io);
    trim(io, projects, current, mb *| (1024 * 1024), alloc) catch return;
}

test "budget evicts only inactive verified indexes and preserves other files" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dirs: [4]Io.Dir = undefined;
    var opened: usize = 0;
    defer for (dirs[0..opened]) |dir| dir.close(io);
    const prefix = if (builtin.os.tag == .windows) "C:/" else "/";
    const roots = [_][]const u8{ prefix ++ "old", prefix ++ "active", prefix ++ "invalid", prefix ++ "current" };
    for (roots, &dirs, 0..) |root, *dir, i| {
        var buf: [16]u8 = undefined;
        const name = cacheName(std.hash.Wyhash.hash(0, root), &buf);
        try tmp.dir.createDir(io, name, .default_dir);
        dir.* = try tmp.dir.openDir(io, name, .{});
        opened += 1;
        try dir.writeFile(io, .{ .sub_path = "project.txt", .data = if (i == 2) "/mismatch" else root });
        for (artifacts) |file| try dir.writeFile(io, .{ .sub_path = file, .data = "data" });
    }
    try dirs[0].writeFile(io, .{ .sub_path = "vectors.hmls", .data = "paid" });
    try dirs[0].writeFile(io, .{ .sub_path = "queries.log", .data = "history" });
    const active = try acquire(io, dirs[1], "cache.lock", .shared);
    defer active.close(io);
    const current = std.hash.Wyhash.hash(0, roots[3]);
    try trim(io, tmp.dir, current, 1, t.allocator);
    for (artifacts) |file| {
        try t.expectError(error.FileNotFound, dirs[0].statFile(io, file, .{}));
        for (dirs[1..]) |dir| try t.expect(regular(io, dir, file) != null);
    }
    for ([_][]const u8{ "project.txt", "vectors.hmls", "queries.log" }) |file| try t.expect(regular(io, dirs[0], file) != null);
}
