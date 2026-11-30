const std = @import("std");

pub const Verdict = enum { ignored, included };

pub const default_patterns =
    ".git/\n" ++
    "node_modules/\n" ++
    "vendor/\n" ++
    "dist/\n" ++
    "build/\n" ++
    "out/\n" ++
    "coverage/\n" ++
    "*.min.js\n" ++
    "*.min.css\n";

pub const Rules = struct {
    patterns: []const Pattern,

    pub fn parse(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Rules {
        var patterns: std.ArrayList(Pattern) = .empty;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const pattern = try Pattern.parse(arena, line) orelse continue;
            try patterns.append(arena, pattern);
        }

        return .{ .patterns = try patterns.toOwnedSlice(arena) };
    }

    pub fn match(rules: Rules, path: []const u8, is_dir: bool) ?Verdict {
        var patterns = std.mem.reverseIterator(rules.patterns);
        while (patterns.next()) |pattern| {
            if (pattern.matches(path, is_dir)) {
                return if (pattern.negated) .included else .ignored;
            }
        }

        return null;
    }
};

pub const Pattern = struct {
    negated: bool,
    dir_only: bool,
    anchored: bool,
    segments: []const []const u8,

    pub fn parse(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?Pattern {
        var rest = trimTrailingSpaces(std.mem.trimEnd(u8, line, "\r"));
        if (rest.len == 0 or rest[0] == '#') return null;

        var negated = false;
        if (rest[0] == '!') {
            negated = true;
            rest = rest[1..];
        }

        var dir_only = false;
        if (rest.len > 0 and rest[rest.len - 1] == '/') {
            dir_only = true;
            rest = std.mem.trimEnd(u8, rest, "/");
        }

        const anchored = std.mem.indexOfScalar(u8, rest, '/') != null;
        rest = std.mem.trimStart(u8, rest, "/");
        if (rest.len == 0) return null;

        var segments: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, rest, '/');
        while (parts.next()) |part| {
            try segments.append(arena, try arena.dupe(u8, part));
        }

        return .{
            .negated = negated,
            .dir_only = dir_only,
            .anchored = anchored,
            .segments = try segments.toOwnedSlice(arena),
        };
    }

    pub fn matches(pattern: Pattern, rel_path: []const u8, is_dir: bool) bool {
        if (pattern.dir_only and !is_dir) return false;
        if (!pattern.anchored) return matchSegment(pattern.segments[0], basename(rel_path));

        return matchPath(pattern.segments, rel_path);
    }
};

fn basename(rel_path: []const u8) []const u8 {
    const idx = std.mem.lastIndexOfScalar(u8, rel_path, '/') orelse return rel_path;

    return rel_path[idx + 1 ..];
}

fn matchPath(segments: []const []const u8, path: []const u8) bool {
    if (segments.len == 0) return path.len == 0;

    const segment = segments[0];
    if (std.mem.eql(u8, segment, "**")) {
        if (segments.len == 1) return path.len > 0;

        var rest = path;
        while (true) {
            if (matchPath(segments[1..], rest)) return true;
            const idx = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
            rest = rest[idx + 1 ..];
        }
    }

    if (path.len == 0) return false;
    const end = std.mem.indexOfScalar(u8, path, '/') orelse path.len;
    if (!matchSegment(segment, path[0..end])) return false;
    if (end == path.len) return segments.len == 1;

    return matchPath(segments[1..], path[end + 1 ..]);
}

fn matchSegment(pattern: []const u8, name: []const u8) bool {
    if (pattern.len == 0) return name.len == 0;

    switch (pattern[0]) {
        '*' => {
            var i: usize = 0;
            while (i <= name.len) : (i += 1) {
                if (matchSegment(pattern[1..], name[i..])) return true;
            }

            return false;
        },
        '?' => {
            if (name.len == 0) return false;

            return matchSegment(pattern[1..], name[1..]);
        },
        '[' => {
            if (name.len == 0) return false;
            if (matchClass(pattern, name[0])) |class| {
                if (!class.matched) return false;

                return matchSegment(pattern[class.len..], name[1..]);
            }
            if (name[0] != '[') return false;

            return matchSegment(pattern[1..], name[1..]);
        },
        '\\' => {
            if (name.len == 0) return false;
            if (pattern.len == 1) return name.len == 1 and name[0] == '\\';
            if (name[0] != pattern[1]) return false;

            return matchSegment(pattern[2..], name[1..]);
        },
        else => {
            if (name.len == 0 or name[0] != pattern[0]) return false;

            return matchSegment(pattern[1..], name[1..]);
        },
    }
}

const Class = struct {
    len: usize,
    matched: bool,
};

fn matchClass(pattern: []const u8, ch: u8) ?Class {
    var i: usize = 1;
    var negate = false;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) {
        negate = true;
        i += 1;
    }

    var matched = false;
    var first = true;
    while (i < pattern.len) {
        if (pattern[i] == ']' and !first) {
            return .{ .len = i + 1, .matched = matched != negate };
        }
        first = false;
        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
            if (ch >= pattern[i] and ch <= pattern[i + 2]) matched = true;
            i += 3;
        } else {
            if (pattern[i] == ch) matched = true;
            i += 1;
        }
    }

    return null;
}

fn trimTrailingSpaces(line: []const u8) []const u8 {
    var end = line.len;
    while (end > 0 and line[end - 1] == ' ') {
        if (end > 1 and line[end - 2] == '\\') break;
        end -= 1;
    }

    return line[0..end];
}

test "gitignore: parse returns null for blank lines and comments" {
    const expectNoPattern = @import("git-test-matchers").expectNoPattern;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectNoPattern(a, "");
    try expectNoPattern(a, "   ");
    try expectNoPattern(a, "# build artifacts");
    try expectNoPattern(a, "#");
    try expectNoPattern(a, "# comment\r");
}

test "gitignore: parse returns null for empty remainders" {
    const expectNoPattern = @import("git-test-matchers").expectNoPattern;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectNoPattern(a, "!");
    try expectNoPattern(a, "/");
    try expectNoPattern(a, "!/");
    try expectNoPattern(a, "//");
}

test "gitignore: parse strips carriage returns and unescaped trailing spaces" {
    const expectPattern = @import("git-test-matchers").expectPattern;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectPattern(a, "foo  ", .{ .segments = &.{"foo"} });
    try expectPattern(a, "foo\r", .{ .segments = &.{"foo"} });
    try expectPattern(a, "foo\\ ", .{ .segments = &.{"foo\\ "} });
    try expectPattern(a, "foo\\  ", .{ .segments = &.{"foo\\ "} });
}

test "gitignore: parse keeps escaped leading bang and hash as literals" {
    const expectPattern = @import("git-test-matchers").expectPattern;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectPattern(a, "\\!literal", .{ .segments = &.{"\\!literal"} });
    try expectPattern(a, "\\#literal", .{ .segments = &.{"\\#literal"} });
}

test "gitignore: parse negation and dir-only flags" {
    const expectPattern = @import("git-test-matchers").expectPattern;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectPattern(a, "!keep.ts", .{ .negated = true, .segments = &.{"keep.ts"} });
    try expectPattern(a, "dist/", .{ .dir_only = true, .segments = &.{"dist"} });
    try expectPattern(a, "!dist/", .{ .negated = true, .dir_only = true, .segments = &.{"dist"} });
}

test "gitignore: parse anchoring from any non-trailing slash" {
    const expectPattern = @import("git-test-matchers").expectPattern;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectPattern(a, "/build", .{ .anchored = true, .segments = &.{"build"} });
    try expectPattern(a, "a/b", .{ .anchored = true, .segments = &.{ "a", "b" } });
    try expectPattern(a, "a/b/", .{ .anchored = true, .dir_only = true, .segments = &.{ "a", "b" } });
    try expectPattern(a, "/foo/", .{ .anchored = true, .dir_only = true, .segments = &.{"foo"} });
    try expectPattern(a, "build", .{ .segments = &.{"build"} });
}

test "gitignore: unanchored patterns match the basename at any depth" {
    const expectMatches = @import("git-test-matchers").expectMatches;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectMatches(a, "*.min.js", "x.min.js", false, true);
    try expectMatches(a, "*.min.js", "a/b/x.min.js", false, true);
    try expectMatches(a, "*.min.js", "x.min.jsx", false, false);
    try expectMatches(a, "a?c", "a/c", false, false);
    try expectMatches(a, "a?c", "d/abc", false, true);
}

test "gitignore: segment matcher star and question do not cross separators" {
    const expectMatches = @import("git-test-matchers").expectMatches;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectMatches(a, "a/*", "a/b", false, true);
    try expectMatches(a, "a/*", "a/b/c", false, false);
    try expectMatches(a, "a/*/c", "a/b/c", false, true);
    try expectMatches(a, "a/*/c", "a/b/d/c", false, false);
    try expectMatches(a, "a/b?", "a/bc", false, true);
    try expectMatches(a, "a/b?", "a/b", false, false);
}

test "gitignore: segment matcher character classes" {
    const expectMatches = @import("git-test-matchers").expectMatches;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectMatches(a, "[a-c]x", "bx", false, true);
    try expectMatches(a, "[a-c]x", "dx", false, false);
    try expectMatches(a, "[!a]x", "bx", false, true);
    try expectMatches(a, "[!a]x", "ax", false, false);
    try expectMatches(a, "[^a]x", "bx", false, true);
    try expectMatches(a, "[0-9x]y", "xy", false, true);
    try expectMatches(a, "[0-9x]y", "5y", false, true);
    try expectMatches(a, "[0-9x]y", "ay", false, false);
    try expectMatches(a, "[a-]z", "az", false, true);
    try expectMatches(a, "[a-]z", "-z", false, true);
    try expectMatches(a, "[]a]x", "]x", false, true);
    try expectMatches(a, "[]a]x", "ax", false, true);
    try expectMatches(a, "[abc", "[abc", false, true);
    try expectMatches(a, "[abc", "aabc", false, false);
}

test "gitignore: segment matcher backslash escapes" {
    const expectMatches = @import("git-test-matchers").expectMatches;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectMatches(a, "\\*x", "*x", false, true);
    try expectMatches(a, "\\*x", "ax", false, false);
    try expectMatches(a, "\\!literal", "!literal", false, true);
    try expectMatches(a, "\\#literal", "#literal", false, true);
    try expectMatches(a, "foo\\ ", "foo ", false, true);
    try expectMatches(a, "foo\\ ", "foo", false, false);
}

test "gitignore: double-star spans directories" {
    const expectMatches = @import("git-test-matchers").expectMatches;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectMatches(a, "**/foo", "foo", false, true);
    try expectMatches(a, "**/foo", "x/y/foo", false, true);
    try expectMatches(a, "**/foo", "x/y/food", false, false);
    try expectMatches(a, "a/**", "a", true, false);
    try expectMatches(a, "a/**", "a/b", false, true);
    try expectMatches(a, "a/**", "a/b/c", false, true);
    try expectMatches(a, "a/**/b", "a/b", false, true);
    try expectMatches(a, "a/**/b", "a/x/y/b", false, true);
    try expectMatches(a, "a/**/b", "a/x/y/c", false, false);
}

test "gitignore: dir-only patterns require a directory" {
    const expectMatches = @import("git-test-matchers").expectMatches;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectMatches(a, "build/", "build", true, true);
    try expectMatches(a, "build/", "build", false, false);
    try expectMatches(a, "build/", "a/build", true, true);
    try expectMatches(a, "**/build/", "a/build", true, true);
    try expectMatches(a, "**/build/", "a/build", false, false);
}

test "gitignore: built-in rules distinguish directories and filenames" {
    const expectVerdict = @import("git-test-matchers").expectVerdict;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rules = try Rules.parse(arena.allocator(), default_patterns);

    try expectVerdict(rules, "node_modules", true, .ignored);
    try expectVerdict(rules, ".git", true, .ignored);
    try expectVerdict(rules, "a/.git", true, .ignored);
    try expectVerdict(rules, "a/x.min.js", false, .ignored);
    try expectVerdict(rules, "vendor", false, null);
    try expectVerdict(rules, "src/a.ts", false, null);
}

test "gitignore: scope parse drops comments and blank lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const scope = try Rules.parse(arena.allocator(), "# header\n\nnode_modules/\r\n\ndist/\n");
    try std.testing.expectEqual(@as(usize, 2), scope.patterns.len);
}

test "gitignore: scope last matching pattern wins" {
    const expectVerdict = @import("git-test-matchers").expectVerdict;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const scope = try Rules.parse(arena.allocator(), "logs/*.log\n!logs/keep.log\n");
    try expectVerdict(scope, "logs/a.log", false, .ignored);
    try expectVerdict(scope, "logs/keep.log", false, .included);
    try expectVerdict(scope, "logs/x.txt", false, null);
}

test "gitignore: scope negation before exclusion loses" {
    const expectVerdict = @import("git-test-matchers").expectVerdict;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const scope = try Rules.parse(arena.allocator(), "!keep.log\nkeep*\n");
    try expectVerdict(scope, "keep.log", false, .ignored);
}

test "gitignore: scope dir-only patterns skip files" {
    const expectVerdict = @import("git-test-matchers").expectVerdict;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const scope = try Rules.parse(arena.allocator(), "build/\n");
    try expectVerdict(scope, "build", true, .ignored);
    try expectVerdict(scope, "build", false, null);
    try expectVerdict(scope, "a/build", true, .ignored);
}

test "gitignore: parse double-star segments" {
    const expectPattern = @import("git-test-matchers").expectPattern;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectPattern(a, "**/foo", .{ .anchored = true, .segments = &.{ "**", "foo" } });
    try expectPattern(a, "a/**/b", .{ .anchored = true, .segments = &.{ "a", "**", "b" } });
    try expectPattern(a, "a/**", .{ .anchored = true, .segments = &.{ "a", "**" } });
    try expectPattern(a, "**/build/", .{ .anchored = true, .dir_only = true, .segments = &.{ "**", "build" } });
}
