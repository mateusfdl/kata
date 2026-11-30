const std = @import("std");

const baseline_matcher = @import("baseline_matcher.zig");
const diagnostic = @import("diagnostic.zig");
const fingerprint = @import("fingerprint.zig");

const BlockHash = [std.crypto.hash.sha2.Sha256.digest_length]u8;

const StringContext = struct {
    pub fn hash(_: StringContext, key: []const u8) u64 {
        return std.hash.Wyhash.hash(0, key);
    }

    pub fn eql(_: StringContext, a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

const SpanKey = struct {
    rule_id: []const u8,
    span: []const u8,
};

const SpanContext = struct {
    pub fn hash(_: SpanContext, key: SpanKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(key.rule_id);
        hasher.update(key.span);
        return hasher.final();
    }

    pub fn eql(_: SpanContext, a: SpanKey, b: SpanKey) bool {
        return std.mem.eql(u8, a.rule_id, b.rule_id) and std.mem.eql(u8, a.span, b.span);
    }
};

const BlockKey = struct {
    rule_id: []const u8,
    block: BlockHash,
};

const BlockContext = struct {
    pub fn hash(_: BlockContext, key: BlockKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(key.rule_id);
        hasher.update(&key.block);
        return hasher.final();
    }

    pub fn eql(_: BlockContext, a: BlockKey, b: BlockKey) bool {
        return std.mem.eql(u8, a.rule_id, b.rule_id) and std.mem.eql(u8, &a.block, &b.block);
    }
};

const FingerprintKeys = baseline_matcher.Keys([]const u8, StringContext);
const SpanKeys = baseline_matcher.Keys(SpanKey, SpanContext);
const BlockKeys = baseline_matcher.Keys(BlockKey, BlockContext);

pub fn demote(
    arena: std.mem.Allocator,
    source: []const u8,
    diagnostics: []diagnostic.Diagnostic,
    baseline_source: []const u8,
    baseline: []const diagnostic.Diagnostic,
) !usize {
    const current_spans = try fingerprint.normalizedSpans(arena, source, diagnostics);
    const baseline_spans = try fingerprint.normalizedSpans(arena, baseline_source, baseline);

    const current_blocks = try blockHashes(arena, source, diagnostics);
    const baseline_blocks = try blockHashes(arena, baseline_source, baseline);

    std.debug.assert(current_spans.len == diagnostics.len);
    std.debug.assert(current_blocks.len == diagnostics.len);
    std.debug.assert(baseline_spans.len == baseline.len);
    std.debug.assert(baseline_blocks.len == baseline.len);

    const current_fingerprints = try fingerprintKeys(arena, diagnostics, true);
    const baseline_fingerprints = try fingerprintKeys(arena, baseline, false);

    const current_span_keys = try spanKeys(arena, diagnostics, current_spans, true);
    const baseline_span_keys = try spanKeys(arena, baseline, baseline_spans, false);

    const current_block_keys = try blockKeys(arena, diagnostics, current_blocks, true);
    const baseline_block_keys = try blockKeys(arena, baseline, baseline_blocks, false);

    // matching mutates only current enforcing errors. baseline warnings remain
    // candidates because they still prove that a finding existed at the ref.
    var state = try baseline_matcher.match(
        arena,
        FingerprintKeys.init(current_fingerprints, baseline_fingerprints, .{}),
        SpanKeys.init(current_span_keys, baseline_span_keys, .{}),
        BlockKeys.init(current_block_keys, baseline_block_keys, .{}),
    );
    defer state.deinit();

    var count: usize = 0;
    for (diagnostics, state.matched) |*d, hit| {
        if (!hit) continue;
        d.severity = .warn;
        d.demoted = true;
        count += 1;
    }

    return count;
}

fn fingerprintKeys(
    arena: std.mem.Allocator,
    diagnostics: []const diagnostic.Diagnostic,
    errors_only: bool,
) ![]const ?[]const u8 {
    const keys = try arena.alloc(?[]const u8, diagnostics.len);
    for (diagnostics, keys) |d, *key| {
        key.* = null;
        if (errors_only and d.severity != .@"error") continue;
        if (d.fingerprint.len > 0) key.* = d.fingerprint;
    }

    return keys;
}

fn spanKeys(
    arena: std.mem.Allocator,
    diagnostics: []const diagnostic.Diagnostic,
    spans: []const []const u8,
    errors_only: bool,
) ![]const ?SpanKey {
    std.debug.assert(diagnostics.len == spans.len);

    const keys = try arena.alloc(?SpanKey, diagnostics.len);
    for (diagnostics, spans, keys) |d, span, *key| {
        key.* = null;
        if (errors_only and d.severity != .@"error") continue;
        key.* = .{ .rule_id = d.rule_id, .span = span };
    }

    return keys;
}

fn blockKeys(
    arena: std.mem.Allocator,
    diagnostics: []const diagnostic.Diagnostic,
    blocks: []const ?BlockHash,
    errors_only: bool,
) ![]const ?BlockKey {
    std.debug.assert(diagnostics.len == blocks.len);

    const keys = try arena.alloc(?BlockKey, diagnostics.len);
    for (diagnostics, blocks, keys) |d, optional_block, *key| {
        key.* = null;
        if (errors_only and d.severity != .@"error") continue;
        const block = optional_block orelse continue;
        key.* = .{ .rule_id = d.rule_id, .block = block };
    }

    return keys;
}

fn blockHashes(
    arena: std.mem.Allocator,
    source: []const u8,
    diagnostics: []const diagnostic.Diagnostic,
) ![]const ?BlockHash {
    // reuse normalized-span logic with the outermost diagnostic context range.
    // hashes avoid retaining large normalized block slices in matching keys.
    const blocks = try arena.alloc(diagnostic.Diagnostic, diagnostics.len);
    for (diagnostics, blocks) |d, *block| {
        block.* = d;
        if (d.context.len > 0) block.range = d.context[d.context.len - 1].range;
    }

    const spans = try fingerprint.normalizedSpans(arena, source, blocks);
    const hashes = try arena.alloc(?BlockHash, diagnostics.len);
    std.debug.assert(spans.len == diagnostics.len);
    std.debug.assert(hashes.len == diagnostics.len);
    for (diagnostics, spans, hashes) |d, span, *hash| {
        if (d.context.len == 0) {
            hash.* = null;
            continue;
        }

        var digest: BlockHash = undefined;
        std.crypto.hash.sha2.Sha256.hash(span, &digest, .{});
        hash.* = digest;
    }

    return hashes;
}

test "baseline: identical fingerprint demotes and flags" {
    const finding = @import("engine-test").baseline.finding;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var diagnostics = [_]diagnostic.Diagnostic{finding("rule", .@"error", "aaa", 0, 0, 0, 3)};
    const before = [_]diagnostic.Diagnostic{finding("rule", .@"error", "aaa", 0, 0, 0, 3)};

    const demoted = try demote(arena_state.allocator(), "bad\n", &diagnostics, "bad\n", &before);

    try std.testing.expectEqual(@as(usize, 1), demoted);
    try std.testing.expectEqual(diagnostic.Severity.warn, diagnostics[0].severity);
    try std.testing.expectEqual(true, diagnostics[0].demoted);
}

test "baseline: moved duplicate demotes on rule and span" {
    const finding = @import("engine-test").baseline.finding;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var diagnostics = [_]diagnostic.Diagnostic{finding("rule", .@"error", "fp-current", 1, 0, 1, 3)};
    const before = [_]diagnostic.Diagnostic{finding("rule", .warn, "fp-before", 0, 0, 0, 3)};

    const demoted = try demote(arena_state.allocator(), "ok\nbad\n", &diagnostics, "bad\nok\n", &before);

    try std.testing.expectEqual(@as(usize, 1), demoted);
    try std.testing.expectEqual(diagnostic.Severity.warn, diagnostics[0].severity);
    try std.testing.expectEqual(true, diagnostics[0].demoted);
}

test "baseline: changed span inside an intact block demotes on block hash" {
    const finding = @import("engine-test").baseline.finding;

    const function_context = [_]diagnostic.Context{.{
        .kind = .function,
        .name = "f",
        .range = .{ .start = .{ .line = 0, .column = 0 }, .end = .{ .line = 0, .column = 33 } },
    }};

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const source = "function f() { alpha(); beta(); }";

    var diagnostics = [_]diagnostic.Diagnostic{finding("rule", .@"error", "fp-current", 0, 15, 0, 20)};
    diagnostics[0].context = &function_context;
    var before = [_]diagnostic.Diagnostic{finding("rule", .@"error", "fp-before", 0, 15, 0, 22)};
    before[0].context = &function_context;

    const demoted = try demote(arena_state.allocator(), source, &diagnostics, source, &before);

    try std.testing.expectEqual(@as(usize, 1), demoted);
    try std.testing.expectEqual(diagnostic.Severity.warn, diagnostics[0].severity);
    try std.testing.expectEqual(true, diagnostics[0].demoted);
}

test "baseline: ambiguous block hash never demotes" {
    const finding = @import("engine-test").baseline.finding;

    const function_context = [_]diagnostic.Context{.{
        .kind = .function,
        .name = "f",
        .range = .{ .start = .{ .line = 0, .column = 0 }, .end = .{ .line = 0, .column = 33 } },
    }};

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const source = "function f() { alpha(); beta(); }";

    var diagnostics = [_]diagnostic.Diagnostic{
        finding("rule", .@"error", "fp-a", 0, 15, 0, 20),
        finding("rule", .@"error", "fp-b", 0, 24, 0, 28),
    };
    diagnostics[0].context = &function_context;
    diagnostics[1].context = &function_context;
    var before = [_]diagnostic.Diagnostic{finding("rule", .@"error", "fp-c", 0, 15, 0, 22)};
    before[0].context = &function_context;

    const demoted = try demote(arena_state.allocator(), source, &diagnostics, source, &before);

    try std.testing.expectEqual(@as(usize, 0), demoted);
    try std.testing.expectEqual(diagnostic.Severity.@"error", diagnostics[0].severity);
    try std.testing.expectEqual(diagnostic.Severity.@"error", diagnostics[1].severity);
    try std.testing.expectEqual(false, diagnostics[0].demoted);
    try std.testing.expectEqual(false, diagnostics[1].demoted);
}

test "baseline: warnings are never candidates" {
    const finding = @import("engine-test").baseline.finding;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var diagnostics = [_]diagnostic.Diagnostic{finding("rule", .warn, "aaa", 0, 0, 0, 3)};
    const before = [_]diagnostic.Diagnostic{finding("rule", .@"error", "aaa", 0, 0, 0, 3)};

    const demoted = try demote(arena_state.allocator(), "bad\n", &diagnostics, "bad\n", &before);

    try std.testing.expectEqual(@as(usize, 0), demoted);
    try std.testing.expectEqual(diagnostic.Severity.warn, diagnostics[0].severity);
    try std.testing.expectEqual(false, diagnostics[0].demoted);
}

test "baseline: unmatched current error stands" {
    const finding = @import("engine-test").baseline.finding;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var diagnostics = [_]diagnostic.Diagnostic{finding("rule", .@"error", "aaa", 0, 0, 0, 3)};
    const before = [_]diagnostic.Diagnostic{finding("other", .@"error", "bbb", 0, 0, 0, 2)};

    const demoted = try demote(arena_state.allocator(), "bad\n", &diagnostics, "ok\n", &before);

    try std.testing.expectEqual(@as(usize, 0), demoted);
    try std.testing.expectEqual(diagnostic.Severity.@"error", diagnostics[0].severity);
    try std.testing.expectEqual(false, diagnostics[0].demoted);
}

test "baseline: unmatched baseline finding expires silently" {
    const finding = @import("engine-test").baseline.finding;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var diagnostics = [_]diagnostic.Diagnostic{};
    const before = [_]diagnostic.Diagnostic{finding("rule", .@"error", "aaa", 0, 0, 0, 3)};

    const demoted = try demote(arena_state.allocator(), "ok\n", &diagnostics, "bad\n", &before);

    try std.testing.expectEqual(@as(usize, 0), demoted);
}

test "baseline: each baseline finding demotes at most one error" {
    const finding = @import("engine-test").baseline.finding;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var diagnostics = [_]diagnostic.Diagnostic{
        finding("rule", .@"error", "fp-a", 0, 0, 0, 3),
        finding("rule", .@"error", "fp-b", 0, 4, 0, 7),
    };
    const before = [_]diagnostic.Diagnostic{finding("rule", .@"error", "fp-c", 0, 0, 0, 3)};

    const demoted = try demote(arena_state.allocator(), "bad bad", &diagnostics, "bad", &before);

    try std.testing.expectEqual(@as(usize, 1), demoted);
    try std.testing.expectEqual(diagnostic.Severity.warn, diagnostics[0].severity);
    try std.testing.expectEqual(true, diagnostics[0].demoted);
    try std.testing.expectEqual(diagnostic.Severity.@"error", diagnostics[1].severity);
    try std.testing.expectEqual(false, diagnostics[1].demoted);
}

test "baseline: competing exact keys use the first current finding" {
    const finding = @import("engine-test").baseline.finding;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var diagnostics = [_]diagnostic.Diagnostic{
        finding("rule", .@"error", "exact", 0, 0, 0, 3),
        finding("rule", .@"error", "exact", 0, 4, 0, 7),
    };
    const before = [_]diagnostic.Diagnostic{finding("rule", .@"error", "exact", 0, 4, 0, 7)};

    const demoted = try demote(arena_state.allocator(), "one two", &diagnostics, "one two", &before);

    try std.testing.expectEqual(@as(usize, 1), demoted);
    try std.testing.expectEqual(diagnostic.Severity.warn, diagnostics[0].severity);
    try std.testing.expectEqual(true, diagnostics[0].demoted);
    try std.testing.expectEqual(diagnostic.Severity.@"error", diagnostics[1].severity);
    try std.testing.expectEqual(false, diagnostics[1].demoted);
}

test "baseline: block groups become unique after exact stages" {
    const finding = @import("engine-test").baseline.finding;

    const function_context = [_]diagnostic.Context{.{
        .kind = .function,
        .name = "f",
        .range = .{ .start = .{ .line = 0, .column = 0 }, .end = .{ .line = 0, .column = 33 } },
    }};

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const source = "function f() { alpha(); beta(); }";
    var diagnostics = [_]diagnostic.Diagnostic{
        finding("rule", .@"error", "exact", 0, 15, 0, 20),
        finding("rule", .@"error", "current", 0, 24, 0, 28),
    };
    diagnostics[0].context = &function_context;
    diagnostics[1].context = &function_context;
    var before = [_]diagnostic.Diagnostic{
        finding("rule", .@"error", "exact", 0, 15, 0, 22),
        finding("rule", .@"error", "baseline", 0, 23, 0, 30),
    };
    before[0].context = &function_context;
    before[1].context = &function_context;

    const demoted = try demote(arena_state.allocator(), source, &diagnostics, source, &before);

    try std.testing.expectEqual(@as(usize, 2), demoted);
    try std.testing.expectEqual(diagnostic.Severity.warn, diagnostics[0].severity);
    try std.testing.expectEqual(true, diagnostics[0].demoted);
    try std.testing.expectEqual(diagnostic.Severity.warn, diagnostics[1].severity);
    try std.testing.expectEqual(true, diagnostics[1].demoted);
}
