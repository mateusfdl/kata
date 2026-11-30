const std = @import("std");

const query = @import("query.zig");
const sorted_slice = @import("shared").sorted_slice;

const SortedKinds = sorted_slice.Type(u16, lessThan);

pub const Error = error{EmptyRootKinds} || std.mem.Allocator.Error;

pub fn derive(allocator: std.mem.Allocator, pattern: *const query.Pattern) Error![]const u16 {
    var kinds: std.ArrayList(u16) = .empty;
    errdefer kinds.deinit(allocator);

    try collect(allocator, &kinds, pattern.kind);
    if (kinds.items.len == 0) return error.EmptyRootKinds;

    const unique = SortedKinds.sortUnique(kinds.items);
    kinds.items.len = unique.len;
    return kinds.toOwnedSlice(allocator);
}

fn collect(allocator: std.mem.Allocator, kinds: *std.ArrayList(u16), kind: query.Kind) std.mem.Allocator.Error!void {
    switch (kind) {
        .symbol, .anonymous => |id| try kinds.append(allocator, id),
        .symbols => |ids| try kinds.appendSlice(allocator, ids),
        .alternation => |branches| for (branches) |branch| {
            try collect(allocator, kinds, branch.kind);
        },
    }
}

fn lessThan(a: u16, b: u16) bool {
    return a < b;
}

test "rootKinds resolves a concrete symbol to a singleton" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const kinds = try derive(arena.allocator(), &.{ .kind = .{ .symbol = 42 } });
    try std.testing.expectEqualSlices(u16, &.{42}, kinds);
}

test "rootKinds resolves an anonymous token to a singleton" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const kinds = try derive(arena.allocator(), &.{ .kind = .{ .anonymous = 200 } });
    try std.testing.expectEqualSlices(u16, &.{200}, kinds);
}

test "rootKinds passes a supertype set through sorted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const kinds = try derive(arena.allocator(), &.{ .kind = .{ .symbols = &.{ 3, 7, 11 } } });
    try std.testing.expectEqualSlices(u16, &.{ 3, 7, 11 }, kinds);
}

test "rootKinds unions alternation branches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const kinds = try derive(arena.allocator(), &.{ .kind = .{ .alternation = &.{
        .{ .kind = .{ .symbol = 9 } },
        .{ .kind = .{ .symbol = 4 } },
    } } });
    try std.testing.expectEqualSlices(u16, &.{ 4, 9 }, kinds);
}

test "rootKinds flattens nested alternations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const kinds = try derive(arena.allocator(), &.{ .kind = .{ .alternation = &.{
        .{ .kind = .{ .symbol = 15 } },
        .{ .kind = .{ .alternation = &.{
            .{ .kind = .{ .symbols = &.{ 2, 8 } } },
            .{ .kind = .{ .anonymous = 190 } },
        } } },
    } } });
    try std.testing.expectEqualSlices(u16, &.{ 2, 8, 15, 190 }, kinds);
}

test "rootKinds dedups kinds shared across branches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const kinds = try derive(arena.allocator(), &.{ .kind = .{ .alternation = &.{
        .{ .kind = .{ .symbols = &.{ 5, 6 } } },
        .{ .kind = .{ .symbol = 6 } },
        .{ .kind = .{ .symbol = 5 } },
    } } });
    try std.testing.expectEqualSlices(u16, &.{ 5, 6 }, kinds);
}

test "rootKinds fails on an empty alternation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.EmptyRootKinds,
        derive(arena.allocator(), &.{ .kind = .{ .alternation = &.{} } }),
    );
}

test "root kind set derives and sorts concrete kinds" {
    const pattern: query.Pattern = .{ .kind = .{ .symbols = &.{ 9, 2, 5 } } };

    const kinds = try derive(std.testing.allocator, &pattern);
    defer std.testing.allocator.free(kinds);

    try std.testing.expectEqualSlices(u16, &.{ 2, 5, 9 }, kinds);
}

test "root kind set flattens alternations and removes duplicates" {
    const pattern: query.Pattern = .{ .kind = .{ .alternation = &.{
        .{ .kind = .{ .symbol = 8 } },
        .{ .kind = .{ .alternation = &.{
            .{ .kind = .{ .anonymous = 3 } },
            .{ .kind = .{ .symbols = &.{ 8, 5 } } },
        } } },
    } } };

    const kinds = try derive(std.testing.allocator, &pattern);
    defer std.testing.allocator.free(kinds);

    try std.testing.expectEqualSlices(u16, &.{ 3, 5, 8 }, kinds);
}

test "root kind set rejects an empty alternation" {
    const pattern: query.Pattern = .{ .kind = .{ .alternation = &.{} } };

    try std.testing.expectError(
        error.EmptyRootKinds,
        derive(std.testing.allocator, &pattern),
    );
}
