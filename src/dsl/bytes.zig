const std = @import("std");
pub const call_matches = "matches";
pub const call_glob = "glob";
pub const call_any_of = "anyOf";
pub const call_none_of = "noneOf";
pub const call_starts_with = "startsWith";
pub const call_ends_with = "endsWith";
pub const call_contains = "contains";
pub const call_text = "text";
pub const call_capture = "capture";
pub const call_field = "field";

pub const LexemeByte = enum(u8) {
    space = ' ',
    tab = '\t',
    carriage_return = '\r',
    line_feed = '\n',
    double_quote = '"',
    backslash = '\\',
    underscore = '_',
    dash = '-',
    lowercase_n = 'n',
    lowercase_r = 'r',
    lowercase_t = 't',
    equal_sign = '=',
    ampersand = '&',
    pipe = '|',
};

pub fn isSymbol(c: u8) bool {
    if (std.ascii.isAlphanumeric(c)) return true;
    return switch (c) {
        @intFromEnum(LexemeByte.underscore), @intFromEnum(LexemeByte.dash) => true,
        else => false,
    };
}

pub fn isWhitespace(c: u8) bool {
    return switch (c) {
        @intFromEnum(LexemeByte.space),
        @intFromEnum(LexemeByte.tab),
        @intFromEnum(LexemeByte.line_feed),
        @intFromEnum(LexemeByte.carriage_return),
        => true,
        else => false,
    };
}

pub fn isLineBreak(c: u8) bool {
    return switch (c) {
        @intFromEnum(LexemeByte.line_feed), @intFromEnum(LexemeByte.carriage_return) => true,
        else => false,
    };
}

pub fn isValidEscape(c: u8) bool {
    return decodedEscape(c) != null;
}

pub fn decodedEscape(c: u8) ?u8 {
    return switch (c) {
        @intFromEnum(LexemeByte.backslash) => @intFromEnum(LexemeByte.backslash),
        @intFromEnum(LexemeByte.double_quote) => @intFromEnum(LexemeByte.double_quote),
        @intFromEnum(LexemeByte.lowercase_n) => @intFromEnum(LexemeByte.line_feed),
        @intFromEnum(LexemeByte.lowercase_r) => @intFromEnum(LexemeByte.carriage_return),
        @intFromEnum(LexemeByte.lowercase_t) => @intFromEnum(LexemeByte.tab),
        else => null,
    };
}

pub fn isLexemeByte(c: u8, expected: LexemeByte) bool {
    return c == @intFromEnum(expected);
}

pub const MessageToken = union(enum) {
    literal: []const u8,
    placeholder: []const u8,
};

pub fn scanMessage(
    arena: std.mem.Allocator,
    message: []const u8,
) error{ OutOfMemory, InvalidPlaceholder }!?[]const MessageToken {
    if (std.mem.indexOfAny(u8, message, "{}") == null) return null;

    var tokens: std.ArrayList(MessageToken) = .empty;
    var literal: std.ArrayList(u8) = .empty;
    var i: usize = 0;

    while (i < message.len) {
        const c = message[i];
        if (c == '{') {
            if (i + 1 < message.len and message[i + 1] == '{') {
                try literal.append(arena, '{');
                i += 2;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, message, i + 1, '}') orelse
                return error.InvalidPlaceholder;
            if (literal.items.len > 0)
                try tokens.append(arena, .{ .literal = try literal.toOwnedSlice(arena) });
            try tokens.append(arena, .{ .placeholder = message[i + 1 .. close] });
            i = close + 1;
            continue;
        }
        if (c == '}') {
            if (i + 1 < message.len and message[i + 1] == '}') {
                try literal.append(arena, '}');
                i += 2;
                continue;
            }
            return error.InvalidPlaceholder;
        }
        try literal.append(arena, c);
        i += 1;
    }

    if (literal.items.len > 0)
        try tokens.append(arena, .{ .literal = try literal.toOwnedSlice(arena) });

    return try tokens.toOwnedSlice(arena);
}

pub fn dupeAll(arena: std.mem.Allocator, items: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *slot| slot.* = try arena.dupe(u8, item);
    return out;
}

test "scanMessage: no braces returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(null, try scanMessage(arena.allocator(), "hello world"));
}

test "scanMessage: empty string returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(null, try scanMessage(arena.allocator(), ""));
}

test "scanMessage: single placeholder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tokens = (try scanMessage(arena.allocator(), "{field(@x, name)}")).?;
    try std.testing.expectEqual(1, tokens.len);
    try std.testing.expectEqualStrings("field(@x, name)", tokens[0].placeholder);
}

test "scanMessage: literal then placeholder then literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tokens = (try scanMessage(arena.allocator(), "found {lines(@match)} lines")).?;
    try std.testing.expectEqual(3, tokens.len);
    try std.testing.expectEqualStrings("found ", tokens[0].literal);
    try std.testing.expectEqualStrings("lines(@match)", tokens[1].placeholder);
    try std.testing.expectEqualStrings(" lines", tokens[2].literal);
}

test "scanMessage: escaped open brace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tokens = (try scanMessage(arena.allocator(), "use {{braces}}")).?;
    try std.testing.expectEqual(1, tokens.len);
    try std.testing.expectEqualStrings("use {braces}", tokens[0].literal);
}

test "scanMessage: multiple placeholders" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tokens = (try scanMessage(arena.allocator(), "{a} and {b}")).?;
    try std.testing.expectEqual(3, tokens.len);
    try std.testing.expectEqualStrings("a", tokens[0].placeholder);
    try std.testing.expectEqualStrings(" and ", tokens[1].literal);
    try std.testing.expectEqualStrings("b", tokens[2].placeholder);
}

test "scanMessage: bare close brace is invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidPlaceholder, scanMessage(arena.allocator(), "bad } here"));
}

test "scanMessage: unclosed open brace is invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidPlaceholder, scanMessage(arena.allocator(), "bad {here"));
}

test "scanMessage: placeholder only with no surrounding text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tokens = (try scanMessage(arena.allocator(), "{x}")).?;
    try std.testing.expectEqual(1, tokens.len);
    try std.testing.expectEqualStrings("x", tokens[0].placeholder);
}
