const std = @import("std");

const diagnostic = @import("engine").diagnostic;
const language = @import("engine").language;
const test_fixture = @import("../../test_fixture.zig");
const Fixture = test_fixture.Fixture;

pub fn newFixture(allocator: std.mem.Allocator, langs: []const language.Name) !*Fixture {
    return Fixture.init(allocator, langs, "no-as-any", test_fixture.no_as_any_rule);
}

pub fn newFixtureWithSettings(
    allocator: std.mem.Allocator,
    langs: []const language.Name,
    settings: []const @import("engine").rule.RuleSetting,
) !*Fixture {
    return Fixture.initWithSettings(allocator, langs, "no-as-any", test_fixture.no_as_any_rule, settings);
}

pub fn expectContextEntry(entry: diagnostic.Context, kind: diagnostic.ContextKind, name: []const u8) !void {
    try std.testing.expectEqual(kind, entry.kind);
    try std.testing.expectEqualStrings(name, entry.name);
}
