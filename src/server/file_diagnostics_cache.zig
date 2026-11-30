const std = @import("std");

const diagnostic = @import("engine").diagnostic;
const language = @import("engine").language;
const node_pool = @import("shared").node_pool;

pub const default_capacity: usize = 2048;

const Entry = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    language: language.Name,
    content_hash: [32]u8,
    generation: u64,
    diagnostics: []const diagnostic.Diagnostic,
    previous: ?*Entry = null,
    next: ?*Entry = null,

    fn deinit(self: *Entry) void {
        self.arena.deinit();
    }
};

const Key = struct {
    path: []const u8,
    language: language.Name,
};

const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(key.path);
        const language_tag: u8 = @intFromEnum(key.language);
        hasher.update(std.mem.asBytes(&language_tag));
        return hasher.final();
    }

    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.language == b.language and std.mem.eql(u8, a.path, b.path);
    }
};

const EntryMap = std.HashMapUnmanaged(Key, *Entry, KeyContext, 80);

const EntryPool = node_pool.NodePoolType(@sizeOf(Entry), @alignOf(Entry));
const max_map_capacity = (((@as(u64, 1) << 31) * 80) - 1) / 100;

pub const FileDiagnosticsCache = struct {
    gpa: std.mem.Allocator,
    capacity: usize,
    entries: EntryMap = .empty,
    pool: ?EntryPool = null,
    oldest: ?*Entry = null,
    newest: ?*Entry = null,

    pub fn init(gpa: std.mem.Allocator, capacity: usize) !FileDiagnosticsCache {
        if (capacity == 0 or capacity > max_map_capacity) return error.InvalidDiagnosticsCacheCapacity;
        return .{ .gpa = gpa, .capacity = capacity };
    }

    pub fn deinit(self: *FileDiagnosticsCache) void {
        // Save next before destroying each arena because the link fields live in
        // the pooled entry whose contents become invalid after release.
        var current = self.oldest;
        while (current) |entry| {
            const next = entry.next;
            self.destroyEntry(entry);
            current = next;
        }
        self.entries.deinit(self.gpa);
        if (self.pool) |*pool| pool.deinit();
        self.* = undefined;
    }

    pub fn get(
        self: *FileDiagnosticsCache,
        path: []const u8,
        lang: language.Name,
        content_hash: [32]u8,
        generation: u64,
    ) ?[]const diagnostic.Diagnostic {
        const entry = self.entries.get(.{ .path = path, .language = lang }) orelse return null;
        // Stale content is a miss and must not make the old entry more recent.
        if (!std.mem.eql(u8, &entry.content_hash, &content_hash) or entry.generation != generation) return null;
        self.promote(entry);
        return entry.diagnostics;
    }

    pub fn put(
        self: *FileDiagnosticsCache,
        path: []const u8,
        lang: language.Name,
        content_hash: [32]u8,
        generation: u64,
        diagnostics: []const diagnostic.Diagnostic,
    ) !void {
        try self.ensureStorage();
        // Fully build the replacement before changing the map or LRU list. An
        // allocation failure therefore preserves the old value and exact order.
        const entry = try self.createEntry(path, lang, content_hash, generation, diagnostics);
        errdefer self.destroyEntry(entry);

        const key = entryKey(entry);
        if (self.entries.get(key)) |old| {
            std.debug.assert(self.entries.remove(key));
            self.unlink(old);
            self.destroyEntry(old);
        } else if (self.entries.count() == self.capacity) {
            const old = self.oldest.?;
            std.debug.assert(self.entries.remove(entryKey(old)));
            self.unlink(old);
            self.destroyEntry(old);
        }

        self.entries.putAssumeCapacity(key, entry);
        self.pushNewest(entry);
    }

    fn createEntry(
        self: *FileDiagnosticsCache,
        path: []const u8,
        lang: language.Name,
        content_hash: [32]u8,
        generation: u64,
        diagnostics: []const diagnostic.Diagnostic,
    ) !*Entry {
        const pool = &self.pool.?;
        const raw = pool.acquire() orelse return error.DiagnosticsCachePoolExhausted;
        const entry: *Entry = @ptrCast(raw);
        entry.arena = .init(self.gpa);
        errdefer {
            entry.arena.deinit();
            pool.release(raw);
        }
        const arena = entry.arena.allocator();
        // The entry arena owns the path bytes used by the map key and every
        // diagnostic child allocation. The language enum needs no copy.
        entry.path = try arena.dupe(u8, path);
        entry.language = lang;
        entry.content_hash = content_hash;
        entry.generation = generation;
        entry.diagnostics = try dupeDiagnostics(arena, diagnostics);
        entry.previous = null;
        entry.next = null;
        return entry;
    }

    fn ensureStorage(self: *FileDiagnosticsCache) !void {
        if (self.pool != null) return;

        // Empty caches allocate nothing. On first put, reserve the complete map
        // so steady-state replacement can use putAssumeCapacity without failure.
        const map_capacity: u32 = @intCast(self.capacity);
        var entries: EntryMap = .empty;
        try entries.ensureTotalCapacity(self.gpa, map_capacity);
        errdefer entries.deinit(self.gpa);
        // Transactional build-before-evict needs one transient node beyond the
        // logical capacity. It is returned after replacement or eviction.
        const pool = try EntryPool.init(self.gpa, try std.math.add(usize, self.capacity, 1));
        self.entries = entries;
        self.pool = pool;
    }

    fn promote(self: *FileDiagnosticsCache, entry: *Entry) void {
        if (self.newest == entry) return;
        self.unlink(entry);
        self.pushNewest(entry);
    }

    fn pushNewest(self: *FileDiagnosticsCache, entry: *Entry) void {
        entry.previous = self.newest;
        entry.next = null;
        if (self.newest) |newest| newest.next = entry else self.oldest = entry;
        self.newest = entry;
    }

    fn unlink(self: *FileDiagnosticsCache, entry: *Entry) void {
        if (entry.previous) |previous| previous.next = entry.next else self.oldest = entry.next;
        if (entry.next) |next| next.previous = entry.previous else self.newest = entry.previous;
        entry.previous = null;
        entry.next = null;
    }

    fn destroyEntry(self: *FileDiagnosticsCache, entry: *Entry) void {
        entry.deinit();
        self.pool.?.release(@ptrCast(entry));
    }
};

fn entryKey(entry: *const Entry) Key {
    return .{ .path = entry.path, .language = entry.language };
}

fn dupeDiagnostics(
    arena: std.mem.Allocator,
    diagnostics: []const diagnostic.Diagnostic,
) ![]const diagnostic.Diagnostic {
    // Request diagnostics borrow parse, rule, and request arenas. Deep-copy all
    // slices so a cached entry has one independent lifetime.
    const out = try arena.alloc(diagnostic.Diagnostic, diagnostics.len);
    for (diagnostics, out) |d, *copy| {
        copy.* = .{
            .rule_id = try arena.dupe(u8, d.rule_id),
            .language = try arena.dupe(u8, d.language),
            .message = try arena.dupe(u8, d.message),
            .range = d.range,
            .severity = d.severity,
            .demoted = d.demoted,
            .capped = d.capped,
            .fingerprint = try arena.dupe(u8, d.fingerprint),
            .context = try dupeContext(arena, d.context),
            .fix = try dupeFix(arena, d.fix),
            .suggestions = try dupeSuggestions(arena, d.suggestions),
            .rule_scope = d.rule_scope,
        };
    }

    return out;
}

fn dupeContext(arena: std.mem.Allocator, context: []const diagnostic.Context) ![]const diagnostic.Context {
    const out = try arena.alloc(diagnostic.Context, context.len);
    for (context, out) |entry, *copy| {
        copy.* = .{
            .kind = entry.kind,
            .name = try arena.dupe(u8, entry.name),
            .range = entry.range,
        };
    }

    return out;
}

fn dupeFix(arena: std.mem.Allocator, fix: ?diagnostic.Fix) !?diagnostic.Fix {
    const value = fix orelse return null;

    return .{
        .range = value.range,
        .replacement = try arena.dupe(u8, value.replacement),
        .safety = value.safety,
    };
}

fn dupeSuggestions(arena: std.mem.Allocator, suggestions: []const diagnostic.Suggestion) ![]const diagnostic.Suggestion {
    const out = try arena.alloc(diagnostic.Suggestion, suggestions.len);
    for (suggestions, out) |entry, *copy| {
        copy.* = .{
            .label = try arena.dupe(u8, entry.label),
            .range = entry.range,
            .replacement = try arena.dupe(u8, entry.replacement),
        };
    }

    return out;
}

test "file diagnostics cache: empty cache misses" {
    const hash_a: [32]u8 = @splat(1);

    var cache = try FileDiagnosticsCache.init(std.testing.allocator, 4);
    defer cache.deinit();

    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/a.ts", .ts, hash_a, 0));
}

test "file diagnostics cache: matching project generations hit" {
    const sample = @import("../tests/server/diagnostics.zig").sample;

    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 4);
    defer cache.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try cache.put("src/a.ts", .ts, hash_a, 5, try sample(arena.allocator(), "generation five"));

    try std.testing.expectEqualStrings("generation five", cache.get("src/a.ts", .ts, hash_a, 5).?[0].message);
    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/a.ts", .ts, hash_a, 6));
}

test "file diagnostics cache: zero project generations hit" {
    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 4);
    defer cache.deinit();

    try cache.put("src/a.ts", .ts, hash_a, 0, &.{});

    try std.testing.expectEqual(@as(usize, 0), cache.get("src/a.ts", .ts, hash_a, 0).?.len);
}

test "file diagnostics cache: put then get returns the stored diagnostics" {
    const sample = @import("../tests/server/diagnostics.zig").sample;

    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 4);
    defer cache.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try cache.put("src/a.ts", .ts, hash_a, 0, try sample(arena.allocator(), "as any is not allowed"));

    const hit = cache.get("src/a.ts", .ts, hash_a, 0).?;
    try std.testing.expectEqual(@as(usize, 1), hit.len);
    try std.testing.expectEqualStrings("no-as-any", hit[0].rule_id);
    try std.testing.expectEqualStrings("as any is not allowed", hit[0].message);
    try std.testing.expectEqualStrings("abc123", hit[0].fingerprint);
    try std.testing.expectEqualStrings("render", hit[0].context[0].name);
    try std.testing.expectEqualStrings("unknown", hit[0].fix.?.replacement);
    try std.testing.expectEqualStrings("use unknown", hit[0].suggestions[0].label);
}

test "file diagnostics cache: a different content hash misses and put replaces the entry" {
    const sample = @import("../tests/server/diagnostics.zig").sample;

    const hash_a: [32]u8 = @splat(1);
    const hash_b: [32]u8 = @splat(2);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 4);
    defer cache.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try cache.put("src/a.ts", .ts, hash_a, 0, try sample(arena.allocator(), "first"));

    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/a.ts", .ts, hash_b, 0));

    try cache.put("src/a.ts", .ts, hash_b, 0, try sample(arena.allocator(), "second"));
    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/a.ts", .ts, hash_a, 0));
    try std.testing.expectEqualStrings("second", cache.get("src/a.ts", .ts, hash_b, 0).?[0].message);
}

test "file diagnostics cache: stored diagnostics survive the source arena teardown" {
    const sample = @import("../tests/server/diagnostics.zig").sample;

    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 4);
    defer cache.deinit();

    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try cache.put("src/a.ts", .ts, hash_a, 0, try sample(arena.allocator(), "outlives"));
    }

    const hit = cache.get("src/a.ts", .ts, hash_a, 0).?;
    try std.testing.expectEqualStrings("outlives", hit[0].message);
    try std.testing.expectEqualStrings("render", hit[0].context[0].name);
}

test "file diagnostics cache: stored diagnostics preserve capped state" {
    const sample = @import("../tests/server/diagnostics.zig").sample;

    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 4);
    defer cache.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const diagnostics = try sample(arena.allocator(), "capped");
    diagnostics[0].capped = true;
    try cache.put("src/a.ts", .ts, hash_a, 0, diagnostics);

    try std.testing.expectEqual(true, cache.get("src/a.ts", .ts, hash_a, 0).?[0].capped);
}

test "file diagnostics cache: LRU eviction keeps a promoted path" {
    const sample = @import("../tests/server/diagnostics.zig").sample;

    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 2);
    defer cache.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try cache.put("src/a.ts", .ts, hash_a, 0, try sample(arena.allocator(), "a"));
    try cache.put("src/b.ts", .ts, hash_a, 0, try sample(arena.allocator(), "b"));

    _ = cache.get("src/a.ts", .ts, hash_a, 0);
    try cache.put("src/c.ts", .ts, hash_a, 0, try sample(arena.allocator(), "c"));

    try std.testing.expectEqualStrings("a", cache.get("src/a.ts", .ts, hash_a, 0).?[0].message);
    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/b.ts", .ts, hash_a, 0));
    try std.testing.expectEqualStrings("c", cache.get("src/c.ts", .ts, hash_a, 0).?[0].message);
}

test "file diagnostics cache: an empty diagnostic slice is a valid cached value" {
    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 4);
    defer cache.deinit();

    try cache.put("src/clean.ts", .ts, hash_a, 0, &.{});

    const hit = cache.get("src/clean.ts", .ts, hash_a, 0).?;
    try std.testing.expectEqual(@as(usize, 0), hit.len);
}

test "file diagnostics cache: path lookup uses byte equality" {
    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 4);
    defer cache.deinit();

    const stored_path = try gpa.dupe(u8, "src/a.ts");
    defer gpa.free(stored_path);
    const lookup_path = try gpa.dupe(u8, "src/a.ts");
    defer gpa.free(lookup_path);
    try cache.put(stored_path, .ts, hash_a, 0, &.{});

    try std.testing.expectEqual(@as(usize, 0), cache.get(lookup_path, .ts, hash_a, 0).?.len);
}

test "file diagnostics cache: stale content does not promote an entry" {
    const sample = @import("../tests/server/diagnostics.zig").sample;

    const hash_a: [32]u8 = @splat(1);
    const hash_b: [32]u8 = @splat(2);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 2);
    defer cache.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try cache.put("src/a.ts", .ts, hash_a, 0, try sample(arena.allocator(), "a"));
    try cache.put("src/b.ts", .ts, hash_a, 0, try sample(arena.allocator(), "b"));
    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/a.ts", .ts, hash_b, 0));
    _ = cache.get("src/b.ts", .ts, hash_a, 0);
    try cache.put("src/c.ts", .ts, hash_a, 0, try sample(arena.allocator(), "c"));

    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/a.ts", .ts, hash_a, 0));
    try std.testing.expectEqualStrings("b", cache.get("src/b.ts", .ts, hash_a, 0).?[0].message);
}

test "file diagnostics cache: repeated eviction keeps only the newest entries" {
    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 2);
    defer cache.deinit();

    for (0..32) |index| {
        var path_buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "src/{d}.ts", .{index});
        try cache.put(path, .ts, hash_a, 0, &.{});
    }

    for (0..30) |index| {
        var path_buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "src/{d}.ts", .{index});
        try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get(path, .ts, hash_a, 0));
    }

    try std.testing.expectEqual(@as(usize, 0), cache.get("src/30.ts", .ts, hash_a, 0).?.len);
    try std.testing.expectEqual(@as(usize, 0), cache.get("src/31.ts", .ts, hash_a, 0).?.len);
}

test "file diagnostics cache: init rejects zero capacity" {
    try std.testing.expectError(
        error.InvalidDiagnosticsCacheCapacity,
        FileDiagnosticsCache.init(std.testing.allocator, 0),
    );
}

test "file diagnostics cache: failed replacement preserves the stored entry" {
    const hash_a: [32]u8 = @splat(1);
    const hash_b: [32]u8 = @splat(2);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const gpa = failing.allocator();
    var cache = try FileDiagnosticsCache.init(gpa, 2);
    defer cache.deinit();

    try cache.put("src/a.ts", .ts, hash_a, 0, &.{});
    failing.fail_index = failing.alloc_index;

    try std.testing.expectError(error.OutOfMemory, cache.put("src/a.ts", .ts, hash_b, 0, &.{}));
    try std.testing.expectEqual(@as(usize, 0), cache.get("src/a.ts", .ts, hash_a, 0).?.len);
    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/a.ts", .ts, hash_b, 0));
}

test "file diagnostics cache: failed full insertion preserves LRU order" {
    const hash_a: [32]u8 = @splat(1);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const gpa = failing.allocator();
    var cache = try FileDiagnosticsCache.init(gpa, 2);
    defer cache.deinit();

    try cache.put("src/a.ts", .ts, hash_a, 0, &.{});
    try cache.put("src/b.ts", .ts, hash_a, 0, &.{});
    _ = cache.get("src/a.ts", .ts, hash_a, 0);
    failing.fail_index = failing.alloc_index;

    try std.testing.expectError(error.OutOfMemory, cache.put("src/c.ts", .ts, hash_a, 0, &.{}));
    failing.fail_index = std.math.maxInt(usize);
    try cache.put("src/c.ts", .ts, hash_a, 0, &.{});

    try std.testing.expectEqual(@as(usize, 0), cache.get("src/a.ts", .ts, hash_a, 0).?.len);
    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/b.ts", .ts, hash_a, 0));
    try std.testing.expectEqual(@as(usize, 0), cache.get("src/c.ts", .ts, hash_a, 0).?.len);
}

test "file diagnostics cache: language is part of cache identity" {
    const sample = @import("../tests/server/diagnostics.zig").sample;

    const hash_a: [32]u8 = @splat(1);

    const gpa = std.testing.allocator;
    var cache = try FileDiagnosticsCache.init(gpa, 4);
    defer cache.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try cache.put("src/input", .ts, hash_a, 0, try sample(arena.allocator(), "typescript"));

    try std.testing.expectEqual(@as(?[]const diagnostic.Diagnostic, null), cache.get("src/input", .go, hash_a, 0));
    try cache.put("src/input", .go, hash_a, 0, try sample(arena.allocator(), "go"));

    try std.testing.expectEqualStrings("typescript", cache.get("src/input", .ts, hash_a, 0).?[0].message);
    try std.testing.expectEqualStrings("go", cache.get("src/input", .go, hash_a, 0).?[0].message);
}
