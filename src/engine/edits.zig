const std = @import("std");

const diagnostic = @import("diagnostic.zig");
const line_index = @import("line_index.zig");

pub const Edit = struct {
    start: usize,
    end: usize,
    text: []const u8,
};

pub const IndexedEdit = struct {
    edit: Edit,
    input_index: usize,
};

pub const RejectionReason = enum {
    duplicate,
    conflict,
};

pub const RejectedEdit = struct {
    edit: Edit,
    input_index: usize,
    reason: RejectionReason,
};

pub const EditSelection = struct {
    accepted: []const IndexedEdit,
    rejected: []const RejectedEdit,

    pub fn apply(self: EditSelection, allocator: std.mem.Allocator, source: []const u8) ![]u8 {
        // accepted is ordered and non-overlapping, so one forward pass can copy
        // unchanged spans and replacements without adjusting later offsets.
        var output_len = source.len;
        for (self.accepted) |indexed| {
            const edit = indexed.edit;
            if (edit.start > edit.end or edit.end > source.len) return error.InvalidEditRange;
            output_len = try std.math.sub(usize, output_len, edit.end - edit.start);
            output_len = try std.math.add(usize, output_len, edit.text.len);
        }

        const output = try allocator.alloc(u8, output_len);
        var source_cursor: usize = 0;
        var output_cursor: usize = 0;
        for (self.accepted) |indexed| {
            const edit = indexed.edit;
            const unchanged = source[source_cursor..edit.start];

            @memcpy(output[output_cursor..][0..unchanged.len], unchanged);
            output_cursor += unchanged.len;
            @memcpy(output[output_cursor..][0..edit.text.len], edit.text);

            output_cursor += edit.text.len;
            source_cursor = edit.end;
        }

        const remaining = source[source_cursor..];
        @memcpy(output[output_cursor..][0..remaining.len], remaining);

        return output;
    }
};

pub fn selectNonOverlapping(allocator: std.mem.Allocator, list: []const Edit) !EditSelection {
    // Sort by source range, then preserve input order as the final tie-breaker.
    // For one start offset, this gives the shortest range priority; for an
    // identical range, the first producer wins.
    const ordered = try allocator.alloc(IndexedEdit, list.len);

    for (list, 0..) |edit, input_index| {
        ordered[input_index] = .{ .edit = edit, .input_index = input_index };
    }

    std.sort.pdq(IndexedEdit, ordered, {}, lessThan);

    const accepted = try allocator.alloc(IndexedEdit, list.len);
    const rejected = try allocator.alloc(RejectedEdit, list.len);

    var accepted_len: usize = 0;
    var rejected_len: usize = 0;

    for (ordered) |candidate| {
        if (accepted_len == 0) {
            accepted[accepted_len] = candidate;
            accepted_len += 1;

            continue;
        }

        // Accepted edits are sorted and non-overlapping. Only the last accepted
        // range can overlap this candidate.
        const previous = accepted[accepted_len - 1];
        const overlaps = candidate.edit.start < previous.edit.end;
        const same_start = candidate.edit.start == previous.edit.start;

        if (!overlaps and !same_start) {
            accepted[accepted_len] = candidate;
            accepted_len += 1;

            continue;
        }

        rejected[rejected_len] = .{
            .edit = candidate.edit,
            .input_index = candidate.input_index,
            .reason = if (equal(candidate.edit, previous.edit)) .duplicate else .conflict,
        };

        rejected_len += 1;
    }

    return .{
        .accepted = accepted[0..accepted_len],
        .rejected = rejected[0..rejected_len],
    };
}

fn lessThan(context: void, a: IndexedEdit, b: IndexedEdit) bool {
    _ = context;
    if (a.edit.start != b.edit.start) return a.edit.start < b.edit.start;

    if (a.edit.end != b.edit.end) return a.edit.end < b.edit.end;

    return a.input_index < b.input_index;
}

fn equal(a: Edit, b: Edit) bool {
    return a.start == b.start and
        a.end == b.end and
        std.mem.eql(u8, a.text, b.text);
}

pub fn fromFixes(
    arena: std.mem.Allocator,
    source: []const u8,
    fixes: []const diagnostic.Fix,
) ![]Edit {
    var index = try line_index.LineIndex.init(arena, source);
    defer index.deinit(arena);

    const out = try arena.alloc(Edit, fixes.len);
    for (fixes, out) |fix, *edit| {
        const range = index.byteRange(source.len, fix.range);
        edit.* = .{ .start = range.start, .end = range.end, .text = fix.replacement };
    }

    return out;
}

test "edits: fromFixes converts line and column ranges to byte offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const source = "a\nconst n = parseInt(x);\n";
    const fixes = [_]diagnostic.Fix{.{
        .range = .{ .start = .{ .line = 1, .column = 10 }, .end = .{ .line = 1, .column = 18 } },
        .replacement = "Number.parseInt",
        .safety = .safe,
    }};
    const list = try fromFixes(arena.allocator(), source, &fixes);

    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(@as(usize, 12), list[0].start);
    try std.testing.expectEqual(@as(usize, 20), list[0].end);
    try std.testing.expectEqualStrings("Number.parseInt", list[0].text);
}

test "edits: fromFixes clamps columns at the selected line end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const fixes = [_]diagnostic.Fix{.{
        .range = .{ .start = .{ .line = 0, .column = 1 }, .end = .{ .line = 0, .column = 99 } },
        .replacement = "x",
        .safety = .safe,
    }};
    const list = try fromFixes(arena.allocator(), "ab\ncdef\n", &fixes);

    try std.testing.expectEqual(@as(usize, 1), list[0].start);
    try std.testing.expectEqual(@as(usize, 2), list[0].end);
}

test "edits: applies one replacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{.{ .start = 10, .end = 18, .text = "Number.parseInt" }};
    const selection = try selectNonOverlapping(arena.allocator(), &list);
    const result = try selection.apply(arena.allocator(), "const n = parseInt(x);\n");

    try std.testing.expectEqualStrings("const n = Number.parseInt(x);\n", result);
}

test "edits: an empty replacement deletes the span" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{.{ .start = 5, .end = 11, .text = "" }};
    const selection = try selectNonOverlapping(arena.allocator(), &list);
    const result = try selection.apply(arena.allocator(), "keep DELETE keep\n");

    try std.testing.expectEqualStrings("keep  keep\n", result);
}

test "edits: applies unsorted edits in position order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{
        .{ .start = 8, .end = 9, .text = "two" },
        .{ .start = 0, .end = 3, .text = "one" },
    };
    const selection = try selectNonOverlapping(arena.allocator(), &list);
    const result = try selection.apply(arena.allocator(), "aaa bbb c ddd\n");

    try std.testing.expectEqualStrings("one bbb two ddd\n", result);
}

test "edits: same range with different text keeps the first input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{
        .{ .start = 0, .end = 4, .text = "kept" },
        .{ .start = 0, .end = 4, .text = "lost" },
    };
    const selection = try selectNonOverlapping(arena.allocator(), &list);
    const result = try selection.apply(arena.allocator(), "aaaa rest\n");

    try std.testing.expectEqualStrings("kept rest\n", result);
    try std.testing.expectEqual(@as(usize, 1), selection.accepted.len);
    try std.testing.expectEqual(@as(usize, 0), selection.accepted[0].input_index);
    try std.testing.expectEqualStrings("kept", selection.accepted[0].edit.text);
    try std.testing.expectEqual(@as(usize, 1), selection.rejected.len);
    try std.testing.expectEqual(@as(usize, 1), selection.rejected[0].input_index);
    try std.testing.expectEqualStrings("lost", selection.rejected[0].edit.text);
    try std.testing.expectEqual(RejectionReason.conflict, selection.rejected[0].reason);
}

test "edits: same start with different ends keeps the shortest edit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{
        .{ .start = 0, .end = 8, .text = "lost" },
        .{ .start = 0, .end = 4, .text = "kept" },
    };
    const selection = try selectNonOverlapping(arena.allocator(), &list);
    const result = try selection.apply(arena.allocator(), "aaaabbbbcccc\n");

    try std.testing.expectEqualStrings("keptbbbbcccc\n", result);
    try std.testing.expectEqual(@as(usize, 1), selection.accepted[0].input_index);
    try std.testing.expectEqual(@as(usize, 0), selection.rejected[0].input_index);
    try std.testing.expectEqual(RejectionReason.conflict, selection.rejected[0].reason);
}

test "edits: crossing overlap rejects the later edit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{
        .{ .start = 0, .end = 8, .text = "first" },
        .{ .start = 4, .end = 12, .text = "second" },
    };
    const selection = try selectNonOverlapping(arena.allocator(), &list);
    const result = try selection.apply(arena.allocator(), "aaaabbbbcccc\n");

    try std.testing.expectEqualStrings("firstcccc\n", result);
    try std.testing.expectEqual(@as(usize, 1), selection.accepted.len);
    try std.testing.expectEqual(@as(usize, 1), selection.rejected.len);
    try std.testing.expectEqual(RejectionReason.conflict, selection.rejected[0].reason);
}

test "edits: exact duplicate is distinct from a conflict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{
        .{ .start = 0, .end = 4, .text = "same" },
        .{ .start = 0, .end = 4, .text = "same" },
    };
    const selection = try selectNonOverlapping(arena.allocator(), &list);
    const result = try selection.apply(arena.allocator(), "aaaa rest\n");

    try std.testing.expectEqualStrings("same rest\n", result);
    try std.testing.expectEqual(@as(usize, 1), selection.accepted.len);
    try std.testing.expectEqual(@as(usize, 1), selection.rejected.len);
    try std.testing.expectEqual(RejectionReason.duplicate, selection.rejected[0].reason);
}

test "edits: adjacent edits are accepted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{
        .{ .start = 0, .end = 4, .text = "left" },
        .{ .start = 4, .end = 8, .text = "right" },
    };
    const selection = try selectNonOverlapping(arena.allocator(), &list);
    const result = try selection.apply(arena.allocator(), "aaaabbbbcccc\n");

    try std.testing.expectEqualStrings("leftrightcccc\n", result);
    try std.testing.expectEqual(@as(usize, 2), selection.accepted.len);
    try std.testing.expectEqual(@as(usize, 0), selection.rejected.len);
}

test "edits: two insertions at the same position keep the first input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{
        .{ .start = 1, .end = 1, .text = "first" },
        .{ .start = 1, .end = 1, .text = "second" },
    };
    const selection = try selectNonOverlapping(arena.allocator(), &list);
    const result = try selection.apply(arena.allocator(), "ab\n");

    try std.testing.expectEqualStrings("afirstb\n", result);
    try std.testing.expectEqual(@as(usize, 0), selection.accepted[0].input_index);
    try std.testing.expectEqual(@as(usize, 1), selection.rejected[0].input_index);
    try std.testing.expectEqual(RejectionReason.conflict, selection.rejected[0].reason);
}

test "edits: apply rejects a range outside the source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const list = [_]Edit{.{ .start = 0, .end = 4, .text = "text" }};
    const selection = try selectNonOverlapping(arena.allocator(), &list);

    try std.testing.expectError(error.InvalidEditRange, selection.apply(arena.allocator(), "abc"));
}
