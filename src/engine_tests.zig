pub const baseline = @import("tests/engine/baseline.zig");
pub const baseline_matches = @import("tests/engine/baseline_matches.zig");
pub const caps = @import("tests/engine/caps.zig");
pub const compiler = @import("tests/engine/compiler.zig");
pub const convert = @import("tests/engine/convert.zig");
pub const dispatch = @import("tests/engine/dispatch.zig");
pub const expressions = @import("tests/engine/expressions.zig");
pub const fact_rules = @import("tests/engine/fact_rules.zig");
pub const fingerprint = @import("tests/engine/fingerprint.zig");
pub const matcher = @import("tests/engine/matcher.zig");
pub const metrics = @import("tests/engine/metrics.zig");
pub const node_kinds = @import("tests/engine/node_kinds.zig");
pub const project = @import("tests/engine/project.zig");
pub const query = @import("tests/engine/query.zig");

test {
    const std = @import("std");
    std.testing.refAllDecls(@import("engine/root.zig"));
}
