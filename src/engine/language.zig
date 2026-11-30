const std = @import("std");
const path = @import("path");
const ts = @import("tree_sitter");

const family_mod = @import("family/family.zig");

extern fn tree_sitter_typescript() callconv(.c) *const ts.Language;
extern fn tree_sitter_tsx() callconv(.c) *const ts.Language;
extern fn tree_sitter_go() callconv(.c) *const ts.Language;
extern fn tree_sitter_zig() callconv(.c) *const ts.Language;

const Info = struct {
    canonical: []const u8,
    extension: []const u8,
    grammar: *const fn () callconv(.c) *const ts.Language,
};

const infos: std.EnumArray(Name, Info) = .init(.{
    .ts = .{ .canonical = "ts", .extension = ".ts", .grammar = tree_sitter_typescript },
    .tsx = .{ .canonical = "tsx", .extension = ".tsx", .grammar = tree_sitter_tsx },
    .go = .{ .canonical = "go", .extension = ".go", .grammar = tree_sitter_go },
    .zig = .{ .canonical = "zig", .extension = ".zig", .grammar = tree_sitter_zig },
});

pub const Name = enum {
    ts,
    tsx,
    go,
    zig,

    pub fn toString(self: Name) []const u8 {
        return infos.get(self).canonical;
    }

    pub fn fromString(s: []const u8) ?Name {
        for (std.enums.values(Name)) |n| {
            if (std.mem.eql(u8, s, infos.get(n).canonical)) return n;
        }

        return null;
    }

    pub fn fromExtension(ext_lower: []const u8) ?Name {
        for (std.enums.values(Name)) |n| {
            if (std.mem.eql(u8, ext_lower, infos.get(n).extension)) return n;
        }

        return null;
    }

    pub fn family(self: Name) family_mod.Family {
        return switch (self) {
            .ts, .tsx => .ts_family,
            .go => .go,
            .zig => .zig,
        };
    }
};

pub const max_langs_per_dir: usize = std.enums.values(Name).len;

pub const supported_list = blk: {
    var text: []const u8 = "";
    const names = std.enums.values(Name);

    for (names, 0..) |n, i| {
        if (i > 0) text = text ++ (if (i == names.len - 1) ", or " else ", ");

        text = text ++ infos.get(n).canonical;
    }

    break :blk text;
};

pub const pipe_list = blk: {
    var text: []const u8 = "";

    for (std.enums.values(Name), 0..) |n, i| {
        if (i > 0) text = text ++ "|";

        text = text ++ infos.get(n).canonical;
    }

    break :blk text;
};

pub fn parseDirName(name: []const u8, out: []Name) ![]Name {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, name, '+');

    while (it.next()) |token| {
        if (n >= out.len) return error.InvalidRule;

        out[n] = Name.fromString(token) orelse return error.InvalidRule;

        n += 1;
    }

    return out[0..n];
}

pub fn grammar(name: Name) *const ts.Language {
    return infos.get(name).grammar();
}

pub const Resolution = union(enum) {
    ok: Name,
    missing,
    unknown_extension: []const u8,
    unsupported_language: []const u8,
};

pub fn resolve(lang_flag: []const u8, filename: []const u8) Resolution {
    if (lang_flag.len > 0) {
        if (Name.fromString(lang_flag)) |n| return .{ .ok = n };
        return .{ .unsupported_language = lang_flag };
    }

    if (filename.len == 0) return .missing;

    return resolveFromFilename(filename);
}

fn resolveFromFilename(filename: []const u8) Resolution {
    const ext = path.fileExtension(filename);
    if (ext.len == 0) return .{ .unknown_extension = ext };

    var buf: [8]u8 = undefined;
    if (ext.len > buf.len) return .{ .unknown_extension = ext };
    for (ext, 0..) |c, idx| buf[idx] = std.ascii.toLower(c);
    const ext_lower = buf[0..ext.len];

    if (Name.fromExtension(ext_lower)) |n| return .{ .ok = n };

    return .{ .unknown_extension = ext };
}

test "Name.fromString / toString round-trip" {
    try std.testing.expectEqual(@as(?Name, .ts), Name.fromString("ts"));
    try std.testing.expectEqual(@as(?Name, .tsx), Name.fromString("tsx"));
    try std.testing.expectEqual(@as(?Name, .go), Name.fromString("go"));
    try std.testing.expectEqual(@as(?Name, .zig), Name.fromString("zig"));
    try std.testing.expectEqual(@as(?Name, null), Name.fromString("python"));

    try std.testing.expectEqualStrings("ts", Name.toString(.ts));
    try std.testing.expectEqualStrings("tsx", Name.toString(.tsx));
    try std.testing.expectEqualStrings("go", Name.toString(.go));
    try std.testing.expectEqualStrings("zig", Name.toString(.zig));
}

test "grammar resolves distinct pointers per language" {
    const a = grammar(.ts);
    const b = grammar(.ts);
    try std.testing.expect(a == b);

    const c = grammar(.tsx);
    try std.testing.expect(a != c);

    const d = grammar(.go);
    try std.testing.expect(c != d);

    const e = grammar(.zig);
    try std.testing.expect(d != e);
}

test "supported lists name every language" {
    try std.testing.expectEqualStrings("ts, tsx, go, or zig", supported_list);
    try std.testing.expectEqualStrings("ts|tsx|go|zig", pipe_list);
}

test "family collapses ts and tsx into ts_family" {
    try std.testing.expectEqual(family_mod.Family.ts_family, Name.ts.family());
    try std.testing.expectEqual(family_mod.Family.ts_family, Name.tsx.family());
    try std.testing.expectEqual(family_mod.Family.go, Name.go.family());
    try std.testing.expectEqual(family_mod.Family.zig, Name.zig.family());
}

test "Name.fromExtension resolves zig" {
    try std.testing.expectEqual(@as(?Name, .zig), Name.fromExtension(".zig"));
}
