const std = @import("std");

pub const StaticAllocator = struct {
    parent_allocator: std.mem.Allocator,
    state: State,

    pub const State = enum {
        init,
        static,
        deinit,
    };

    const Self = @This();

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn init(parent_allocator: std.mem.Allocator) Self {
        return .{
            .parent_allocator = parent_allocator,
            .state = .init,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.state == .static) @panic("static allocator requires a deinit transition");
        if (self.state != .init and self.state != .deinit) @panic("invalid allocator state");

        self.* = undefined;
    }

    pub fn transition_from_init_to_static(self: *Self) void {
        if (self.state != .init) @panic("invalid allocator state transition");
        // the owner finished construction. freeze addresses and reject all
        // allocation, resize, remap, and free operations until teardown.
        self.state = .static;
    }

    pub fn transition_from_static_to_deinit(self: *Self) void {
        if (self.state != .static) @panic("invalid allocator state transition");

        self.state = .deinit;
    }

    pub fn allocator(self: *Self) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.state != .init) return null;

        return self.parent_allocator.rawAlloc(len, alignment, return_address);
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) bool {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.state != .init) return false;

        return self.parent_allocator.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.state != .init) return null;

        return self.parent_allocator.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.state == .static) @panic("cannot free static memory");
        if (self.state != .init and self.state != .deinit) @panic("invalid allocator state");
        // a free during construction can come from error cleanup. treat it as
        // the start of teardown so later allocations cannot reuse stable data.
        self.state = .deinit;
        self.parent_allocator.rawFree(memory, alignment, return_address);
    }
};

test "static allocator supports the init static deinit lifecycle" {
    var static_allocator = StaticAllocator.init(std.testing.allocator);
    const allocator = static_allocator.allocator();
    const memory = try allocator.alloc(u64, 16);

    try std.testing.expectEqual(StaticAllocator.State.init, static_allocator.state);
    static_allocator.transition_from_init_to_static();

    try std.testing.expectEqual(StaticAllocator.State.static, static_allocator.state);
    static_allocator.transition_from_static_to_deinit();

    try std.testing.expectEqual(StaticAllocator.State.deinit, static_allocator.state);
    allocator.free(memory);

    try std.testing.expectEqual(StaticAllocator.State.deinit, static_allocator.state);
    static_allocator.deinit();
}

test "free during init starts deinit for error cleanup" {
    var static_allocator = StaticAllocator.init(std.testing.allocator);
    const allocator = static_allocator.allocator();
    const memory = try allocator.alloc(u8, 64);

    allocator.free(memory);

    try std.testing.expectEqual(StaticAllocator.State.deinit, static_allocator.state);
    static_allocator.deinit();
}

test "allocation fails after the static transition" {
    var static_allocator = StaticAllocator.init(std.testing.allocator);
    const allocator = static_allocator.allocator();
    static_allocator.transition_from_init_to_static();

    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 1));

    static_allocator.transition_from_static_to_deinit();
    static_allocator.deinit();
}
