const std = @import("std");

const git = @import("git");
const ignore = git.ignore;

const FileWalker = @This();
const ignore_name = ".gitignore";
const max_ignore_bytes = 1024 * 1024;

const ActiveScope = struct {
    prefix: []const u8,
    rules: ignore.Scope,
    memory: std.heap.ArenaAllocator,
};

io: std.Io,
gpa: std.mem.Allocator,
dir: std.Io.Dir,
entries: std.Io.Dir.SelectiveWalker,
scopes: std.ArrayList(ActiveScope) = .empty,
repo_path: std.ArrayList(u8) = .empty,
target_prefix_len: usize = 0,

pub fn open(io: std.Io, gpa: std.mem.Allocator, target: []const u8) !FileWalker {
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, target, gpa);
    defer gpa.free(absolute);

    const dir = try std.Io.Dir.openDirAbsolute(io, absolute, .{ .iterate = true });
    const entries = dir.walkSelectively(gpa) catch |err| {
        dir.close(io);
        return err;
    };
    var self: FileWalker = .{ .io = io, .gpa = gpa, .dir = dir, .entries = entries };
    errdefer self.deinit();

    try self.pushScope("", ignore.default_patterns);
    var search = std.heap.ArenaAllocator.init(gpa);
    defer search.deinit();
    const root = try git.findRoot(io, search.allocator(), absolute) orelse absolute;
    const prefix = std.mem.trimStart(u8, absolute[root.len..], "/");
    var parts = std.fs.path.componentIterator(prefix);
    while (parts.next()) |part| {
        const parent = std.fs.path.dirname(part.path) orelse "";
        const path = try std.fs.path.join(gpa, &.{ root, parent, ignore_name });
        defer gpa.free(path);
        try self.loadIgnore(.cwd(), path, parent);
    }
    try self.loadIgnore(dir, ignore_name, prefix);

    if (prefix.len > 0) {
        try self.repo_path.appendSlice(gpa, prefix);
        try self.repo_path.append(gpa, '/');
        self.target_prefix_len = self.repo_path.items.len;
    }
    return self;
}

pub fn deinit(self: *FileWalker) void {
    while (self.entries.stack.items.len > 0) self.entries.leave(self.io);
    self.entries.deinit();
    self.dir.close(self.io);

    for (self.scopes.items) |*scope| scope.memory.deinit();
    self.scopes.deinit(self.gpa);
    self.repo_path.deinit(self.gpa);
}

pub fn next(self: *FileWalker) !?std.Io.Dir.Walker.Entry {
    while (try self.entries.next(self.io)) |entry| {
        if (entry.kind != .file and entry.kind != .directory) continue;

        self.repo_path.shrinkRetainingCapacity(self.target_prefix_len);
        try self.repo_path.appendSlice(self.gpa, entry.path);
        const path = self.repo_path.items;
        if (self.isIgnored(path, entry.kind == .directory)) continue;
        if (entry.kind == .file) return entry;

        const ignore_path = try std.fs.path.join(self.gpa, &.{ entry.basename, ignore_name });
        defer self.gpa.free(ignore_path);
        try self.loadIgnore(entry.dir, ignore_path, path);
        try self.entries.enter(self.io, entry);
    }
    return null;
}

fn isIgnored(self: *FileWalker, path: []const u8, is_dir: bool) bool {
    while (self.scopes.getLastOrNull()) |scope| {
        if (std.mem.startsWith(u8, path, scope.prefix)) break;
        var expired = self.scopes.pop().?;
        expired.memory.deinit();
    }

    var scopes = std.mem.reverseIterator(self.scopes.items);
    while (scopes.next()) |scope| {
        if (scope.rules.match(path[scope.prefix.len..], is_dir)) |verdict| return verdict == .ignored;
    }
    return false;
}

fn loadIgnore(self: *FileWalker, dir: std.Io.Dir, path: []const u8, base: []const u8) !void {
    const file = dir.openFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop => return,
        else => return err,
    };
    defer file.close(self.io);

    var reader = file.reader(self.io, &.{});
    const bytes = reader.interface.allocRemaining(self.gpa, .limited(max_ignore_bytes)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => return err,
    };
    defer self.gpa.free(bytes);

    try self.pushScope(base, bytes);
}

fn pushScope(self: *FileWalker, base: []const u8, bytes: []const u8) !void {
    var memory = std.heap.ArenaAllocator.init(self.gpa);
    errdefer memory.deinit();
    const arena = memory.allocator();
    const rules = try ignore.Scope.parse(arena, "", bytes);
    const prefix = if (base.len == 0) "" else try std.mem.concat(arena, u8, &.{ base, "/" });

    try self.scopes.append(self.gpa, .{ .prefix = prefix, .rules = rules, .memory = memory });
}
