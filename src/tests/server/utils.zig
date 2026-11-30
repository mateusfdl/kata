const std = @import("std");

const lint = @import("engine");
const context_cache = @import("../../server/context_cache.zig");
const linting = @import("../../server/linting.zig");
const sources = @import("../../sources.zig");
const test_fixture = @import("../../test_fixture.zig");

pub fn newFixture(gpa: std.mem.Allocator) !*test_fixture.Fixture {
    return test_fixture.Fixture.init(gpa, &.{ .ts, .tsx }, "no-as-any", test_fixture.no_as_any_rule);
}

pub fn context(f: *test_fixture.Fixture) linting.Context {
    return .{ .policy = .{ .engine = &f.engine }, .io = std.testing.io };
}

pub fn indexedContext(project: *lint.Project) linting.Context {
    return .{
        .policy = .{ .engine = project.engine, .resolved = .{ .project_rules = project.rules } },
        .io = std.testing.io,
        .project = project,
    };
}

pub fn contextWarningOnExistingErrors(f: *test_fixture.Fixture) linting.Context {
    return .{ .policy = .{ .engine = &f.engine, .resolved = .{ .warn_on_existing_errors = true } }, .io = std.testing.io };
}

pub const ProjectHarness = struct {
    project: *test_fixture.TmpProject,
    resolver: sources.context.Resolver,
    cache: context_cache.Cache,

    pub fn init() !*ProjectHarness {
        const gpa = std.testing.allocator;
        const self = try gpa.create(ProjectHarness);
        errdefer gpa.destroy(self);
        self.* = .{
            .project = try test_fixture.TmpProject.init(),
            .resolver = test_fixture.resolver(null, null),
            .cache = undefined,
        };
        self.cache = context_cache.Cache.init(gpa, &self.resolver);
        return self;
    }

    pub fn deinit(self: *ProjectHarness) void {
        const gpa = std.testing.allocator;
        self.cache.deinit();
        self.project.deinit();
        gpa.destroy(self);
    }
};

pub fn addResolvedCallRule(f: *test_fixture.Fixture) !void {
    const resolved_call_rule =
        \\rule resolved-call {
        \\  kind project
        \\  match call @call
        \\  where {
        \\    exists typedDecl @decl {
        \\      where {
        \\        field(@decl, path) == field(@call, path)
        \\        field(@decl, name) == field(@call, receiver)
        \\        exists class @class {
        \\          where {
        \\            field(@class, name) == field(@decl, type)
        \\          }
        \\        }
        \\      }
        \\    }
        \\  }
        \\  emit @call { message "resolved call" }
        \\}
    ;
    try f.rule_set.upsertProject(.{ .id = "resolved-call", .source = resolved_call_rule }, .project);
}

pub fn repositoryProject(allocator: std.mem.Allocator, engine: *lint.Engine) !lint.Project {
    return lint.Project.init(allocator, engine, &.{.{
        .id = "repository-isolation",
        .kind = .{ .restricted_callers = .{ .callee_suffix = "Repository", .caller_suffix = "Repository" } },
    }});
}
