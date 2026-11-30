test "parity: character classes and question marks" {
    const expectMatcherParity = @import("../tests/git/parity.zig").expectMatcherParity;

    try expectMatcherParity("te[sm]?.ts\n[!a]x.ts\n[0-9]*.ts\n", &.{
        .{ .path = "tesa.ts" },
        .{ .path = "temz.ts" },
        .{ .path = "tes.ts" },
        .{ .path = "bx.ts" },
        .{ .path = "ax.ts" },
        .{ .path = "5foo.ts" },
        .{ .path = "afoo.ts" },
    });
}

test "parity: anchoring and double-star variants" {
    const expectMatcherParity = @import("../tests/git/parity.zig").expectMatcherParity;

    try expectMatcherParity("/top.ts\nsub/*.gen.ts\n**/deep/\na/**/b.ts\n", &.{
        .{ .path = "top.ts" },
        .{ .path = "x/top.ts" },
        .{ .path = "sub/a.gen.ts" },
        .{ .path = "sub/x/a.gen.ts" },
        .{ .path = "q/deep/f.ts" },
        .{ .path = "a/b.ts" },
        .{ .path = "a/m/n/b.ts" },
        .{ .path = "a/m/c.ts" },
    });
}

test "parity: last-match-wins with negations and escapes" {
    const expectMatcherParity = @import("../tests/git/parity.zig").expectMatcherParity;

    try expectMatcherParity("logs/*.ts\n!logs/keep.ts\n\\!bang.ts\nstar\\*.ts\n", &.{
        .{ .path = "logs/a.ts" },
        .{ .path = "logs/keep.ts" },
        .{ .path = "!bang.ts" },
        .{ .path = "bang.ts" },
        .{ .path = "star*.ts" },
        .{ .path = "starx.ts" },
    });
}

test "parity: walker matches git status with nested gitignore" {
    const expectWalkerParity = @import("../tests/git/parity.zig").expectWalkerParity;

    try expectWalkerParity(&.{
        .{ .path = ".gitignore", .data = "gen/\n" },
        .{ .path = "pkg/.gitignore", .data = "!gen/\n" },
        .{ .path = "gen/a.ts" },
        .{ .path = "pkg/gen/b.ts" },
        .{ .path = "ok.ts" },
    });
}

test "parity: a nested ignore file applies only inside its own directory" {
    const expectWalkerParity = @import("../tests/git/parity.zig").expectWalkerParity;

    try expectWalkerParity(&.{
        .{ .path = ".gitignore", .data = "*.gen.ts\n" },
        .{ .path = "src/.gitignore", .data = "!keep.gen.ts\nlocal.ts\n" },
        .{ .path = "src/keep.gen.ts" },
        .{ .path = "src/local.ts" },
        .{ .path = "src/other.ts" },
        .{ .path = "src2/.gitignore", .data = "other.ts\n" },
        .{ .path = "src2/keep.gen.ts" },
        .{ .path = "src2/local.ts" },
        .{ .path = "src2/other.ts" },
    });
}

test "parity: a repository can include a directory excluded by the built-in defaults" {
    const expectWalkerParity = @import("../tests/git/parity.zig").expectWalkerParity;

    try expectWalkerParity(&.{
        .{ .path = ".gitignore", .data = "!dist/\n" },
        .{ .path = "dist/bundle.ts" },
    });
}

test "parity: walker suppresses negations under excluded directories" {
    const expectWalkerParity = @import("../tests/git/parity.zig").expectWalkerParity;

    try expectWalkerParity(&.{
        .{ .path = ".gitignore", .data = "a/\n!a/b/keep.ts\n" },
        .{ .path = "a/b/keep.ts" },
        .{ .path = "a/b/drop.ts" },
        .{ .path = "ok.ts" },
    });
}

test "parity: walker subdirectory target consults ancestor gitignore" {
    const expectWalkerParityUnder = @import("../tests/git/parity.zig").expectWalkerParityUnder;

    try expectWalkerParityUnder(&.{
        .{ .path = ".gitignore", .data = "app/gen/\n*.skip.ts\n" },
        .{ .path = "app/gen/x.ts" },
        .{ .path = "app/a.skip.ts" },
        .{ .path = "app/nested/b.skip.ts" },
        .{ .path = "app/ok.ts" },
        .{ .path = "top.ts" },
    }, "app");
}

test "parity: walker built-in defaults mirror an explicit gitignore" {
    const expectWalkerParity = @import("../tests/git/parity.zig").expectWalkerParity;
    const gitignore = @import("git").ignore;

    try expectWalkerParity(&.{
        .{ .path = ".gitignore", .data = gitignore.default_patterns },
        .{ .path = "node_modules/x.ts" },
        .{ .path = "dist/y.ts" },
        .{ .path = "src/ok.ts" },
    });
}
