const std = @import("std");

pub fn normalizeRelative(
    allocator: std.mem.Allocator,
    base: []const u8,
    relative: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    std.debug.assert(relative.len == 0 or relative[0] != '/');

    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(allocator);

    if (!try apply(&stack, allocator, base)) return null;
    if (!try apply(&stack, allocator, relative)) return null;

    const joined = try std.mem.join(allocator, "/", stack.items);
    if (base.len == 0 or base[0] != '/') return joined;
    defer allocator.free(joined);
    return try std.fmt.allocPrint(allocator, "/{s}", .{joined});
}

pub fn resolveRelativeToFile(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    relative: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, file_path, '/')) |separator|
        if (separator == 0) file_path[0..1] else file_path[0..separator]
    else
        "";
    return normalizeRelative(allocator, base, relative);
}

fn apply(
    stack: *std.ArrayList([]const u8),
    allocator: std.mem.Allocator,
    path: []const u8,
) std.mem.Allocator.Error!bool {
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (stack.pop() == null) return false;
            continue;
        }
        try stack.append(allocator, segment);
    }
    return true;
}

test "normalizeRelative applies dot segments with a stack" {
    const normalized = (try normalizeRelative(
        std.testing.allocator,
        "src/domain/orders",
        "../shared/./model",
    )).?;
    defer std.testing.allocator.free(normalized);

    try std.testing.expectEqualStrings("src/domain/shared/model", normalized);
}

test "normalizeRelative rejects a path that escapes its lexical root" {
    try std.testing.expectEqual(
        null,
        try normalizeRelative(std.testing.allocator, "src", "../../outside"),
    );
}

test "resolveRelativeToFile starts at the file parent" {
    const normalized = (try resolveRelativeToFile(
        std.testing.allocator,
        "src/domain/order.ts",
        "../infra/../shared/db",
    )).?;
    defer std.testing.allocator.free(normalized);

    try std.testing.expectEqualStrings("src/shared/db", normalized);
}

test "resolveRelativeToFile supports a file at the root" {
    const normalized = (try resolveRelativeToFile(
        std.testing.allocator,
        "main.ts",
        "./shared/db",
    )).?;
    defer std.testing.allocator.free(normalized);

    try std.testing.expectEqualStrings("shared/db", normalized);
}

test "resolveRelativeToFile preserves an absolute root" {
    const normalized = (try resolveRelativeToFile(
        std.testing.allocator,
        "/repo/src/order.ts",
        "../shared/db",
    )).?;
    defer std.testing.allocator.free(normalized);

    try std.testing.expectEqualStrings("/repo/shared/db", normalized);
}

test "resolveRelativeToFile preserves the root for a root file" {
    const normalized = (try resolveRelativeToFile(
        std.testing.allocator,
        "/main.ts",
        "./shared/db",
    )).?;
    defer std.testing.allocator.free(normalized);

    try std.testing.expectEqualStrings("/shared/db", normalized);
}
