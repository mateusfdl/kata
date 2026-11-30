const fact_rule = @import("../../engine/fact_rule.zig");

pub fn rootField(field: fact_rule.Field) fact_rule.Operand {
    return .{ .field = .{ .capture = 0, .field = field } };
}

pub fn scalar(op: fact_rule.Op, args: []const fact_rule.Operand) fact_rule.Predicate {
    return .{ .scalar = .{ .op = op, .args = args } };
}

pub const repository_isolation: fact_rule.CompiledFactRule = .{
    .id = "repository-isolation",
    .fact = .call,
    .predicates = &.{
        scalar(.ends_with, &.{ .{ .helper = .{ .id = .receiver_type, .capture = 0 } }, .{ .literal = "Repository" } }),
        scalar(.not_ends_with, &.{ rootField(.container), .{ .literal = "Repository" } }),
    },
    .message = &.{
        .{ .literal = "call to " },
        .{ .operand = .{ .helper = .{ .id = .receiver_type, .capture = 0 } } },
        .{ .literal = "." },
        .{ .operand = rootField(.method) },
        .{ .literal = " is restricted to repository callers" },
    },
};

pub const domain_no_infra: fact_rule.CompiledFactRule = .{
    .id = "domain-no-infra",
    .fact = .import,
    .predicates = &.{
        scalar(.glob, &.{ rootField(.path), .{ .literal = "src/domain/**" } }),
        scalar(.glob, &.{ .{ .helper = .{ .id = .resolved_import_source, .capture = 0 } }, .{ .literal = "src/infra/**" } }),
    },
    .message = &.{
        .{ .literal = "import \"" },
        .{ .operand = rootField(.source) },
        .{ .literal = "\" is denied from the domain layer" },
    },
};
