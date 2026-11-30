const std = @import("std");

const lint = @import("engine");
const analysis = @import("../../cli/analysis.zig");
const Exit = @import("../../cli/exit.zig").Exit;
const fs = @import("../../fs.zig");
const reports = @import("../../reports.zig");
const test_fixture = @import("../../test_fixture.zig");
const TmpProject = @import("../fs/utils.zig").TmpProject;

const FixRun = struct {
    outcome: Exit,
    contents: []const u8,
    report: []const u8,
    errors: []const u8,

    pub fn deinit(self: FixRun, gpa: std.mem.Allocator) void {
        gpa.free(self.contents);
        gpa.free(self.report);
        gpa.free(self.errors);
    }
};

pub fn runFix(
    gpa: std.mem.Allocator,
    io: std.Io,
    rule_source: []const u8,
    settings: []const lint.rule.RuleSetting,
    policy: lint.Engine.FixPolicy,
) !FixRun {
    const fixture = try test_fixture.Fixture.initWithSettings(gpa, &.{.ts}, "prefer-number-parseint", rule_source, settings);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const n = parseInt(\"5\", 10);\n" });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();

    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try analysis.run(io, gpa, &fixture.engine, .{ .target = project.root, .fixing = .{ .policy = policy, .stderr = &err.writer } }, &reporter);

    const contents = try project.tmp.dir.readFileAlloc(io, "a.ts", gpa, .limited(4096));
    errdefer gpa.free(contents);

    const report = try out.toOwnedSlice();
    errdefer gpa.free(report);

    return .{
        .outcome = outcome,
        .contents = contents,
        .report = report,
        .errors = try err.toOwnedSlice(),
    };
}

pub fn recordCleanVerdict(gpa: std.mem.Allocator, io: std.Io, target: []const u8, cache: fs.clean_file_cache.Handle) !void {
    var lenient = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-debugger", @embedFile("rules/no-debugger.kata"));
    defer lenient.deinit();

    const seeded = try jsonRun(gpa, io, &lenient.engine, .{ .target = target, .cache = cache });
    defer gpa.free(seeded.json);

    try std.testing.expectEqual(Exit.clean, seeded.outcome);
}

pub fn jsonRun(gpa: std.mem.Allocator, io: std.Io, engine: *lint.Engine, opts: analysis.Options) !struct { outcome: Exit, json: []u8 } {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();

    var reporter: reports.Reporter = .{ .json = reports.Json.init(&out.writer) };
    const outcome = try analysis.run(io, gpa, engine, opts, &reporter);

    return .{ .outcome = outcome, .json = try out.toOwnedSlice() };
}
