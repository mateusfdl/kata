const std = @import("std");

const group_index = @import("shared").group_index;
const baseline_matches = @import("baseline_matches.zig");

pub fn Keys(comptime Key: type, comptime Context: type) type {
    return struct {
        current: []const ?Key,
        candidates: []const ?Key,
        context: Context,

        const Self = @This();
        const Groups = group_index.Type(Key, usize, Context);

        pub fn init(
            current: []const ?Key,
            candidates: []const ?Key,
            context: Context,
        ) Self {
            return .{
                .current = current,
                .candidates = candidates,
                .context = context,
            };
        }

        fn candidateGroups(self: Self, arena: std.mem.Allocator) !Groups {
            return self.groups(arena, self.candidates, null);
        }

        fn remainingCurrentGroups(
            self: Self,
            arena: std.mem.Allocator,
            state: *const baseline_matches.BaselineMatches,
        ) !Groups {
            return self.groups(arena, self.current, state.matched);
        }

        fn remainingCandidateGroups(
            self: Self,
            arena: std.mem.Allocator,
            state: *const baseline_matches.BaselineMatches,
        ) !Groups {
            return self.groups(arena, self.candidates, state.used);
        }

        fn groups(
            self: Self,
            arena: std.mem.Allocator,
            keys: []const ?Key,
            excluded: ?[]const bool,
        ) !Groups {
            if (excluded) |items| {
                std.debug.assert(items.len == keys.len);
            }

            // group values are original slice indexes. exclusion filters matches
            // from stronger stages without renumbering the remaining items.
            var entries: std.ArrayList(Groups.Entry) = .empty;
            for (keys, 0..) |optional_key, index| {
                if (excluded) |items| {
                    if (items[index]) continue;
                }
                const key = optional_key orelse continue;
                try entries.append(arena, .{ .key = key, .value = index });
            }

            return Groups.build(arena, entries.items, self.context);
        }
    };
}

pub fn match(
    allocator: std.mem.Allocator,
    fingerprints: anytype,
    spans: anytype,
    blocks: anytype,
) !baseline_matches.BaselineMatches {
    std.debug.assert(fingerprints.current.len == spans.current.len);
    std.debug.assert(fingerprints.current.len == blocks.current.len);
    std.debug.assert(fingerprints.candidates.len == spans.candidates.len);
    std.debug.assert(fingerprints.candidates.len == blocks.candidates.len);

    var state = try baseline_matches.BaselineMatches.init(
        allocator,
        fingerprints.current.len,
        fingerprints.candidates.len,
    );
    errdefer state.deinit();

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    // exact fingerprints survive source movement and are strongest. normalized
    // rule spans are next. state consumption prevents a strong match from being
    // reused by a weaker stage.
    const fingerprint_groups = try fingerprints.candidateGroups(arena);
    _ = state.applyExactGroups(fingerprints.current, fingerprint_groups);

    const span_groups = try spans.candidateGroups(arena);
    _ = state.applyExactGroups(spans.current, span_groups);

    // a containing block is intentionally weak: repeated blocks can describe
    // unrelated findings. use it only when the key is unique on both remaining
    // sides.
    const current_block_groups = try blocks.remainingCurrentGroups(arena, &state);
    const candidate_block_groups = try blocks.remainingCandidateGroups(arena, &state);
    _ = state.applyUniqueGroups(blocks.current, current_block_groups, candidate_block_groups);

    state.assertExactUse();
    return state;
}

test "baseline matcher gives the first current finding a competing exact key" {
    const StringKeys = Keys([]const u8, std.hash_map.StringContext);

    const current_fingerprints = [_]?[]const u8{ "exact", "exact" };
    const candidate_fingerprints = [_]?[]const u8{"exact"};
    const current_spans = [_]?[]const u8{ "current-first", "candidate-span" };
    const candidate_spans = [_]?[]const u8{"candidate-span"};
    const current_blocks = [_]?[]const u8{ null, null };
    const candidate_blocks = [_]?[]const u8{null};

    var state = try match(
        std.testing.allocator,
        StringKeys.init(&current_fingerprints, &candidate_fingerprints, .{}),
        StringKeys.init(&current_spans, &candidate_spans, .{}),
        StringKeys.init(&current_blocks, &candidate_blocks, .{}),
    );
    defer state.deinit();

    try std.testing.expectEqualSlices(bool, &.{ true, false }, state.matched);
    try std.testing.expectEqualSlices(bool, &.{true}, state.used);
}

test "baseline matcher calculates unique block groups after exact stages" {
    const StringKeys = Keys([]const u8, std.hash_map.StringContext);

    const current_fingerprints = [_]?[]const u8{ "exact", null };
    const candidate_fingerprints = [_]?[]const u8{ "exact", null };
    const current_spans = [_]?[]const u8{ "current-a", "current-b" };
    const candidate_spans = [_]?[]const u8{ "candidate-a", "candidate-b" };
    const current_blocks = [_]?[]const u8{ "block", "block" };
    const candidate_blocks = [_]?[]const u8{ "block", "block" };

    var state = try match(
        std.testing.allocator,
        StringKeys.init(&current_fingerprints, &candidate_fingerprints, .{}),
        StringKeys.init(&current_spans, &candidate_spans, .{}),
        StringKeys.init(&current_blocks, &candidate_blocks, .{}),
    );
    defer state.deinit();

    try std.testing.expectEqualSlices(bool, &.{ true, true }, state.matched);
    try std.testing.expectEqualSlices(bool, &.{ true, true }, state.used);
}
