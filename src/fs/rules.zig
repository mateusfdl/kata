const std = @import("std");

const lint = @import("engine");
const source_files = @import("source.zig");

const language = lint.language;

pub const kata_suffix = ".kata";

pub const project_dir_name = "project";

pub const fixtures_dir_name = "tests";

pub const RuleFile = struct {
    langs: []const language.Name,
    id: []const u8,
    body: []const u8,
    source: lint.Source,
    project: bool = false,
};

pub const FixtureFile = struct {
    lang: language.Name,
    source: []const u8,
    path: []const u8,
};

pub fn createNew(io: std.Io, lang_dir: []const u8, file_path: []const u8, body: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, lang_dir);
    var out = try std.Io.Dir.cwd().createFile(io, file_path, .{ .exclusive = true });
    defer out.close(io);
    try out.writeStreamingAll(io, body);
}

pub fn collectProjectFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
) ![]const RuleFile {
    var root = try openRoot(io, dir_path);
    defer root.close(io);
    return collectRuleFiles(allocator, io, root, .project);
}

pub fn collectUserFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
) ![]const RuleFile {
    var root = openRoot(io, dir_path) catch |err| switch (err) {
        error.RulesDirMissing => return &.{},
        else => return err,
    };
    defer root.close(io);

    return collectRuleFiles(allocator, io, root, .user);
}

pub fn collectFixtureFiles(
    io: std.Io,
    arena: std.mem.Allocator,
    rules_dir: []const u8,
) ![]const FixtureFile {
    var root = try openRoot(io, rules_dir);
    defer root.close(io);

    var fixtures: std.ArrayList(FixtureFile) = .empty;
    var languages = root.iterate();
    while (try languages.next(io)) |lang_dir| {
        if (lang_dir.kind != .directory) continue;

        var dir = try root.openDir(io, lang_dir.name, .{});
        defer dir.close(io);

        var tests = dir.openDir(io, fixtures_dir_name, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer tests.close(io);

        const tests_path = try std.mem.join(arena, "/", &.{ rules_dir, lang_dir.name, fixtures_dir_name });
        var entries = tests.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const lang = source_files.languageOf(entry.name) orelse continue;

            try fixtures.append(arena, .{
                .lang = lang,
                .path = try std.fs.path.join(arena, &.{ tests_path, entry.name }),
                .source = try tests.readFileAlloc(io, entry.name, arena, .limited(source_files.max_file_bytes)),
            });
        }
    }

    return fixtures.toOwnedSlice(arena);
}

fn collectRuleFiles(
    arena: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    source: lint.Source,
) ![]const RuleFile {
    var files: std.ArrayList(RuleFile) = .empty;
    var directories = root.iterate();
    while (try directories.next(io)) |entry| {
        if (entry.kind != .directory) continue;

        const project = std.mem.eql(u8, entry.name, project_dir_name);
        var names: [language.max_langs_per_dir]language.Name = undefined;
        const langs: []const language.Name = if (project)
            &.{}
        else
            try arena.dupe(language.Name, try language.parseDirName(entry.name, &names));

        var dir = try root.openDir(io, entry.name, .{ .iterate = true });
        defer dir.close(io);

        var entries = dir.iterate();
        while (try entries.next(io)) |rule| {
            if (rule.kind != .file) continue;
            const id = ruleId(rule.name) orelse continue;
            if (id.len == 0) return error.InvalidRule;

            try files.append(arena, .{
                .langs = langs,
                .project = project,
                .id = try arena.dupe(u8, id),
                .body = try dir.readFileAlloc(io, rule.name, arena, .unlimited),
                .source = source,
            });
        }
    }

    return files.toOwnedSlice(arena);
}

fn openRoot(io: std.Io, dir_path: []const u8) !std.Io.Dir {
    const cwd = std.Io.Dir.cwd();
    return cwd.openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => error.RulesDirMissing,
        error.NotDir => error.RulesDirNotADirectory,
        else => err,
    };
}

pub fn ruleId(name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, kata_suffix)) return null;
    return name[0 .. name.len - kata_suffix.len];
}

pub fn isFixturePath(io: std.Io, path: []const u8) !bool {
    const tests_dir = std.fs.path.dirname(path) orelse return false;
    if (!std.mem.eql(u8, std.fs.path.basename(tests_dir), fixtures_dir_name)) return false;
    const lang_dir = std.fs.path.dirname(tests_dir) orelse return false;

    return languageDirHasRules(io, lang_dir);
}

fn languageDirHasRules(io: std.Io, dir_path: []const u8) !bool {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return false,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (ruleId(entry.name) != null) return true;
    }

    return false;
}

test "rules: isFixturePath flags a tests file beside a kata rule" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "ts+tsx/tests");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "ts+tsx/no-nested-ternary.kata", .data = "rule no-nested-ternary {}\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "ts+tsx/tests/no-nested-ternary.ts", .data = "const x = 1;\n" });

    const path = try project.path("ts+tsx/tests/no-nested-ternary.ts");

    try std.testing.expect(try isFixturePath(io, path));
}

test "rules: isFixturePath ignores a tests file without a sibling kata rule" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "src/tests");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "src/tests/user.ts", .data = "const x = 1;\n" });

    const path = try project.path("src/tests/user.ts");

    try std.testing.expect(!try isFixturePath(io, path));
}

test "rules: isFixturePath ignores files outside a tests directory" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "ts+tsx");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "ts+tsx/no-nested-ternary.kata", .data = "rule no-nested-ternary {}\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "ts+tsx/plain.ts", .data = "const x = 1;\n" });

    const path = try project.path("ts+tsx/plain.ts");

    try std.testing.expect(!try isFixturePath(io, path));
}
