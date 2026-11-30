const std = @import("std");

/// Match `path` against a glob: `*` and `?` stop at `/`, `**` crosses it
/// a trailing `/` turns the pattern into a directory prefix — "vendor/"
/// matches any path inside a directory that itself matches "vendor"
pub fn match(pattern: []const u8, path: []const u8) bool {
    if (pattern.len == 0) return false;

    if (pattern[pattern.len - 1] == '/') return matchDirPrefix(pattern[0 .. pattern.len - 1], path);

    return core(pattern, path);
}

fn matchDirPrefix(dir_pattern: []const u8, path: []const u8) bool {
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] != '/') continue;
        if (core(dir_pattern, path[0..i])) return true;
    }

    return false;
}

fn core(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return text.len == 0;

    return switch (pattern[0]) {
        '*' => if (pattern.len >= 2 and pattern[1] == '*')
            matchStarStar(pattern[2..], text)
        else
            matchStar(pattern[1..], text),
        '?' => text.len != 0 and text[0] != '/' and core(pattern[1..], text[1..]),
        else => text.len != 0 and text[0] == pattern[0] and core(pattern[1..], text[1..]),
    };
}

fn matchStar(rest: []const u8, text: []const u8) bool {
    var i: usize = 0;
    while (true) {
        if (core(rest, text[i..])) return true;
        if (i == text.len or text[i] == '/') return false;
        i += 1;
    }
}

fn matchStarStar(rest: []const u8, text: []const u8) bool {
    if (rest.len != 0 and rest[0] == '/' and core(rest[1..], text)) return true;

    var i: usize = 0;

    while (true) {
        if (core(rest, text[i..])) return true;
        if (i == text.len) return false;

        i += 1;
    }
}

test "glob: literal path matches exactly" {
    try std.testing.expect(match("foo.go", "foo.go"));
    try std.testing.expect(!match("foo.go", "foo.gox"));
    try std.testing.expect(!match("foo.go", "bar.go"));
}

test "glob: single star is segment-bounded" {
    try std.testing.expect(match("*.go", "a.go"));
    try std.testing.expect(match("*_test.go", "foo_test.go"));
    try std.testing.expect(!match("*.go", "src/a.go"));
    try std.testing.expect(!match("*_test.go", "pkg/foo_test.go"));
}

test "glob: star matches empty run" {
    try std.testing.expect(match("foo*.go", "foo.go"));
    try std.testing.expect(match("*foo.go", "foo.go"));
}

test "glob: question mark matches one non-slash char" {
    try std.testing.expect(match("a?c.go", "abc.go"));
    try std.testing.expect(!match("a?c.go", "ac.go"));
    try std.testing.expect(!match("a?c", "a/c"));
}

test "glob: double star spans segments" {
    try std.testing.expect(match("**/vendor", "vendor"));
    try std.testing.expect(match("**/vendor", "a/b/vendor"));
    try std.testing.expect(match("**/*_test.go", "foo_test.go"));
    try std.testing.expect(match("**/*_test.go", "a/b/foo_test.go"));
    try std.testing.expect(match("src/**/foo.go", "src/a/b/foo.go"));
    try std.testing.expect(match("src/**/foo.go", "src/foo.go"));
}

test "glob: trailing slash is a directory prefix" {
    try std.testing.expect(match("vendor/", "vendor/x.go"));
    try std.testing.expect(match("vendor/", "vendor/a/b.go"));
    try std.testing.expect(!match("vendor/", "vendor"));
    try std.testing.expect(!match("vendor/", "src/vendor/x.go"));
    try std.testing.expect(!match("vendor/", "vendored/x.go"));
}

test "glob: double-star directory prefix matches any depth" {
    try std.testing.expect(match("**/vendor/", "vendor/x.go"));
    try std.testing.expect(match("**/vendor/", "a/vendor/b.go"));
    try std.testing.expect(!match("**/vendor/", "a/vendored/b.go"));
}

test "glob: empty pattern never matches" {
    try std.testing.expect(!match("", "foo.go"));
    try std.testing.expect(!match("", ""));
}
