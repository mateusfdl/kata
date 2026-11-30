const std = @import("std");

const fs = @import("../fs.zig");
const lint = @import("engine");
const loader = @import("loader.zig");
const yaml = @import("yaml.zig");

const diagnostic = lint.diagnostic;
const language = lint.language;
const project_rule = lint.project_rule;
const rule = lint.rule;

const RuleSetting = rule.RuleSetting;

pub const Presence = struct {
    project_rules: bool = false,
    warn_on_existing_errors: bool = false,
    max_matches_per_file: bool = false,
    daemon_autostart: bool = false,
    cache: bool = false,
};

pub const Config = struct {
    settings: []const RuleSetting,
    project_rules: []const project_rule.ProjectRule,
    warn_on_existing_errors: bool,
    max_matches_per_file: u32,
    daemon_autostart: bool,
    cache: bool,
    present: Presence,
    arena: *std.heap.ArenaAllocator,

    pub fn deinit(self: *Config) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }
};

pub const Resolved = struct {
    settings: []const RuleSetting = &.{},
    project_rules: []const project_rule.ProjectRule = &.{},
    warn_on_existing_errors: bool = false,
    max_matches_per_file: u32 = 25,
    daemon_autostart: bool = false,
    cache: bool = false,
};

pub fn resolve(
    arena: std.mem.Allocator,
    global: ?*const Config,
    project: ?*const Config,
) std.mem.Allocator.Error!Resolved {
    var out: Resolved = .{};
    applyPresent(&out, global);
    applyPresent(&out, project);
    out.settings = try mergeSettings(arena, global, project);
    return out;
}

fn mergeSettings(
    arena: std.mem.Allocator,
    global: ?*const Config,
    project: ?*const Config,
) std.mem.Allocator.Error![]const RuleSetting {
    const g = if (global) |c| c.settings else &.{};
    const p = if (project) |c| c.settings else &.{};

    if (p.len == 0) return g;
    if (g.len == 0) return p;

    var merged: std.ArrayList(RuleSetting) = .empty;
    try merged.appendSlice(arena, g);

    for (p) |setting| {
        if (findSetting(merged.items, setting)) |idx| {
            merged.items[idx] = setting;
        } else {
            try merged.append(arena, setting);
        }
    }

    return merged.toOwnedSlice(arena);
}

fn findSetting(settings: []const RuleSetting, setting: RuleSetting) ?usize {
    for (settings, 0..) |existing, i| {
        if (existing.project == setting.project and existing.lang == setting.lang and std.mem.eql(u8, existing.id, setting.id)) return i;
    }

    return null;
}

fn applyPresent(out: *Resolved, cfg_opt: ?*const Config) void {
    const cfg = cfg_opt orelse return;

    if (cfg.present.project_rules) out.project_rules = cfg.project_rules;
    if (cfg.present.warn_on_existing_errors) out.warn_on_existing_errors = cfg.warn_on_existing_errors;
    if (cfg.present.max_matches_per_file) out.max_matches_per_file = cfg.max_matches_per_file;
    if (cfg.present.daemon_autostart) out.daemon_autostart = cfg.daemon_autostart;
    if (cfg.present.cache) out.cache = cfg.cache;
}

pub const ParseError = error{
    UnknownTopLevelKey,
    TabInIndent,
    BadIndent,
    MalformedListItem,
    ContentAfterKey,
    InvalidRuleId,
    UnexpectedListItem,
    UnknownProjectRuleKind,
    MissingProjectRuleKind,
    IncompleteRestrictedCallers,
    MalformedProjectRuleEntry,
    UnknownProjectRuleKey,
    WrongKindProjectRuleKey,
    IncompleteImportBoundary,
    InvalidWarnOnExistingErrorsValue,
    InvalidDaemonAutostartValue,
    InvalidCacheValue,
    UnknownScope,
    MalformedRuleEntry,
    UnknownRuleKey,
    InvalidEnabledValue,
    InvalidSeverityValue,
    InvalidFixValue,
    InvalidMaxMatchesValue,
    UnsupportedProjectFix,
    DuplicateRule,
} || std.mem.Allocator.Error;

pub const Diagnostic = struct {
    line: u32 = 0,
};

pub fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownTopLevelKey => "unknown top-level key (expected 'rules', 'project-rules', 'warn-on-existing-errors', 'max-matches-per-file', 'daemon-autostart', or 'cache')",
        error.TabInIndent => "tabs are not allowed in indentation",
        error.BadIndent => "indent must be 0 or 2 spaces",
        error.MalformedListItem => "list item must be '  - <rule-id>'",
        error.ContentAfterKey => "no inline content allowed after key",
        error.InvalidRuleId => "rule id must match [A-Za-z0-9_-]+",
        error.UnexpectedListItem => "list item without a preceding key",
        error.UnknownProjectRuleKind => "unknown project rule kind (expected 'restricted-callers' or 'import-boundary')",
        error.MissingProjectRuleKind => "project rule is missing 'kind'",
        error.IncompleteRestrictedCallers => "restricted-callers requires 'callee-suffix' and 'caller-suffix'",
        error.MalformedProjectRuleEntry => "project rule must be '  <id>:' followed by indented '<key>: <value>' properties",
        error.UnknownProjectRuleKey => "unknown project rule key (expected 'kind', 'callee-suffix', 'caller-suffix', 'from', or 'deny')",
        error.WrongKindProjectRuleKey => "'callee-suffix' and 'caller-suffix' apply to restricted-callers; 'from' and 'deny' apply to import-boundary",
        error.IncompleteImportBoundary => "import-boundary requires 'from' and 'deny'",
        error.InvalidWarnOnExistingErrorsValue => "warn-on-existing-errors must be 'true' or 'false'",
        error.InvalidDaemonAutostartValue => "daemon-autostart must be 'true' or 'false'",
        error.InvalidCacheValue => "cache must be 'true' or 'false'",
        error.UnknownScope => "unknown scope (expected 'go', 'ts', 'tsx', 'typescript', or 'project')",
        error.MalformedRuleEntry => "rule must be '    <id>:' followed by indented '<key>: <value>' properties",
        error.UnknownRuleKey => "unknown rule key (expected 'enabled', 'severity', 'fix', or 'exclude')",
        error.InvalidEnabledValue => "enabled must be 'true' or 'false'",
        error.InvalidSeverityValue => "severity must be 'error' or 'warn'",
        error.InvalidFixValue => "fix must be 'never' or 'unsafe-ok'",
        error.InvalidMaxMatchesValue => "max-matches must be a non-negative integer",
        error.UnsupportedProjectFix => "project rules do not support fixes",
        error.DuplicateRule => "rule is already configured for this scope",
        else => @errorName(err),
    };
}

const State = enum { top, in_project_rules, in_rules };

const Scope = struct {
    langs: []const language.Name,
    project: bool,
};

const PendingRule = struct {
    scope: Scope,
    id: []const u8,
    line: u32,
    enabled: bool = true,
    severity: ?diagnostic.Severity = null,
    fix: ?rule.FixMode = null,
    max_matches: ?u32 = null,
    exclude: std.ArrayList([]const u8) = .empty,
    in_exclude: bool = false,
};

const PendingProjectRule = struct {
    id: []const u8,
    line: u32,
    kind: ?project_rule.ProjectRule.Kind.Tag = null,
    callee_suffix: ?[]const u8 = null,
    caller_suffix: ?[]const u8 = null,
    from: ?[]const u8 = null,
    deny: ?[]const u8 = null,
};

pub fn parse(gpa: std.mem.Allocator, source: []const u8, diag: *Diagnostic) ParseError!Config {
    const arena_ptr = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena_ptr);
    arena_ptr.* = .init(gpa);
    errdefer arena_ptr.deinit();
    const arena = arena_ptr.allocator();

    const defaults: Resolved = .{};
    var settings: std.ArrayList(RuleSetting) = .empty;
    var project_rules: std.ArrayList(project_rule.ProjectRule) = .empty;
    var warn_on_existing_errors = defaults.warn_on_existing_errors;
    var max_matches_per_file = defaults.max_matches_per_file;
    var daemon_autostart = defaults.daemon_autostart;
    var cache = defaults.cache;
    var present: Presence = .{};
    var pending: ?PendingProjectRule = null;
    var pending_rule: ?PendingRule = null;
    var scope: ?Scope = null;

    var line_no: u32 = 0;
    var iter = std.mem.splitScalar(u8, source, '\n');
    var state: State = .top;

    while (iter.next()) |raw_line| {
        line_no += 1;
        diag.line = line_no;

        const without_cr = std.mem.trimEnd(u8, raw_line, "\r");
        const without_comment = stripComment(without_cr);

        if (containsTab(without_comment)) return error.TabInIndent;

        const trimmed_right = std.mem.trimEnd(u8, without_comment, " ");
        if (trimmed_right.len == 0) continue;

        const indent = leadingSpaces(trimmed_right);
        const content = trimmed_right[indent..];

        if (indent == 0) {
            try finalizePending(arena, &pending, &project_rules, diag);
            try finalizePendingRule(arena, &pending_rule, &settings, diag);
            scope = null;
            if (std.mem.startsWith(u8, content, "warn-on-existing-errors:")) {
                warn_on_existing_errors = try parseBoolValue(std.mem.trim(u8, content["warn-on-existing-errors:".len..], " "), error.InvalidWarnOnExistingErrorsValue);
                present.warn_on_existing_errors = true;
                state = .top;
                continue;
            }
            if (std.mem.startsWith(u8, content, "max-matches-per-file:")) {
                max_matches_per_file = try parseMaxMatchesValue(content["max-matches-per-file:".len..]);
                present.max_matches_per_file = true;
                state = .top;
                continue;
            }
            if (std.mem.startsWith(u8, content, "daemon-autostart:")) {
                daemon_autostart = try parseBoolValue(std.mem.trim(u8, content["daemon-autostart:".len..], " "), error.InvalidDaemonAutostartValue);
                present.daemon_autostart = true;
                state = .top;
                continue;
            }
            if (std.mem.startsWith(u8, content, "cache:")) {
                cache = try parseBoolValue(std.mem.trim(u8, content["cache:".len..], " "), error.InvalidCacheValue);
                present.cache = true;
                state = .top;
                continue;
            }
            state = try parseTopLevelKey(content);
            if (state == .in_project_rules) present.project_rules = true;
            continue;
        }

        if (state == .in_rules) {
            switch (indent) {
                2 => {
                    try finalizePendingRule(arena, &pending_rule, &settings, diag);
                    diag.line = line_no;
                    scope = try parseScopeKey(content);
                },
                4 => {
                    try finalizePendingRule(arena, &pending_rule, &settings, diag);
                    diag.line = line_no;
                    const s = scope orelse return error.BadIndent;
                    pending_rule = try startRuleEntry(arena, s, content, line_no);
                },
                6 => {
                    if (pending_rule) |*p| {
                        try setRuleProperty(p, content);
                        continue;
                    }
                    return error.BadIndent;
                },
                8 => {
                    if (pending_rule) |*p| {
                        if (p.in_exclude) {
                            try appendExcludeItem(arena, p, content);
                            continue;
                        }
                    }
                    return error.BadIndent;
                },
                else => return error.BadIndent,
            }
            continue;
        }

        if (indent == 2) {
            if (state == .top) return error.UnexpectedListItem;
            try finalizePending(arena, &pending, &project_rules, diag);
            diag.line = line_no;
            pending = try startProjectRule(arena, content, line_no);
            continue;
        }

        if (indent == 4 and state == .in_project_rules) {
            if (pending) |*p| {
                try setProjectRuleProperty(arena, p, content);
                continue;
            }
            return error.BadIndent;
        }

        return error.BadIndent;
    }

    diag.line = line_no;
    try finalizePending(arena, &pending, &project_rules, diag);
    try finalizePendingRule(arena, &pending_rule, &settings, diag);

    diag.line = 0;

    return .{
        .settings = try settings.toOwnedSlice(arena),
        .project_rules = try project_rules.toOwnedSlice(arena),
        .warn_on_existing_errors = warn_on_existing_errors,
        .max_matches_per_file = max_matches_per_file,
        .daemon_autostart = daemon_autostart,
        .cache = cache,
        .present = present,
        .arena = arena_ptr,
    };
}

fn parseMaxMatchesValue(raw: []const u8) ParseError!u32 {
    const value = std.mem.trim(u8, raw, " ");

    return std.fmt.parseInt(u32, value, 10) catch error.InvalidMaxMatchesValue;
}

fn finalizePending(
    arena: std.mem.Allocator,
    pending: *?PendingProjectRule,
    project_rules: *std.ArrayList(project_rule.ProjectRule),
    diag: *Diagnostic,
) ParseError!void {
    const p = pending.* orelse return;

    pending.* = null;

    const kind = p.kind orelse {
        diag.line = p.line;
        return error.MissingProjectRuleKind;
    };

    switch (kind) {
        .restricted_callers => {
            if (p.from != null or p.deny != null) {
                diag.line = p.line;
                return error.WrongKindProjectRuleKey;
            }
            const callee_suffix = p.callee_suffix orelse {
                diag.line = p.line;
                return error.IncompleteRestrictedCallers;
            };
            const caller_suffix = p.caller_suffix orelse {
                diag.line = p.line;
                return error.IncompleteRestrictedCallers;
            };
            try project_rules.append(arena, .{
                .id = p.id,
                .kind = .{ .restricted_callers = .{
                    .callee_suffix = callee_suffix,
                    .caller_suffix = caller_suffix,
                } },
            });
        },
        .import_boundary => {
            if (p.callee_suffix != null or p.caller_suffix != null) {
                diag.line = p.line;
                return error.WrongKindProjectRuleKey;
            }
            const from = p.from orelse {
                diag.line = p.line;
                return error.IncompleteImportBoundary;
            };
            const deny = p.deny orelse {
                diag.line = p.line;
                return error.IncompleteImportBoundary;
            };
            try project_rules.append(arena, .{
                .id = p.id,
                .kind = .{ .import_boundary = .{ .from = from, .deny = deny } },
            });
        },
    }
}

fn startProjectRule(
    arena: std.mem.Allocator,
    content: []const u8,
    line: u32,
) ParseError!PendingProjectRule {
    if (!std.mem.endsWith(u8, content, ":")) return error.MalformedProjectRuleEntry;

    const id = content[0 .. content.len - 1];

    if (!rule.isValidId(id)) return error.InvalidRuleId;

    return .{ .id = try arena.dupe(u8, id), .line = line };
}

fn setProjectRuleProperty(
    arena: std.mem.Allocator,
    pending: *PendingProjectRule,
    content: []const u8,
) ParseError!void {
    const colon = std.mem.indexOfScalar(u8, content, ':') orelse return error.MalformedProjectRuleEntry;
    const key = std.mem.trimEnd(u8, content[0..colon], " ");
    const value = std.mem.trim(u8, content[colon + 1 ..], " ");
    if (value.len == 0) return error.MalformedProjectRuleEntry;

    if (std.mem.eql(u8, key, "kind")) {
        pending.kind = project_rule.ProjectRule.Kind.tagFromString(value) orelse return error.UnknownProjectRuleKind;
        return;
    }

    if (std.mem.eql(u8, key, "callee-suffix")) {
        pending.callee_suffix = try arena.dupe(u8, value);
        return;
    }

    if (std.mem.eql(u8, key, "caller-suffix")) {
        pending.caller_suffix = try arena.dupe(u8, value);
        return;
    }

    if (std.mem.eql(u8, key, "from")) {
        pending.from = try arena.dupe(u8, value);
        return;
    }

    if (std.mem.eql(u8, key, "deny")) {
        pending.deny = try arena.dupe(u8, value);
        return;
    }

    return error.UnknownProjectRuleKey;
}

fn parseTopLevelKey(content: []const u8) ParseError!State {
    if (std.mem.endsWith(u8, content, ":")) {
        return sectionState(content[0 .. content.len - 1]) orelse error.UnknownTopLevelKey;
    }

    if (std.mem.indexOfScalar(u8, content, ':')) |colon| {
        const key = std.mem.trimEnd(u8, content[0..colon], " ");
        if (sectionState(key) != null) return error.ContentAfterKey;
        return error.UnknownTopLevelKey;
    }

    return error.UnknownTopLevelKey;
}

fn sectionState(key: []const u8) ?State {
    if (std.mem.eql(u8, key, "rules")) return .in_rules;
    if (std.mem.eql(u8, key, "project-rules")) return .in_project_rules;

    return null;
}

fn parseScopeKey(content: []const u8) ParseError!Scope {
    if (!std.mem.endsWith(u8, content, ":")) {
        if (std.mem.indexOfScalar(u8, content, ':')) |colon| {
            const key = std.mem.trimEnd(u8, content[0..colon], " ");
            if (scopeFromKey(key) != null) return error.ContentAfterKey;
        }
        return error.UnknownScope;
    }

    return scopeFromKey(content[0 .. content.len - 1]) orelse error.UnknownScope;
}

fn scopeFromKey(key: []const u8) ?Scope {
    if (std.mem.eql(u8, key, "go")) return .{ .langs = &.{.go}, .project = false };
    if (std.mem.eql(u8, key, "zig")) return .{ .langs = &.{.zig}, .project = false };
    if (std.mem.eql(u8, key, "ts")) return .{ .langs = &.{.ts}, .project = false };
    if (std.mem.eql(u8, key, "tsx")) return .{ .langs = &.{.tsx}, .project = false };
    if (std.mem.eql(u8, key, "typescript")) return .{ .langs = &.{ .ts, .tsx }, .project = false };
    if (std.mem.eql(u8, key, "project")) return .{ .langs = &.{}, .project = true };

    return null;
}

fn startRuleEntry(
    arena: std.mem.Allocator,
    scope: Scope,
    content: []const u8,
    line: u32,
) ParseError!PendingRule {
    if (!std.mem.endsWith(u8, content, ":")) {
        if (std.mem.indexOfScalar(u8, content, ':') != null) return error.ContentAfterKey;
        return error.MalformedRuleEntry;
    }

    const id = content[0 .. content.len - 1];

    if (!rule.isValidId(id)) return error.InvalidRuleId;

    return .{ .scope = scope, .id = try arena.dupe(u8, id), .line = line };
}

fn setRuleProperty(pending: *PendingRule, content: []const u8) ParseError!void {
    pending.in_exclude = false;

    const colon = std.mem.indexOfScalar(u8, content, ':') orelse return error.MalformedRuleEntry;
    const key = std.mem.trimEnd(u8, content[0..colon], " ");
    const value = std.mem.trim(u8, content[colon + 1 ..], " ");

    if (std.mem.eql(u8, key, "enabled")) {
        pending.enabled = try parseBoolValue(value, error.InvalidEnabledValue);
        return;
    }

    if (std.mem.eql(u8, key, "severity")) {
        pending.severity = try parseSeverityValue(value);
        return;
    }

    if (std.mem.eql(u8, key, "fix")) {
        if (pending.scope.project) return error.UnsupportedProjectFix;
        pending.fix = try parseFixValue(value);
        return;
    }

    if (std.mem.eql(u8, key, "max-matches")) {
        pending.max_matches = try parseMaxMatchesValue(value);
        return;
    }

    if (std.mem.eql(u8, key, "exclude")) {
        if (value.len != 0) return error.ContentAfterKey;
        pending.in_exclude = true;
        return;
    }

    return error.UnknownRuleKey;
}

fn parseBoolValue(value: []const u8, invalid: ParseError) ParseError!bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;

    return invalid;
}

fn parseSeverityValue(value: []const u8) ParseError!diagnostic.Severity {
    if (std.mem.eql(u8, value, "error")) return .@"error";
    if (std.mem.eql(u8, value, "warn")) return .warn;

    return error.InvalidSeverityValue;
}

fn parseFixValue(value: []const u8) ParseError!rule.FixMode {
    if (std.mem.eql(u8, value, "never")) return .never;
    if (std.mem.eql(u8, value, "unsafe-ok")) return .unsafe_ok;

    return error.InvalidFixValue;
}

fn appendExcludeItem(
    arena: std.mem.Allocator,
    pending: *PendingRule,
    content: []const u8,
) ParseError!void {
    if (!std.mem.startsWith(u8, content, "- ")) return error.MalformedListItem;

    const item = yaml.unquote(std.mem.trim(u8, content[2..], " "));

    if (item.len == 0) return error.MalformedListItem;

    try pending.exclude.append(arena, try arena.dupe(u8, item));
}

fn finalizePendingRule(
    arena: std.mem.Allocator,
    pending: *?PendingRule,
    settings: *std.ArrayList(RuleSetting),
    diag: *Diagnostic,
) ParseError!void {
    var p = pending.* orelse return;

    pending.* = null;

    const exclude = try p.exclude.toOwnedSlice(arena);

    if (p.scope.project) {
        try appendSetting(arena, settings, .{
            .lang = null,
            .id = p.id,
            .project = true,
            .enabled = p.enabled,
            .severity = p.severity,
            .fix = p.fix,
            .max_matches = p.max_matches,
            .exclude = exclude,
        }, p.line, diag);
        return;
    }

    for (p.scope.langs) |lang| {
        try appendSetting(arena, settings, .{
            .lang = lang,
            .id = p.id,
            .enabled = p.enabled,
            .severity = p.severity,
            .fix = p.fix,
            .max_matches = p.max_matches,
            .exclude = exclude,
        }, p.line, diag);
    }
}

fn appendSetting(
    arena: std.mem.Allocator,
    settings: *std.ArrayList(RuleSetting),
    setting: RuleSetting,
    line: u32,
    diag: *Diagnostic,
) ParseError!void {
    if (findSetting(settings.items, setting) != null) {
        diag.line = line;
        return error.DuplicateRule;
    }

    try settings.append(arena, setting);
}

fn stripComment(line: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, line, '#')) |idx| line[0..idx] else line;
}

fn containsTab(s: []const u8) bool {
    return std.mem.indexOfScalar(u8, s, '\t') != null;
}

fn leadingSpaces(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and s[n] == ' ') n += 1;
    return n;
}

pub fn resolveConfigBase(
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
) !?[]const u8 {
    return fs.config.resolveBase(arena, environ);
}

pub fn loadFromDisk(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    diag: *Diagnostic,
) !?Config {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();

    const base = (try resolveConfigBase(scratch, environ)) orelse return null;
    const path = try fs.config.rulesPath(scratch, base);
    const source = (try fs.config.readRulesYaml(io, scratch, path)) orelse return null;

    return try parse(gpa, source, diag);
}

pub fn applySelection(set: *loader.RuleSet, resolved: Resolved) void {
    for (std.enums.values(language.Name)) |lang| {
        const list = set.by_lang.getPtr(lang);
        var i: usize = 0;

        while (i < list.items.len) {
            if (isSelected(lang, list.items[i].id, resolved)) {
                i += 1;
            } else {
                _ = list.swapRemove(i);
            }
        }
    }

    var i: usize = 0;
    while (i < set.project.items.len) {
        if (isSelected(null, set.project.items[i].id, resolved)) {
            i += 1;
        } else {
            _ = set.project.swapRemove(i);
        }
    }
}

fn isSelected(scope: ?language.Name, id: []const u8, resolved: Resolved) bool {
    const setting = findSelectionSetting(scope, id, resolved) orelse return false;

    return setting.enabled;
}

fn findSelectionSetting(scope: ?language.Name, id: []const u8, resolved: Resolved) ?RuleSetting {
    for (resolved.settings) |setting| {
        const hit = if (scope) |lang| setting.matches(lang, id) else setting.matchesProject(id);
        if (hit) return setting;
    }

    return null;
}

test "config: empty source yields no settings" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 0), cfg.settings.len);
}

test "config: only comments yields no settings" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("# this is a comment\n# another\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 0), cfg.settings.len);
}

test "config: retired list keys are unknown" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("enabled:\n  - ts/no-console\n", error.UnknownTopLevelKey, 1);
    try expectParseError("disabled:\n  - ts/no-console\n", error.UnknownTopLevelKey, 1);
    try expectParseError("warnings:\n  - ts/no-console\n", error.UnknownTopLevelKey, 1);
}

test "config: warn-on-existing-errors defaults to false" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("");
    defer cfg.deinit();
    try std.testing.expectEqual(false, cfg.warn_on_existing_errors);
}

test "config: parses warn-on-existing-errors true" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("warn-on-existing-errors: true\n");
    defer cfg.deinit();
    try std.testing.expectEqual(true, cfg.warn_on_existing_errors);
}

test "config: parses warn-on-existing-errors false" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("warn-on-existing-errors: false\n");
    defer cfg.deinit();
    try std.testing.expectEqual(false, cfg.warn_on_existing_errors);
}

test "config: warn-on-existing-errors rejects non-boolean values" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("warn-on-existing-errors: yes\n", error.InvalidWarnOnExistingErrorsValue, 1);
}

test "config: CRLF line endings are tolerated" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\r\n  go:\r\n    no-panic:\r\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.settings.len);
}

test "config: tab in indent is rejected with line number" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n\tgo:\n", error.TabInIndent, 2);
}

test "config: unknown top-level key is rejected with line number" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("disable:\n  - ts/no-console\n", error.UnknownTopLevelKey, 1);
}

test "config: malformed exclude item is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n    no-panic:\n      exclude:\n        -\n", error.MalformedListItem, 5);
}

test "config: bad indent is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("warn-on-existing-errors: true\n   - ts/no-console\n", error.BadIndent, 2);
}

test "config: list item without preceding key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("  - ts/no-console\n", error.UnexpectedListItem, 1);
}

test "config: content after key without colon is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules here\n", error.UnknownTopLevelKey, 1);
}

test "config: misspelled scalar key reports an unknown key" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("warn-on-existing-error: true\n", error.UnknownTopLevelKey, 1);
}

test "config: inline content after a known key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("project-rules: no-console\n", error.ContentAfterKey, 1);
}

test "selection: no configs removes every rule" {
    const selectionRules = @import("../tests/sources/utils.zig").selectionRules;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = try selectionRules(arena.allocator());
    defer set.deinit();

    applySelection(&set, try resolve(arena.allocator(), null, null));

    try std.testing.expectEqual(@as(usize, 0), set.get(.ts).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.tsx).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.go).len);
}

test "selection: config without rules key removes every rule" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;
    const selectionRules = @import("../tests/sources/utils.zig").selectionRules;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = try selectionRules(arena.allocator());
    defer set.deinit();

    var cfg = try parseConfig("warn-on-existing-errors: true\n");
    defer cfg.deinit();
    applySelection(&set, try resolve(arena.allocator(), &cfg, null));

    try std.testing.expectEqual(@as(usize, 0), set.get(.ts).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.tsx).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.go).len);
}

test "selection: scoped rule keeps exactly one rule" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;
    const selectionRules = @import("../tests/sources/utils.zig").selectionRules;
    const hasRule = @import("../tests/sources/matchers.zig").hasRule;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = try selectionRules(arena.allocator());
    defer set.deinit();

    var cfg = try parseConfig("rules:\n  ts:\n    no-console:\n");
    defer cfg.deinit();
    applySelection(&set, try resolve(arena.allocator(), &cfg, null));

    try std.testing.expectEqual(@as(usize, 1), set.get(.ts).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.tsx).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.go).len);
    try std.testing.expect(hasRule(set.get(.ts), "no-console"));
}

test "selection: typescript scope keeps the rule in ts and tsx" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;
    const selectionRules = @import("../tests/sources/utils.zig").selectionRules;
    const hasRule = @import("../tests/sources/matchers.zig").hasRule;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = try selectionRules(arena.allocator());
    defer set.deinit();

    var cfg = try parseConfig("rules:\n  typescript:\n    no-console:\n");
    defer cfg.deinit();
    applySelection(&set, try resolve(arena.allocator(), &cfg, null));

    try std.testing.expectEqual(@as(usize, 1), set.get(.ts).len);
    try std.testing.expectEqual(@as(usize, 1), set.get(.tsx).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.go).len);
    try std.testing.expect(hasRule(set.get(.ts), "no-console"));
    try std.testing.expect(hasRule(set.get(.tsx), "no-console"));
}

test "selection: enabled false prunes a rule" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;
    const selectionRules = @import("../tests/sources/utils.zig").selectionRules;
    const hasRule = @import("../tests/sources/matchers.zig").hasRule;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = try selectionRules(arena.allocator());
    defer set.deinit();

    var cfg = try parseConfig(
        \\rules:
        \\  typescript:
        \\    no-any:
        \\  ts:
        \\    no-console:
        \\      enabled: false
        \\  tsx:
        \\    no-console:
        \\
    );
    defer cfg.deinit();
    applySelection(&set, try resolve(arena.allocator(), &cfg, null));

    try std.testing.expectEqual(@as(usize, 1), set.get(.ts).len);
    try std.testing.expectEqual(@as(usize, 2), set.get(.tsx).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.go).len);
    try std.testing.expect(!hasRule(set.get(.ts), "no-console"));
    try std.testing.expect(hasRule(set.get(.ts), "no-any"));
    try std.testing.expect(hasRule(set.get(.tsx), "no-console"));
}

test "selection: rule entry matching nothing is ignored" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;
    const selectionRules = @import("../tests/sources/utils.zig").selectionRules;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = try selectionRules(arena.allocator());
    defer set.deinit();

    var cfg = try parseConfig("rules:\n  ts:\n    no-console:\n    made-up:\n    no-such-rule:\n");
    defer cfg.deinit();
    applySelection(&set, try resolve(arena.allocator(), &cfg, null));

    try std.testing.expectEqual(@as(usize, 1), set.get(.ts).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.tsx).len);
    try std.testing.expectEqual(@as(usize, 0), set.get(.go).len);
}

test "config: parses an import-boundary project rule" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    const src =
        \\project-rules:
        \\  domain-no-infra:
        \\    kind: import-boundary
        \\    from: src/domain/**
        \\    deny: src/infra/**
        \\
    ;
    var cfg = try parseConfig(src);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.project_rules.len);
    const r = cfg.project_rules[0];
    try std.testing.expectEqualStrings("domain-no-infra", r.id);
    try std.testing.expectEqualStrings("src/domain/**", r.kind.import_boundary.from);
    try std.testing.expectEqualStrings("src/infra/**", r.kind.import_boundary.deny);
}

test "config: import-boundary without from is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src =
        \\project-rules:
        \\  domain-no-infra:
        \\    kind: import-boundary
        \\    deny: src/infra/**
        \\
    ;
    try expectParseError(src, error.IncompleteImportBoundary, 2);
}

test "config: import-boundary without deny is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src =
        \\project-rules:
        \\  domain-no-infra:
        \\    kind: import-boundary
        \\    from: src/domain/**
        \\
    ;
    try expectParseError(src, error.IncompleteImportBoundary, 2);
}

test "config: import-boundary with a restricted-callers key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src =
        \\project-rules:
        \\  domain-no-infra:
        \\    kind: import-boundary
        \\    from: src/domain/**
        \\    deny: src/infra/**
        \\    callee-suffix: Repository
        \\
    ;
    try expectParseError(src, error.WrongKindProjectRuleKey, 2);
}

test "config: restricted-callers with an import-boundary key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src =
        \\project-rules:
        \\  repository-isolation:
        \\    kind: restricted-callers
        \\    callee-suffix: Repository
        \\    caller-suffix: Repository
        \\    from: src/domain/**
        \\
    ;
    try expectParseError(src, error.WrongKindProjectRuleKey, 2);
}

test "errorMessage: returns descriptive text for known errors" {
    try std.testing.expectEqualStrings(
        "tabs are not allowed in indentation",
        errorMessage(error.TabInIndent),
    );
    try std.testing.expectEqualStrings(
        "unknown top-level key (expected 'rules', 'project-rules', 'warn-on-existing-errors', 'max-matches-per-file', 'daemon-autostart', or 'cache')",
        errorMessage(error.UnknownTopLevelKey),
    );
    try std.testing.expectEqualStrings(
        "daemon-autostart must be 'true' or 'false'",
        errorMessage(error.InvalidDaemonAutostartValue),
    );
}

test "config: retired metrics key is an unknown top-level key" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("metrics:\n  function-length: 80\n", error.UnknownTopLevelKey, 1);
}

test "config: parses a project rule" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    const src =
        \\project-rules:
        \\  repository-isolation:
        \\    kind: restricted-callers
        \\    callee-suffix: Repository
        \\    caller-suffix: Repository
        \\
    ;
    var cfg = try parseConfig(src);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.project_rules.len);
    const parsed_rule = cfg.project_rules[0];
    try std.testing.expectEqualStrings("repository-isolation", parsed_rule.id);
    try std.testing.expectEqualStrings("Repository", parsed_rule.kind.restricted_callers.callee_suffix);
    try std.testing.expectEqualStrings("Repository", parsed_rule.kind.restricted_callers.caller_suffix);
}

test "config: parses multiple project rules alongside other sections" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    const src =
        \\rules:
        \\  ts:
        \\    no-console:
        \\project-rules:
        \\  repository-isolation:
        \\    kind: restricted-callers
        \\    callee-suffix: Repository
        \\    caller-suffix: Repository
        \\  gateway-isolation:
        \\    kind: restricted-callers
        \\    callee-suffix: Gateway
        \\    caller-suffix: Service
        \\
    ;
    var cfg = try parseConfig(src);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.settings.len);
    try std.testing.expectEqual(@as(usize, 2), cfg.project_rules.len);
    try std.testing.expectEqualStrings("gateway-isolation", cfg.project_rules[1].id);
    try std.testing.expectEqualStrings("Gateway", cfg.project_rules[1].kind.restricted_callers.callee_suffix);
    try std.testing.expectEqualStrings("Service", cfg.project_rules[1].kind.restricted_callers.caller_suffix);
}

test "config: unknown project rule kind is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src = "project-rules:\n  r:\n    kind: taint-mode\n";
    try expectParseError(src, error.UnknownProjectRuleKind, 3);
}

test "config: project rule without kind is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src = "project-rules:\n  r:\n    callee-suffix: Repository\n    caller-suffix: Repository\n";
    try expectParseError(src, error.MissingProjectRuleKind, 2);
}

test "config: project rule missing suffixes is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src = "project-rules:\n  r:\n    kind: restricted-callers\n";
    try expectParseError(src, error.IncompleteRestrictedCallers, 2);
}

test "config: unknown project rule key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src = "project-rules:\n  r:\n    kind: restricted-callers\n    color: red\n";
    try expectParseError(src, error.UnknownProjectRuleKey, 4);
}

test "config: project rule property without a rule is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("project-rules:\n    kind: restricted-callers\n", error.BadIndent, 2);
}

test "config: four-space indent outside project rules is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("warn-on-existing-errors: true\n    - ts/no-console\n", error.BadIndent, 2);
}

test "config: project rule entry without colon is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("project-rules:\n  repository-isolation\n", error.MalformedProjectRuleEntry, 2);
}

test "config: top-level keys record presence" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("project-rules:\nwarn-on-existing-errors: false\n");
    defer cfg.deinit();
    try std.testing.expectEqual(true, cfg.present.project_rules);
    try std.testing.expectEqual(true, cfg.present.warn_on_existing_errors);
}

test "config: empty source records no presence" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("");
    defer cfg.deinit();
    try std.testing.expectEqual(false, cfg.present.project_rules);
    try std.testing.expectEqual(false, cfg.present.warn_on_existing_errors);
}

test "resolve: no configs yields defaults" {
    const r = try resolve(std.testing.allocator, null, null);
    try std.testing.expectEqual(@as(usize, 0), r.settings.len);
    try std.testing.expectEqual(@as(usize, 0), r.project_rules.len);
    try std.testing.expectEqual(false, r.warn_on_existing_errors);
}

test "resolve: global only passes through every key" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    const src =
        \\rules:
        \\  go:
        \\    no-panic:
        \\warn-on-existing-errors: true
        \\
    ;
    var g = try parseConfig(src);
    defer g.deinit();

    const r = try resolve(g.arena.allocator(), &g, null);
    try std.testing.expectEqual(@as(usize, 1), r.settings.len);
    try std.testing.expectEqualStrings("no-panic", r.settings[0].id);
    try std.testing.expectEqual(true, r.warn_on_existing_errors);
}

test "resolve: project empty rules key inherits global settings" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var g = try parseConfig("rules:\n  ts:\n    no-console:\n");
    defer g.deinit();
    var p = try parseConfig("rules:\n");
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(@as(usize, 1), r.settings.len);
    try std.testing.expectEqualStrings("no-console", r.settings[0].id);
}

test "resolve: omitted project keys fall through to global" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    const global_src =
        \\project-rules:
        \\  repository-isolation:
        \\    kind: restricted-callers
        \\    callee-suffix: Repository
        \\    caller-suffix: Repository
        \\
    ;
    var g = try parseConfig(global_src);
    defer g.deinit();
    var p = try parseConfig("warn-on-existing-errors: true\n");
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(@as(usize, 1), r.project_rules.len);
    try std.testing.expectEqualStrings("repository-isolation", r.project_rules[0].id);
    try std.testing.expectEqual(true, r.warn_on_existing_errors);
}

test "resolve: explicit project warn-on-existing-errors false overrides global true" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var g = try parseConfig("warn-on-existing-errors: true\n");
    defer g.deinit();
    var p = try parseConfig("warn-on-existing-errors: false\n");
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(false, r.warn_on_existing_errors);
}

test "resolve: project rules replace global project rules" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    const global_src =
        \\project-rules:
        \\  repo-only-through-service:
        \\    kind: restricted-callers
        \\    callee-suffix: Repository
        \\    caller-suffix: Service
        \\
    ;
    const project_src =
        \\project-rules:
        \\  no-domain-to-infra:
        \\    kind: import-boundary
        \\    from: src/domain
        \\    deny: src/infra
        \\
    ;
    var g = try parseConfig(global_src);
    defer g.deinit();
    var p = try parseConfig(project_src);
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(@as(usize, 1), r.project_rules.len);
    try std.testing.expectEqualStrings("no-domain-to-infra", r.project_rules[0].id);
}

test "selection: project raws need a project scope entry" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;
    const selectionRules = @import("../tests/sources/utils.zig").selectionRules;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = try selectionRules(arena.allocator());
    defer set.deinit();
    try set.upsertProject(.{ .id = "isolation", .source = "1" }, .project);
    try set.upsertProject(.{ .id = "boundaries", .source = "2" }, .project);

    var cfg = try parseConfig("rules:\n  project:\n    isolation:\n");
    defer cfg.deinit();
    applySelection(&set, try resolve(arena.allocator(), &cfg, null));

    try std.testing.expectEqual(@as(usize, 1), set.projectRaws().len);
    try std.testing.expectEqualStrings("isolation", set.projectRaws()[0].id);
}

test "selection: project scope never enables language rules" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;
    const selectionRules = @import("../tests/sources/utils.zig").selectionRules;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = try selectionRules(arena.allocator());
    defer set.deinit();

    var cfg = try parseConfig("rules:\n  project:\n    no-console:\n");
    defer cfg.deinit();
    applySelection(&set, try resolve(arena.allocator(), &cfg, null));

    try std.testing.expectEqual(@as(usize, 0), set.get(.ts).len);
}

test "selection: project scope enabled false prunes a project raw" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;
    const selectionRules = @import("../tests/sources/utils.zig").selectionRules;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = try selectionRules(arena.allocator());
    defer set.deinit();
    try set.upsertProject(.{ .id = "isolation", .source = "1" }, .project);
    try set.upsertProject(.{ .id = "boundaries", .source = "2" }, .project);

    var cfg = try parseConfig("rules:\n  project:\n    isolation:\n    boundaries:\n      enabled: false\n");
    defer cfg.deinit();
    applySelection(&set, try resolve(arena.allocator(), &cfg, null));

    try std.testing.expectEqual(@as(usize, 1), set.projectRaws().len);
    try std.testing.expectEqualStrings("isolation", set.projectRaws()[0].id);
}

test "resolve: project setting replaces the matching global rule" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var g = try parseConfig("rules:\n  go:\n    no-panic:\n      severity: warn\n");
    defer g.deinit();
    var p = try parseConfig("rules:\n  go:\n    no-panic:\n      enabled: false\n");
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(@as(usize, 1), r.settings.len);
    try std.testing.expectEqual(false, r.settings[0].enabled);
    try std.testing.expectEqual(@as(?lint.diagnostic.Severity, null), r.settings[0].severity);
}

test "resolve: unlisted rules inherit from global settings" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var g = try parseConfig("rules:\n  go:\n    no-panic:\n    max-nesting:\n");
    defer g.deinit();
    var p = try parseConfig("rules:\n  go:\n    max-nesting:\n      enabled: false\n");
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(@as(usize, 2), r.settings.len);
    try std.testing.expectEqualStrings("no-panic", r.settings[0].id);
    try std.testing.expectEqual(true, r.settings[0].enabled);
    try std.testing.expectEqualStrings("max-nesting", r.settings[1].id);
    try std.testing.expectEqual(false, r.settings[1].enabled);
}

test "resolve: project adds a new rule to the global settings" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var g = try parseConfig("rules:\n  go:\n    no-panic:\n");
    defer g.deinit();
    var p = try parseConfig("rules:\n  ts:\n    no-console:\n");
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(@as(usize, 2), r.settings.len);
    try std.testing.expectEqualStrings("no-panic", r.settings[0].id);
    try std.testing.expectEqual(@as(?language.Name, .ts), r.settings[1].lang);
    try std.testing.expectEqualStrings("no-console", r.settings[1].id);
}

test "resolve: project without rules key inherits global settings" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var g = try parseConfig("rules:\n  go:\n    no-panic:\n");
    defer g.deinit();
    var p = try parseConfig("warn-on-existing-errors: true\n");
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(@as(usize, 1), r.settings.len);
    try std.testing.expectEqualStrings("no-panic", r.settings[0].id);
    try std.testing.expectEqual(true, r.warn_on_existing_errors);
}

test "resolve: narrow ts entry overrides only the ts half of a global typescript entry" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var g = try parseConfig("rules:\n  typescript:\n    no-any:\n");
    defer g.deinit();
    var p = try parseConfig("rules:\n  ts:\n    no-any:\n      enabled: false\n");
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(@as(usize, 2), r.settings.len);
    try std.testing.expectEqual(@as(?language.Name, .ts), r.settings[0].lang);
    try std.testing.expectEqual(false, r.settings[0].enabled);
    try std.testing.expectEqual(@as(?language.Name, .tsx), r.settings[1].lang);
    try std.testing.expectEqual(true, r.settings[1].enabled);
}

test "resolve: project setting overrides a global project scope setting" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var g = try parseConfig("rules:\n  project:\n    isolation:\n");
    defer g.deinit();
    var p = try parseConfig("rules:\n  project:\n    isolation:\n      enabled: false\n");
    defer p.deinit();

    const r = try resolve(g.arena.allocator(), &g, &p);
    try std.testing.expectEqual(@as(usize, 1), r.settings.len);
    try std.testing.expectEqual(true, r.settings[0].project);
    try std.testing.expectEqual(false, r.settings[0].enabled);
}

test "rules: empty rules key yields no settings" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 0), cfg.settings.len);
}

test "rules: bare rule entry defaults to enabled" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  go:\n    no-panic:\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.settings.len);
    const s = cfg.settings[0];
    try std.testing.expectEqual(@as(?language.Name, .go), s.lang);
    try std.testing.expectEqualStrings("no-panic", s.id);
    try std.testing.expectEqual(false, s.project);
    try std.testing.expectEqual(true, s.enabled);
    try std.testing.expectEqual(@as(?lint.diagnostic.Severity, null), s.severity);
    try std.testing.expectEqual(@as(usize, 0), s.exclude.len);
}

test "rules: enabled false is parsed" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  go:\n    max-nesting:\n      enabled: false\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.settings.len);
    try std.testing.expectEqual(false, cfg.settings[0].enabled);
}

test "rules: enabled true is parsed" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  go:\n    max-nesting:\n      enabled: true\n");
    defer cfg.deinit();
    try std.testing.expectEqual(true, cfg.settings[0].enabled);
}

test "rules: severity warn is parsed" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  go:\n    no-panic:\n      severity: warn\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(?lint.diagnostic.Severity, .warn), cfg.settings[0].severity);
}

test "rules: severity error is parsed" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  go:\n    no-panic:\n      severity: error\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(?lint.diagnostic.Severity, .@"error"), cfg.settings[0].severity);
}

test "rules: typescript expands to ts and tsx" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    const src =
        \\rules:
        \\  typescript:
        \\    simple-repositories:
        \\      exclude:
        \\        - 'test/**/*.ts'
        \\        - src/gen/**
        \\
    ;
    var cfg = try parseConfig(src);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 2), cfg.settings.len);
    try std.testing.expectEqual(@as(?language.Name, .ts), cfg.settings[0].lang);
    try std.testing.expectEqual(@as(?language.Name, .tsx), cfg.settings[1].lang);
    for (cfg.settings) |s| {
        try std.testing.expectEqualStrings("simple-repositories", s.id);
        try std.testing.expectEqual(@as(usize, 2), s.exclude.len);
        try std.testing.expectEqualStrings("test/**/*.ts", s.exclude[0]);
        try std.testing.expectEqualStrings("src/gen/**", s.exclude[1]);
    }
}

test "rules: zig scope yields a zig setting" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  zig:\n    no-panic:\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.settings.len);
    try std.testing.expectEqual(@as(?language.Name, .zig), cfg.settings[0].lang);
    try std.testing.expectEqualStrings("no-panic", cfg.settings[0].id);
}

test "rules: double-quoted exclude item is unquoted" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  go:\n    no-panic:\n      exclude:\n        - \"cmd/**\"\n");
    defer cfg.deinit();
    try std.testing.expectEqualStrings("cmd/**", cfg.settings[0].exclude[0]);
}

test "rules: property after exclude list ends the list" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    const src =
        \\rules:
        \\  go:
        \\    no-panic:
        \\      exclude:
        \\        - cmd/**
        \\      severity: warn
        \\
    ;
    var cfg = try parseConfig(src);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.settings[0].exclude.len);
    try std.testing.expectEqual(@as(?lint.diagnostic.Severity, .warn), cfg.settings[0].severity);
}

test "rules: project scope yields a project setting" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  project:\n    isolation:\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.settings.len);
    try std.testing.expectEqual(@as(?language.Name, null), cfg.settings[0].lang);
    try std.testing.expectEqual(true, cfg.settings[0].project);
    try std.testing.expectEqualStrings("isolation", cfg.settings[0].id);
}

test "rules: multiple scopes with comments and blank lines" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    const src =
        \\rules:
        \\  go:
        \\    no-panic:  # keep
        \\    max-nesting:
        \\      enabled: false
        \\
        \\  ts:
        \\    no-void:
        \\warn-on-existing-errors: true
        \\
    ;
    var cfg = try parseConfig(src);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 3), cfg.settings.len);
    try std.testing.expectEqualStrings("no-panic", cfg.settings[0].id);
    try std.testing.expectEqual(true, cfg.settings[0].enabled);
    try std.testing.expectEqualStrings("max-nesting", cfg.settings[1].id);
    try std.testing.expectEqual(false, cfg.settings[1].enabled);
    try std.testing.expectEqual(@as(?language.Name, .ts), cfg.settings[2].lang);
    try std.testing.expectEqualStrings("no-void", cfg.settings[2].id);
    try std.testing.expectEqual(true, cfg.warn_on_existing_errors);
}

test "rules: unknown scope is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  rust:\n", error.UnknownScope, 2);
}

test "rules: scope without colon is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go\n", error.UnknownScope, 2);
}

test "rules: unknown rule key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n    no-panic:\n      foo: bar\n", error.UnknownRuleKey, 4);
}

test "rules: invalid enabled value is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n    no-panic:\n      enabled: yes\n", error.InvalidEnabledValue, 4);
}

test "rules: invalid severity value is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n    no-panic:\n      severity: info\n", error.InvalidSeverityValue, 4);
}

test "rules: duplicate rule is rejected at the second occurrence" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src =
        \\rules:
        \\  go:
        \\    no-panic:
        \\    no-panic:
        \\      enabled: false
        \\
    ;
    try expectParseError(src, error.DuplicateRule, 4);
}

test "rules: typescript and ts overlap is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    const src =
        \\rules:
        \\  typescript:
        \\    no-any:
        \\  ts:
        \\    no-any:
        \\
    ;
    try expectParseError(src, error.DuplicateRule, 5);
}

test "rules: invalid rule id is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n    no.panic:\n", error.InvalidRuleId, 3);
}

test "rules: rule entry without colon is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n    no-panic\n", error.MalformedRuleEntry, 3);
}

test "rules: property without a rule is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n      enabled: false\n", error.BadIndent, 3);
}

test "rules: rule entry without a scope is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n    no-panic:\n", error.BadIndent, 2);
}

test "rules: exclude item without exclude key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n    no-panic:\n        - cmd/**\n", error.BadIndent, 4);
}

test "rules: inline content after rules key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules: go\n", error.ContentAfterKey, 1);
}

test "rules: inline content after scope key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go: no-panic\n", error.ContentAfterKey, 2);
}

test "rules: inline content after exclude key is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n    no-panic:\n      exclude: cmd/**\n", error.ContentAfterKey, 4);
}

test "rules: odd indent is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n   go:\n", error.BadIndent, 2);
}

test "rules: fix never is parsed" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  go:\n    no-panic:\n      fix: never\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(?lint.rule.FixMode, .never), cfg.settings[0].fix);
}

test "rules: fix unsafe-ok is parsed" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  go:\n    no-panic:\n      fix: unsafe-ok\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(?lint.rule.FixMode, .unsafe_ok), cfg.settings[0].fix);
}

test "rules: fix defaults to null" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  go:\n    no-panic:\n      severity: warn\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(?lint.rule.FixMode, null), cfg.settings[0].fix);
}

test "rules: fix is rejected on project scope" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  project:\n    repository-isolation:\n      fix: never\n", error.UnsupportedProjectFix, 4);
}

test "rules: invalid fix value is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  go:\n    no-panic:\n      fix: always\n", error.InvalidFixValue, 4);
}

test "config: max-matches-per-file defaults to absent" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("");
    defer cfg.deinit();
    try std.testing.expectEqual(false, cfg.present.max_matches_per_file);
}

test "config: parses top-level max-matches-per-file" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("max-matches-per-file: 50\n");
    defer cfg.deinit();
    try std.testing.expectEqual(true, cfg.present.max_matches_per_file);
    try std.testing.expectEqual(@as(u32, 50), cfg.max_matches_per_file);
}

test "config: rejects a non-numeric max-matches-per-file" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("max-matches-per-file: lots\n", error.InvalidMaxMatchesValue, 1);
}

test "rules: max-matches is carried on a language scope" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  ts:\n    no-as-any:\n      max-matches: 10\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(?u32, 10), cfg.settings[0].max_matches);
}

test "rules: max-matches zero disables the cap for the rule" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  project:\n    repository-isolation:\n      max-matches: 0\n");
    defer cfg.deinit();
    try std.testing.expectEqual(true, cfg.settings[0].project);
    try std.testing.expectEqual(@as(?u32, 0), cfg.settings[0].max_matches);
}

test "rules: max-matches defaults to null" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("rules:\n  ts:\n    no-as-any:\n      severity: warn\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(?u32, null), cfg.settings[0].max_matches);
}

test "rules: invalid max-matches value is rejected" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("rules:\n  ts:\n    no-as-any:\n      max-matches: -1\n", error.InvalidMaxMatchesValue, 4);
}

test "config: daemon-autostart defaults to absent" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("");
    defer cfg.deinit();
    try std.testing.expectEqual(false, cfg.present.daemon_autostart);
    try std.testing.expectEqual(false, cfg.daemon_autostart);
}

test "config: parses top-level daemon-autostart" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("daemon-autostart: true\n");
    defer cfg.deinit();
    try std.testing.expectEqual(true, cfg.present.daemon_autostart);
    try std.testing.expectEqual(true, cfg.daemon_autostart);
}

test "config: rejects a non-boolean daemon-autostart" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("daemon-autostart: yes\n", error.InvalidDaemonAutostartValue, 1);
}

test "config: resolve carries daemon-autostart with a default of false" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var global = try parseConfig("daemon-autostart: true\n");
    defer global.deinit();
    var project = try parseConfig("daemon-autostart: false\n");
    defer project.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const with_global = try resolve(arena.allocator(), &global, null);
    try std.testing.expectEqual(true, with_global.daemon_autostart);

    const overridden = try resolve(arena.allocator(), &global, &project);
    try std.testing.expectEqual(false, overridden.daemon_autostart);

    const without = try resolve(arena.allocator(), null, null);
    try std.testing.expectEqual(false, without.daemon_autostart);
}

test "config: cache defaults to absent" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("");
    defer cfg.deinit();
    try std.testing.expectEqual(false, cfg.present.cache);
    try std.testing.expectEqual(false, cfg.cache);
}

test "config: parses top-level cache" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var cfg = try parseConfig("cache: true\n");
    defer cfg.deinit();
    try std.testing.expectEqual(true, cfg.present.cache);
    try std.testing.expectEqual(true, cfg.cache);
}

test "config: rejects a non-boolean cache" {
    const expectParseError = @import("../tests/sources/matchers.zig").expectParseError;

    try expectParseError("cache: sometimes\n", error.InvalidCacheValue, 1);
}

test "config: resolve carries cache with a default of false" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var global = try parseConfig("cache: true\n");
    defer global.deinit();
    var project = try parseConfig("cache: false\n");
    defer project.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const with_global = try resolve(arena.allocator(), &global, null);
    try std.testing.expectEqual(true, with_global.cache);

    const overridden = try resolve(arena.allocator(), &global, &project);
    try std.testing.expectEqual(false, overridden.cache);

    const without = try resolve(arena.allocator(), null, null);
    try std.testing.expectEqual(false, without.cache);
}

test "config: resolve carries max-matches-per-file with a default of 25" {
    const parseConfig = @import("../tests/sources/utils.zig").parseConfig;

    var global = try parseConfig("max-matches-per-file: 50\n");
    defer global.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const with_global = try resolve(arena.allocator(), &global, null);
    try std.testing.expectEqual(@as(u32, 50), with_global.max_matches_per_file);

    const without = try resolve(arena.allocator(), null, null);
    try std.testing.expectEqual(@as(u32, 25), without.max_matches_per_file);
}
