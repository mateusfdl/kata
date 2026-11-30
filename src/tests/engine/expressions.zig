const std = @import("std");
const expr = @import("../../engine/expr.zig");
const query = @import("../../engine/query.zig");

pub const FakeResolver = struct {
    pub fn captureId(_: FakeResolver, name: []const u8) ?query.CaptureId {
        if (std.mem.eql(u8, name, "fn")) return 0;
        if (std.mem.eql(u8, name, "cls")) return 1;
        return null;
    }
};

pub const FakeMeasures = struct {
    complexity: u32 = 0,
    nesting: u32 = 0,
    length: u32 = 0,
    text: ?u32 = null,
    params: u32 = 0,
    args: u32 = 0,
    position: u32 = 0,
    siblings: u32 = 0,
    missing_capture: ?query.CaptureId = null,

    pub const Error = error{};

    pub fn measure(self: FakeMeasures, m: expr.Measure, capture_id: query.CaptureId) Error!?u32 {
        if (self.missing_capture == capture_id) return null;
        return switch (m) {
            .complexity => self.complexity,
            .nesting => self.nesting,
            .length => self.length,
            .text => self.text,
            .params => self.params,
            .args => self.args,
            .position => self.position,
            .siblings => self.siblings,
        };
    }
};

pub fn evalWith(arena: std.mem.Allocator, source: []const u8, measures: FakeMeasures) !bool {
    const parsed = try expr.parse(arena, source, FakeResolver{});
    return expr.evaluate(parsed, measures);
}
