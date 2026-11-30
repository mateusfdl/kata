const std = @import("std");

const StaticAllocator = @import("static_allocator.zig").StaticAllocator;

pub const OwnedArena = struct {
    backing_allocator: std.mem.Allocator,
    static_allocator: StaticAllocator,
    arena: std.heap.ArenaAllocator,

    const Self = @This();

    pub fn create(backing_allocator: std.mem.Allocator) std.mem.Allocator.Error!*Self {
        const self = try backing_allocator.create(Self);

        self.backing_allocator = backing_allocator;
        self.static_allocator = .init(backing_allocator);
        self.arena = .init(self.static_allocator.allocator());

        return self;
    }

    pub fn allocator(self: *Self) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn makeStatic(self: *Self) void {
        self.static_allocator.transition_from_init_to_static();
    }

    pub fn deinit(self: *Self) void {
        const backing_allocator = self.backing_allocator;
        if (self.static_allocator.state == .static) {
            self.static_allocator.transition_from_static_to_deinit();
        }

        self.arena.deinit();
        self.static_allocator.deinit();

        backing_allocator.destroy(self);
    }
};

test "OwnedArena allocates its handle and arena from one backing allocator" {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{});

    const arena = try OwnedArena.create(backing.allocator());
    const first = try arena.allocator().create(u64);
    const bytes = try arena.allocator().alloc(u8, 4096);
    first.* = 42;
    @memset(bytes, 7);
    arena.makeStatic();

    try std.testing.expectEqual(@as(u64, 42), first.*);
    try std.testing.expectEqual(@as(u8, 7), bytes[4095]);
    try std.testing.expectEqual(
        StaticAllocator.State.static,
        arena.static_allocator.state,
    );

    arena.deinit();

    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
    try std.testing.expectEqual(backing.allocations, backing.deallocations);
}

test "OwnedArena reports handle allocation failure" {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });

    try std.testing.expectError(error.OutOfMemory, OwnedArena.create(backing.allocator()));
    try std.testing.expectEqual(@as(usize, 0), backing.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 0), backing.freed_bytes);
}
