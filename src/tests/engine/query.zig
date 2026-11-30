const std = @import("std");
const match_workspace = @import("../../engine/match_workspace.zig");
const Node = @import("../../engine/node.zig").Node;
const query = @import("../../engine/query.zig");
const Pattern = @import("../../engine/query.zig").Pattern;

const Collector = struct {
    arena: std.mem.Allocator,
    matches: std.ArrayList(query.Match) = .empty,

    pub fn emit(self: *Collector, bindings: []const ?Node) std.mem.Allocator.Error!query.ScanControl {
        const owned = try self.arena.dupe(?Node, bindings);
        try self.matches.append(self.arena, .{ .nodes = owned });
        return .continue_scan;
    }
};

pub fn runMatches(
    arena: std.mem.Allocator,
    pattern: *const Pattern,
    capture_count: usize,
    source: []const u8,
    root: Node,
) std.mem.Allocator.Error![]query.Match {
    var workspace = match_workspace.MatchWorkspace.init(arena);
    defer workspace.deinit();
    var collector: Collector = .{ .arena = arena };
    try query.streamWithWorkspace(&workspace, pattern, capture_count, source, root, &collector);
    return collector.matches.toOwnedSlice(arena);
}
