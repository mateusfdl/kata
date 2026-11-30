const std = @import("std");

const diagnostic = @import("diagnostic.zig");
const line_index = @import("line_index.zig");
const ReusableArena = @import("shared").reusable_arena.ReusableArena;

pub fn normalize(allocator: std.mem.Allocator, span: []const u8) ![]const u8 {
    var normalized: std.ArrayList(u8) = .empty;
    errdefer normalized.deinit(allocator);

    var pending_space = false;
    for (span) |byte| {
        if (isWhitespace(byte)) {
            if (normalized.items.len > 0) pending_space = true;
            continue;
        }

        if (pending_space) {
            try normalized.append(allocator, ' ');
            pending_space = false;
        }
        try normalized.append(allocator, byte);
    }

    return normalized.toOwnedSlice(allocator);
}

pub fn normalizedSpans(
    arena: std.mem.Allocator,
    source: []const u8,
    diagnostics: []const diagnostic.Diagnostic,
) ![][]const u8 {
    const bounds = try spanBounds(arena, source, diagnostics);
    const spans = try arena.alloc([]const u8, diagnostics.len);
    for (bounds, spans) |b, *span| span.* = try normalize(arena, source[b.start..b.end]);

    return spans;
}

pub fn assign(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    diagnostics: []diagnostic.Diagnostic,
) !void {
    var fingerprint_arena = ReusableArena.init(allocator);
    defer fingerprint_arena.deinit();
    const arena = fingerprint_arena.allocator();

    const bounds = try spanBounds(arena, source, diagnostics);
    const spans = try normalizeBounds(arena, source, bounds);

    const Finding = struct {
        rule_id: []const u8,
        normalized_span: []const u8,
        start: usize,
        end: usize,
        index: usize,
        occurrence_index: usize = 0,
    };

    const findings = try arena.alloc(Finding, diagnostics.len);
    for (diagnostics, 0..) |d, index| {
        findings[index] = .{
            .rule_id = d.rule_id,
            .normalized_span = spans[index],
            .start = bounds[index].start,
            .end = bounds[index].end,
            .index = index,
        };
    }

    std.mem.sort(Finding, findings, {}, struct {
        fn lessThan(_: void, a: Finding, b: Finding) bool {
            const rule_order = std.mem.order(u8, a.rule_id, b.rule_id);
            if (rule_order != .eq) return rule_order == .lt;
            const span_order = std.mem.order(u8, a.normalized_span, b.normalized_span);
            if (span_order != .eq) return span_order == .lt;
            return comesBefore(a, b);
        }
    }.lessThan);

    var occurrence_index: usize = 0;
    for (findings, 0..) |*finding, index| {
        if (index == 0 or !sameGroup(findings[index - 1], finding.*)) occurrence_index = 0 else occurrence_index += 1;
        finding.occurrence_index = occurrence_index;
    }

    for (findings) |finding| {
        const d = &diagnostics[finding.index];

        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(finding.rule_id);
        hasher.update("\x00");
        hasher.update(path);
        hasher.update("\x00");
        hasher.update(finding.normalized_span);
        hasher.update("\x00");
        var occurrence_buffer: [20]u8 = undefined;
        const occurrence = try std.fmt.bufPrint(&occurrence_buffer, "{d}", .{finding.occurrence_index});
        hasher.update(occurrence);
        hasher.final(&digest);

        const hex = std.fmt.bytesToHex(digest, .lower);
        d.fingerprint = try allocator.dupe(u8, &hex);
    }
}

pub const Span = struct {
    start: usize,
    end: usize,
};

pub fn byteSpans(
    arena: std.mem.Allocator,
    source: []const u8,
    ranges: []const diagnostic.Range,
) ![]const Span {
    var index = try line_index.LineIndex.init(arena, source);
    defer index.deinit(arena);

    const bounds = try arena.alloc(Span, ranges.len);
    for (ranges, bounds) |range, *b| {
        const byte_range = index.byteRange(source.len, range);
        b.* = .{ .start = byte_range.start, .end = byte_range.end };
    }

    return bounds;
}

fn spanBounds(
    arena: std.mem.Allocator,
    source: []const u8,
    diagnostics: []const diagnostic.Diagnostic,
) ![]const Span {
    const ranges = try arena.alloc(diagnostic.Range, diagnostics.len);
    for (diagnostics, ranges) |d, *range| range.* = d.range;

    return byteSpans(arena, source, ranges);
}

fn normalizeBounds(
    arena: std.mem.Allocator,
    source: []const u8,
    bounds: []const Span,
) ![][]const u8 {
    const spans = try arena.alloc([]const u8, bounds.len);
    for (bounds, spans) |bound, *span| span.* = try normalize(arena, source[bound.start..bound.end]);
    return spans;
}

fn comesBefore(a: anytype, b: @TypeOf(a)) bool {
    if (a.start != b.start) return a.start < b.start;
    if (a.end != b.end) return a.end < b.end;
    return a.index < b.index;
}

fn sameGroup(a: anytype, b: @TypeOf(a)) bool {
    return std.mem.eql(u8, a.rule_id, b.rule_id) and std.mem.eql(u8, a.normalized_span, b.normalized_span);
}

fn isWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

test "fingerprint: normalize collapses whitespace runs" {
    const cases = [_]struct {
        input: []const u8,
        expected: []const u8,
    }{
        .{ .input = "value", .expected = "value" },
        .{ .input = "  value  ", .expected = "value" },
        .{ .input = "left\t\tright", .expected = "left right" },
        .{ .input = "left\n\nright", .expected = "left right" },
        .{ .input = " \tleft\r\n \tright\n", .expected = "left right" },
        .{ .input = " \t\r\n", .expected = "" },
        .{ .input = "", .expected = "" },
    };

    for (cases) |case| {
        const normalized = try normalize(std.testing.allocator, case.input);
        defer std.testing.allocator.free(normalized);

        try std.testing.expectEqualStrings(case.expected, normalized);
    }
}

test "fingerprint: normalize preserves non UTF-8 bytes" {
    const input = [_]u8{ 0xff, ' ', ' ', 0x80 };
    const expected = [_]u8{ 0xff, ' ', 0x80 };
    const normalized = try normalize(std.testing.allocator, &input);
    defer std.testing.allocator.free(normalized);

    try std.testing.expectEqualSlices(u8, &expected, normalized);
}

test "fingerprint: normalizedSpans returns one normalized span per diagnostic in input order" {
    const finding = @import("engine-test").fingerprint.finding;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const diagnostics = [_]diagnostic.Diagnostic{
        finding("rule", 0, 0, 0, 9),
        finding("rule", 1, 2, 1, 9),
    };
    const spans = try normalizedSpans(arena.allocator(), "one  \ttwo\nxxthree\n", &diagnostics);

    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectEqualStrings("one two", spans[0]);
    try std.testing.expectEqualStrings("three", spans[1]);
}

test "fingerprint: normalizedSpans slices multi-line spans and clamps ranges" {
    const finding = @import("engine-test").fingerprint.finding;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const diagnostics = [_]diagnostic.Diagnostic{
        finding("rule", 0, 2, 1, 5),
        finding("rule", 20, 20, 30, 30),
        finding("rule", 0, 5, 0, 2),
    };
    const spans = try normalizedSpans(arena.allocator(), "xxleft\nrightyy", &diagnostics);

    try std.testing.expectEqual(@as(usize, 3), spans.len);
    try std.testing.expectEqualStrings("left right", spans[0]);
    try std.testing.expectEqualStrings("", spans[1]);
    try std.testing.expectEqualStrings("", spans[2]);
}

test "fingerprint: normalizedSpans clamps columns at the selected line end" {
    const finding = @import("engine-test").fingerprint.finding;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const diagnostics = [_]diagnostic.Diagnostic{
        finding("rule", 0, 1, 0, 99),
        finding("rule", 1, 2, 1, 99),
    };
    const spans = try normalizedSpans(arena.allocator(), "ab\ncdef\nz", &diagnostics);

    try std.testing.expectEqualStrings("b", spans[0]);
    try std.testing.expectEqualStrings("ef", spans[1]);
}

test "fingerprint: assign distinguishes duplicate spans in source order" {
    const finding = @import("engine-test").fingerprint.finding;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diagnostics = [_]diagnostic.Diagnostic{
        finding("rule", 0, 0, 0, 3),
        finding("rule", 0, 4, 0, 7),
    };
    try assign(arena.allocator(), "src/a.ts", "bad bad", &diagnostics);

    try std.testing.expectEqualStrings("7e4b9ca1bb52d1b0e7d481d72ee621e5e68f1f3cea974a84c7a15fe0fba47785", diagnostics[0].fingerprint);
    try std.testing.expectEqualStrings("4c6404b3742c24411d02a3565311983bcdc527124af8708ca67bd23736f9acb4", diagnostics[1].fingerprint);

    std.mem.reverse(diagnostic.Diagnostic, &diagnostics);
    try assign(arena.allocator(), "src/a.ts", "bad bad", &diagnostics);

    try std.testing.expectEqualStrings("4c6404b3742c24411d02a3565311983bcdc527124af8708ca67bd23736f9acb4", diagnostics[0].fingerprint);
    try std.testing.expectEqualStrings("7e4b9ca1bb52d1b0e7d481d72ee621e5e68f1f3cea974a84c7a15fe0fba47785", diagnostics[1].fingerprint);
}

test "fingerprint: assign is stable across unrelated edits and line movement" {
    const finding = @import("engine-test").fingerprint.finding;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var before = [_]diagnostic.Diagnostic{finding("rule", 1, 0, 1, 3)};
    try assign(arena.allocator(), "src/a.ts", "one\nbad\n", &before);

    var after = [_]diagnostic.Diagnostic{finding("rule", 2, 0, 2, 3)};
    try assign(arena.allocator(), "src/a.ts", "changed\nelsewhere\nbad\n", &after);

    try std.testing.expectEqualStrings(before[0].fingerprint, after[0].fingerprint);
}

test "fingerprint: assign is stable across span whitespace formatting" {
    const finding = @import("engine-test").fingerprint.finding;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var compact = [_]diagnostic.Diagnostic{finding("rule", 0, 0, 0, 8)};
    try assign(arena.allocator(), "src/a.ts", "left bad", &compact);

    var formatted = [_]diagnostic.Diagnostic{finding("rule", 0, 0, 1, 4)};
    try assign(arena.allocator(), "src/a.ts", "left \t\n bad", &formatted);

    try std.testing.expectEqualStrings(compact[0].fingerprint, formatted[0].fingerprint);
}

test "fingerprint: assign includes rule id and path" {
    const finding = @import("engine-test").fingerprint.finding;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var base = [_]diagnostic.Diagnostic{finding("rule", 0, 0, 0, 3)};
    try assign(arena.allocator(), "src/a.ts", "bad", &base);

    var other_rule = [_]diagnostic.Diagnostic{finding("other", 0, 0, 0, 3)};
    try assign(arena.allocator(), "src/a.ts", "bad", &other_rule);

    var other_path = [_]diagnostic.Diagnostic{finding("rule", 0, 0, 0, 3)};
    try assign(arena.allocator(), "src/b.ts", "bad", &other_path);

    try std.testing.expect(!std.mem.eql(u8, base[0].fingerprint, other_rule[0].fingerprint));
    try std.testing.expect(!std.mem.eql(u8, base[0].fingerprint, other_path[0].fingerprint));
}

test "fingerprint: assign slices multi-line spans and clamps ranges" {
    const finding = @import("engine-test").fingerprint.finding;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var multi_line = [_]diagnostic.Diagnostic{finding("rule", 0, 2, 1, 5)};
    try assign(arena.allocator(), "src/a.ts", "xxleft\nrightyy", &multi_line);

    var equivalent = [_]diagnostic.Diagnostic{finding("rule", 0, 0, 0, 10)};
    try assign(arena.allocator(), "src/a.ts", "left right", &equivalent);

    try std.testing.expectEqualStrings(equivalent[0].fingerprint, multi_line[0].fingerprint);

    var past_end = [_]diagnostic.Diagnostic{finding("rule", 20, 20, 30, 30)};
    try assign(arena.allocator(), "src/a.ts", "short", &past_end);

    try std.testing.expectEqual(@as(usize, 64), past_end[0].fingerprint.len);
    for (past_end[0].fingerprint) |byte| try std.testing.expect(std.ascii.isHex(byte) and !std.ascii.isUpper(byte));
}
