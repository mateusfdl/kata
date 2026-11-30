const diagnostic = @import("engine").diagnostic;

language: []const u8,
diagnostics: []const struct {
    rule_id: []const u8,
    language: []const u8,
    message: []const u8,
    range: diagnostic.Range,
    severity: []const u8,
    demoted: bool,
    fingerprint: []const u8,
    context: []const diagnostic.Context,
    fix: ?diagnostic.Fix,
    suggestions: []const diagnostic.Suggestion,
    capped: bool,
},
clean: bool,
