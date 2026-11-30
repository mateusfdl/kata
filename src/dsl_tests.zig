pub const matchers = @import("tests/dsl/matchers.zig");
pub const utils = @import("tests/dsl/utils.zig");

test {
    const std = @import("std");
    std.testing.refAllDecls(@import("dsl/dsl.zig"));
    _ = @import("dsl/bytes.zig");
    _ = @import("dsl/compile_e2e_test.zig");
    _ = @import("dsl/fact_compile.zig");
    _ = @import("dsl/lower.zig");
    _ = @import("dsl/tokenizer.zig");
}
