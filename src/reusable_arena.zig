const std = @import("std");

pub const ReusableArena = struct {
    arena: std.heap.ArenaAllocator,
    generation_value: u64 = 0,

    const Self = @This();

    pub fn init(child_allocator: std.mem.Allocator) Self {
        return .{ .arena = std.heap.ArenaAllocator.init(child_allocator) };
    }

    pub fn deinit(self: *Self) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn allocator(self: *Self) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn reset(self: *Self) void {
        std.debug.assert(self.generation_value != std.math.maxInt(u64));
        _ = self.arena.reset(.retain_capacity);

        self.generation_value += 1;
    }

    pub fn generation(self: *const Self) u64 {
        return self.generation_value;
    }

    pub fn capacity(self: *const Self) usize {
        return self.arena.queryCapacity();
    }
};

test "reusable arena grows without a fixed capacity" {
    var arena = ReusableArena.init(std.testing.allocator);
    defer arena.deinit();

    const small = try arena.allocator().alloc(u8, 32);
    const large = try arena.allocator().alloc(u8, 2 * 1024 * 1024);
    @memset(small, 0xa5);
    @memset(large, 0x5a);

    try std.testing.expect(arena.capacity() >= small.len + large.len);
    try std.testing.expectEqual(@as(u8, 0xa5), small[0]);
    try std.testing.expectEqual(@as(u8, 0x5a), large[large.len - 1]);
}

test "arena reset advances generation and retains reusable capacity" {
    var arena = ReusableArena.init(std.testing.allocator);
    defer arena.deinit();

    const first = try arena.allocator().alloc(u64, 1_024);
    @memset(first, 42);
    const old_generation = arena.generation();
    const old_capacity = arena.capacity();

    arena.reset();

    try std.testing.expectEqual(old_generation + 1, arena.generation());
    try std.testing.expectEqual(old_capacity, arena.capacity());
    const second = try arena.allocator().alloc(u64, 1_024);
    @memset(second, 17);
    try std.testing.expectEqual(@as(u64, 17), second[1_023]);
}
