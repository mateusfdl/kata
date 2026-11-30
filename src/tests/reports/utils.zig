const build_options = @import("build_options");
const lint = @import("engine");

pub fn diagnostic(
    rule_id: []const u8,
    message: []const u8,
    range: lint.diagnostic.Range,
    severity: lint.diagnostic.Severity,
) lint.diagnostic.Diagnostic {
    return .{
        .rule_id = rule_id,
        .language = "ts",
        .message = message,
        .range = range,
        .severity = severity,
    };
}

pub fn noConsole(severity: lint.diagnostic.Severity, fingerprint: []const u8) lint.diagnostic.Diagnostic {
    var result = diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 4, .column = 2 },
        .end = .{ .line = 4, .column = 9 },
    }, severity);
    result.fingerprint = fingerprint;
    return result;
}

pub fn sarifDocument(comptime results: []const u8, comptime rules: []const u8) []const u8 {
    return "{\"version\":\"2.1.0\",\"$schema\":\"https://json.schemastore.org/sarif-2.1.0.json\"," ++
        "\"runs\":[{\"results\":[" ++ results ++ "]," ++
        "\"tool\":{\"driver\":{\"name\":\"kata\",\"semanticVersion\":\"" ++ build_options.version ++ "\"," ++
        "\"rules\":[" ++ rules ++ "]}}}]}\n";
}
