const std = @import("std");

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(@import("cli.zig"));
    std.testing.refAllDecls(@import("fs.zig"));
    std.testing.refAllDecls(@import("reports.zig"));
    std.testing.refAllDecls(@import("server.zig"));
    std.testing.refAllDecls(@import("sources.zig"));
}

comptime {
    _ = @import("engine/engine_e2e_test.zig");
    _ = @import("engine/fact_rule_e2e_test.zig");
    _ = @import("cli/app_e2e_test.zig");
    _ = @import("cli/query_e2e_test.zig");
    _ = @import("cli/test_rules_e2e_test.zig");
    _ = @import("server/daemon_e2e_test.zig");
    _ = @import("sources/context_e2e_test.zig");
    _ = @import("git/ignore_parity_test.zig");
}
