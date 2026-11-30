const std = @import("std");

const Node = @import("node.zig").Node;

pub const MatchWorkspace = struct {
    allocator: std.mem.Allocator,
    bindings: []?Node = &.{},
    active_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator) MatchWorkspace {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MatchWorkspace) void {
        self.allocator.free(self.bindings);
        self.* = undefined;
    }

    pub fn ensureCapacity(self: *MatchWorkspace, capture_count: usize) std.mem.Allocator.Error!void {
        if (capture_count <= self.bindings.len) return;

        self.bindings = try self.allocator.realloc(self.bindings, capture_count);
    }

    pub fn reset(self: *MatchWorkspace, capture_count: usize) std.mem.Allocator.Error!void {
        try self.ensureCapacity(capture_count);
        self.active_len = capture_count;

        @memset(self.bindings[0..capture_count], null);
    }

    pub fn active(self: *MatchWorkspace) []?Node {
        return self.bindings[0..self.active_len];
    }

    pub fn capacity(self: MatchWorkspace) usize {
        return self.bindings.len;
    }
};

test "match workspace grows for larger capture counts" {
    var workspace = MatchWorkspace.init(std.testing.allocator);
    defer workspace.deinit();

    try workspace.reset(2);
    try std.testing.expectEqual(@as(usize, 2), workspace.active().len);
    try std.testing.expect(workspace.capacity() >= 2);

    try workspace.reset(5);
    try std.testing.expectEqual(@as(usize, 5), workspace.active().len);
    try std.testing.expect(workspace.capacity() >= 5);
}

test "match workspace reuses capacity for smaller capture counts" {
    var workspace = MatchWorkspace.init(std.testing.allocator);
    defer workspace.deinit();

    try workspace.reset(5);
    const storage = workspace.active().ptr;
    const capacity = workspace.capacity();

    try workspace.reset(2);
    try std.testing.expectEqual(storage, workspace.active().ptr);
    try std.testing.expectEqual(capacity, workspace.capacity());
    try std.testing.expectEqual(@as(usize, 2), workspace.active().len);
}

test "match workspace clears the active capture prefix" {
    var workspace = MatchWorkspace.init(std.testing.allocator);
    defer workspace.deinit();

    try workspace.reset(3);
    const marker: Node = .{ .tree = undefined, .index = 1 };
    @memset(workspace.active(), marker);

    try workspace.reset(2);
    try std.testing.expectEqualSlices(?Node, &.{ null, null }, workspace.active());
    try std.testing.expectEqual(@as(u32, 1), workspace.bindings[2].?.index);

    try workspace.reset(3);
    try std.testing.expectEqualSlices(?Node, &.{ null, null, null }, workspace.active());
}
