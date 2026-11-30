const std = @import("std");

const dispatch = @import("../../cli/app.zig").dispatch;
const Exit = @import("../../cli/exit.zig").Exit;
const relativeTmpPath = @import("../fs/utils.zig").relativeTmpPath;
const TestEnv = @import("env.zig").TestEnv;

pub const RuleProject = struct {
    tmp: std.testing.TmpDir,
    rules_dir: [:0]const u8,
    cli: TestEnv,

    pub fn init(rule_file: []const u8, rule_source: []const u8, sample_source: []const u8) !RuleProject {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var cli: TestEnv = .init("");
        errdefer cli.deinit();
        const arena = cli.arena.allocator();

        try tmp.dir.createDirPath(io, "rules/ts/tests");
        const rule_path = try std.fmt.allocPrint(arena, "rules/ts/{s}", .{rule_file});
        try tmp.dir.writeFile(io, .{ .sub_path = rule_path, .data = rule_source });
        try tmp.dir.writeFile(io, .{ .sub_path = "rules/ts/tests/sample.ts", .data = sample_source });

        var path_buf: [256]u8 = undefined;
        const root = try relativeTmpPath(&path_buf, &tmp.sub_path);
        const rules_dir = try std.fmt.allocPrintSentinel(arena, "{s}/rules", .{root}, 0);
        return .{ .tmp = tmp, .rules_dir = rules_dir, .cli = cli };
    }

    pub fn deinit(self: *RuleProject) void {
        self.cli.deinit();
        self.tmp.cleanup();
    }

    pub fn expectOutput(self: *RuleProject, comptime format: []const u8) !void {
        const arena = self.cli.arena.allocator();
        const file = try std.fmt.allocPrint(arena, "{s}/ts/tests/sample.ts", .{self.rules_dir});
        const expected = try std.fmt.allocPrint(arena, format, .{ .file = file });
        try std.testing.expectEqualStrings(expected, self.cli.out.written());
    }

    pub fn run(self: *RuleProject) !Exit {
        return dispatch(self.cli.env(), &.{ "test", self.rules_dir });
    }
};
