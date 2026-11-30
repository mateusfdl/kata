const std = @import("std");

const embedded_rules = @import("embedded_rules");
const fs = @import("../fs.zig");
const lint = @import("engine");

const language = lint.language;

pub const RuleSet = lint.RuleSet;

pub const Sources = struct {
    user_dir: ?[]const u8 = null,
    project_dir: ?[]const u8 = null,
    skip_embedded: bool = false,
};

pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    sources: Sources,
) !RuleSet {
    var set: RuleSet = .{ .allocator = allocator };
    errdefer set.deinit();

    if (!sources.skip_embedded) try addEmbedded(&set);
    if (sources.user_dir) |dir_path| try addRuleFiles(&set, try fs.rules.collectUserFiles(allocator, io, dir_path));
    if (sources.project_dir) |dir_path| try addRuleFiles(&set, try fs.rules.collectProjectFiles(allocator, io, dir_path));

    return set;
}

fn addEmbedded(set: *RuleSet) !void {
    inline for (std.enums.values(language.Name)) |lang| {
        const field_name = "embedded_" ++ @tagName(lang);
        if (@hasDecl(embedded_rules, field_name)) {
            for (@field(embedded_rules, field_name)) |entry| {
                try set.upsert(lang, .{
                    .id = entry.id,
                    .source = entry.source,
                }, .embedded);
            }
        }
    }
}

fn addRuleFiles(set: *RuleSet, files: []const fs.rules.RuleFile) !void {
    for (files) |file| {
        const id = try set.allocator.dupe(u8, file.id);

        if (file.project) {
            try set.upsertProject(.{
                .id = id,
                .source = file.body,
            }, file.source);

            continue;
        }

        for (file.langs) |lang_name| {
            try set.upsert(lang_name, .{
                .id = id,
                .source = file.body,
            }, file.source);
        }
    }
}

test "load: user_dir ignores non-kata files" {
    const relativeTmpPath = @import("../tests/fs/utils.zig").relativeTmpPath;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "ts");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "ts/local-rule.scm",
        .data = "((identifier) @match)",
    });

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var path_buf: [256]u8 = undefined;
    const rel = try relativeTmpPath(&path_buf, &tmp.sub_path);

    var set = try load(arena.allocator(), std.testing.io, .{
        .skip_embedded = true,
        .user_dir = rel,
    });
    defer set.deinit();

    try std.testing.expectEqual(@as(usize, 0), set.get(.ts).len);
}

test "load: user_dir reads kata files into the right language slot" {
    const relativeTmpPath = @import("../tests/fs/utils.zig").relativeTmpPath;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "ts");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "ts/local-rule.kata",
        .data = "rule local-rule {}",
    });

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var path_buf: [256]u8 = undefined;
    const rel = try relativeTmpPath(&path_buf, &tmp.sub_path);

    var set = try load(arena.allocator(), std.testing.io, .{
        .skip_embedded = true,
        .user_dir = rel,
    });
    defer set.deinit();

    try std.testing.expectEqual(@as(usize, 1), set.get(.ts).len);
    try std.testing.expectEqualStrings("local-rule", set.get(.ts)[0].id);
    try std.testing.expectEqualStrings("rule local-rule {}", set.get(.ts)[0].source);
}

test "load: missing user_dir is silently empty" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var set = try load(arena.allocator(), std.testing.io, .{
        .skip_embedded = true,
        .user_dir = ".zig-cache/tmp/does-not-exist-XYZ",
    });
    defer set.deinit();

    try std.testing.expectEqual(@as(usize, 0), set.get(.ts).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.tsx).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.go).len);
    try std.testing.expectEqual(@as(usize, 0), set.warnings.items.len);
}

test "load: missing project_dir errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const got = load(arena.allocator(), std.testing.io, .{
        .skip_embedded = true,
        .project_dir = ".zig-cache/tmp/does-not-exist-XYZ",
    });
    try std.testing.expectError(error.RulesDirMissing, got);
}

test "load: user_dir overrides embedded without a warning" {
    const relativeTmpPath = @import("../tests/fs/utils.zig").relativeTmpPath;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "ts");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "ts/no-console.kata",
        .data = "rule no-console { override }",
    });

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var path_buf: [256]u8 = undefined;
    const rel = try relativeTmpPath(&path_buf, &tmp.sub_path);

    var set = try load(arena.allocator(), std.testing.io, .{ .user_dir = rel });
    defer set.deinit();

    var found_ts_no_console: usize = 0;
    var override_source: ?[]const u8 = null;
    for (set.get(.ts)) |r| {
        if (std.mem.eql(u8, r.id, "no-console")) {
            found_ts_no_console += 1;
            override_source = r.source;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), found_ts_no_console);
    try std.testing.expectEqualStrings("rule no-console { override }", override_source.?);
    try std.testing.expectEqual(@as(usize, 0), set.warnings.items.len);
}

test "load: project_dir overrides user_dir silently" {
    const relativeTmpPath = @import("../tests/fs/utils.zig").relativeTmpPath;

    var user_tmp = std.testing.tmpDir(.{});
    defer user_tmp.cleanup();
    var project_tmp = std.testing.tmpDir(.{});
    defer project_tmp.cleanup();

    try user_tmp.dir.createDirPath(std.testing.io, "go");
    try user_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "go/no-panic.kata",
        .data = "rule no-panic { user }",
    });
    try project_tmp.dir.createDirPath(std.testing.io, "go");
    try project_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "go/no-panic.kata",
        .data = "rule no-panic { project }",
    });

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var user_buf: [256]u8 = undefined;
    var project_buf: [256]u8 = undefined;
    const user_rel = try relativeTmpPath(&user_buf, &user_tmp.sub_path);
    const project_rel = try relativeTmpPath(&project_buf, &project_tmp.sub_path);

    var set = try load(arena.allocator(), std.testing.io, .{
        .skip_embedded = true,
        .user_dir = user_rel,
        .project_dir = project_rel,
    });
    defer set.deinit();

    try std.testing.expectEqual(@as(usize, 1), set.get(.go).len);
    try std.testing.expectEqualStrings("rule no-panic { project }", set.get(.go)[0].source);
    try std.testing.expectEqual(@as(usize, 0), set.warnings.items.len);
}

test "load: project dir reads kata files into the project slot" {
    const relativeTmpPath = @import("../tests/fs/utils.zig").relativeTmpPath;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "project");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project/isolation.kata",
        .data = "rule isolation {}",
    });

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var path_buf: [256]u8 = undefined;
    const rel = try relativeTmpPath(&path_buf, &tmp.sub_path);

    var set = try load(arena.allocator(), std.testing.io, .{
        .skip_embedded = true,
        .project_dir = rel,
    });
    defer set.deinit();

    try std.testing.expectEqual(@as(usize, 1), set.projectRaws().len);
    try std.testing.expectEqualStrings("isolation", set.projectRaws()[0].id);
    try std.testing.expectEqualStrings("rule isolation {}", set.projectRaws()[0].source);
    try std.testing.expectEqual(lint.Source.project, set.projectRaws()[0].origin);
}

test "load: project dir ignores non-kata files" {
    const relativeTmpPath = @import("../tests/fs/utils.zig").relativeTmpPath;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "project");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project/isolation.scm",
        .data = "((identifier) @match)",
    });

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var path_buf: [256]u8 = undefined;
    const rel = try relativeTmpPath(&path_buf, &tmp.sub_path);

    var set = try load(arena.allocator(), std.testing.io, .{
        .skip_embedded = true,
        .project_dir = rel,
    });
    defer set.deinit();

    try std.testing.expectEqual(@as(usize, 0), set.projectRaws().len);
}

test "load: project tier project rule overrides the user tier" {
    const relativeTmpPath = @import("../tests/fs/utils.zig").relativeTmpPath;

    var user_tmp = std.testing.tmpDir(.{});
    defer user_tmp.cleanup();
    var project_tmp = std.testing.tmpDir(.{});
    defer project_tmp.cleanup();

    try user_tmp.dir.createDirPath(std.testing.io, "project");
    try user_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project/isolation.kata",
        .data = "rule isolation { severity warn }",
    });
    try project_tmp.dir.createDirPath(std.testing.io, "project");
    try project_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project/isolation.kata",
        .data = "rule isolation {}",
    });

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var user_buf: [256]u8 = undefined;
    var project_buf: [256]u8 = undefined;
    const user_rel = try relativeTmpPath(&user_buf, &user_tmp.sub_path);
    const project_rel = try relativeTmpPath(&project_buf, &project_tmp.sub_path);

    var set = try load(arena.allocator(), std.testing.io, .{
        .skip_embedded = true,
        .user_dir = user_rel,
        .project_dir = project_rel,
    });
    defer set.deinit();

    try std.testing.expectEqual(@as(usize, 1), set.projectRaws().len);
    try std.testing.expectEqualStrings("rule isolation {}", set.projectRaws()[0].source);
    try std.testing.expectEqual(@as(usize, 0), set.warnings.items.len);
}
