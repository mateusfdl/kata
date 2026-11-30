const std = @import("std");

pub const Finding = struct {
    rule: []const u8,
    fingerprint: []const u8,
    span: []const u8,
};

pub fn sameFingerprint(_: void, _: usize, current: Finding, _: usize, candidate: Finding) bool {
    return current.fingerprint.len > 0 and std.mem.eql(u8, current.fingerprint, candidate.fingerprint);
}

pub fn sameSpan(_: void, _: usize, current: Finding, _: usize, candidate: Finding) bool {
    return std.mem.eql(u8, current.rule, candidate.rule) and std.mem.eql(u8, current.span, candidate.span);
}
