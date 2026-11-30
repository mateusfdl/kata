const std = @import("std");
const nk = @import("node_kinds");
const metric = @import("../../engine/metric.zig");
const Node = @import("../../engine/node.zig").Node;

pub fn tsId(comptime name: []const u8) u16 {
    return @intFromEnum(@field(nk.ts_family.Kind, name));
}

pub fn goId(comptime name: []const u8) u16 {
    return @intFromEnum(@field(nk.go.Kind, name));
}

pub fn zigId(comptime name: []const u8) u16 {
    return @intFromEnum(@field(nk.zig.Kind, name));
}

pub fn collectBinary(n: Node, out: *std.ArrayList(Node), gpa: std.mem.Allocator) !void {
    if (std.mem.eql(u8, n.kind(), "binary_expression")) try out.append(gpa, n);
    var children = n.children();
    while (children.next()) |c| try collectBinary(c, out, gpa);
}

pub fn firstOfKind(n: Node, kind: []const u8) ?Node {
    if (std.mem.eql(u8, n.kind(), kind)) return n;
    var children = n.children();
    while (children.next()) |child| {
        if (firstOfKind(child, kind)) |found| return found;
    }
    return null;
}

pub fn walkClassifyAll(n: Node, compiled: *const metric.Compiled) void {
    _ = metric.classify(compiled, n);
    var children = n.children();
    while (children.next()) |c| walkClassifyAll(c, compiled);
}
