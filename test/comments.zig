const std = @import("std");
const json5 = @import("json5");

const allocator = std.testing.allocator;

/// Writes every token as text followed by a space, joining partial tokens.
/// Feeds `rest` to the scanner in chunks of `chunk_len` bytes as it asks for more input.
fn writeTokens(
    writer: *std.Io.Writer,
    scanner: *json5.Scanner,
    rest: []const u8,
    chunk_len: usize,
) !void {
    var remaining = rest;
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.BufferUnderrun => {
                if (remaining.len == 0) {
                    scanner.endInput();
                } else {
                    const len = @min(chunk_len, remaining.len);
                    scanner.feedInput(remaining[0..len]);
                    remaining = remaining[len..];
                }
                continue;
            },
            else => |other_err| return other_err,
        };
        switch (token) {
            .partial_number, .partial_string => |slice| try writer.writeAll(slice),
            .number, .string, .identifier_name => |slice| try writer.print("{s} ", .{slice}),
            .end_of_document => return,
            else => try writer.print("{s} ", .{@tagName(token)}),
        }
    }
}

const Expected = union(enum) {
    tokens: []const u8,
    err: json5.Error,
};

fn check(expected: Expected, scanner: *json5.Scanner, rest: []const u8, chunk_len: usize) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const result = writeTokens(&out.writer, scanner, rest, chunk_len);
    switch (expected) {
        .tokens => |tokens| {
            try result;
            try std.testing.expectEqualStrings(tokens, std.mem.trimEnd(u8, out.written(), " "));
        },
        .err => |err| try std.testing.expectError(err, result),
    }
}

/// Checks `input` as a single complete slice.
fn expectComplete(expected: Expected, input: []const u8) !void {
    errdefer std.debug.print("complete input: {s}\n", .{input});
    var scanner: json5.Scanner = .initCompleteInput(allocator, input);
    defer scanner.deinit();
    try check(expected, &scanner, "", 0);
}

/// Checks `input` as a single complete slice, and streamed with every possible chunk size.
/// Streaming does not support splitting unquoted keys, so `input` must not contain any.
fn expectAll(expected: Expected, input: []const u8) !void {
    try expectComplete(expected, input);
    for (1..input.len + 1) |chunk_len| {
        errdefer std.debug.print("chunk size {d}: {s}\n", .{ chunk_len, input });
        var scanner: json5.Scanner = .initStreaming(allocator);
        defer scanner.deinit();
        try check(expected, &scanner, input, chunk_len);
    }
}

fn expectTokens(tokens: []const u8, input: []const u8) !void {
    try expectAll(.{ .tokens = tokens }, input);
}

fn expectError(err: json5.Error, input: []const u8) !void {
    try expectAll(.{ .err = err }, input);
}

test "comments around a top-level value" {
    try expectTokens("null", "// comment\nnull");
    try expectTokens("null", "null // comment");
    try expectTokens("null", "null // comment\n");
    try expectTokens("null", "/* comment */ null");
    try expectTokens("null", "null /* comment */");
    try expectTokens("null", "/* a */ // b\n /* c */ null // d\n /* e */");
}

test "comments directly next to a value" {
    try expectTokens("true", "/**/true//");
    try expectTokens("12", "/**/12/**/");
    try expectTokens("0", "0//");
    try expectTokens("1.5", "1.5/**/");
    try expectTokens("1e5", "1e5/**/");
    try expectTokens("text", "/**/\"text\"/**/");
}

test "comments in arrays" {
    try expectTokens("array_begin array_end", "[/* comment */]");
    try expectTokens("array_begin array_end", "[// comment\n]");
    try expectTokens("array_begin false array_end", "[false // comment\n]");
    try expectTokens("array_begin false array_end", "[false /* comment */]");
    try expectTokens("array_begin 1 2 array_end", "[1/**/,/**/2/**/,/**/]");
}

test "comments in objects" {
    try expectTokens("object_begin object_end", "{/* comment */}");
    try expectTokens("object_begin object_end", "{// comment\n}");
    try expectTokens(
        "object_begin a 1 b 2 object_end",
        "{/**/\"a\"/**/:/**/1/**/,/**/\"b\"//\n://\n2//\n,//\n}",
    );
}

test "comments around unquoted keys" {
    const expected: Expected = .{ .tokens = "object_begin a 1 b 2 object_end" };
    try expectComplete(expected, "{/**/a/**/:/**/1,/**/b/**/:2}");
    try expectComplete(expected, "{//\na//\n:1,//\nb //\n:2}");
}

test "comment markers in strings are content" {
    try expectTokens("This // is not a comment", "\"This // is not a comment\"");
    try expectTokens("This /* is */ text", "\"This /* is */ text\"");
}

test "asterisks and slashes in block comments" {
    try expectTokens("true", "/**/true");
    try expectTokens("true", "/***/true");
    try expectTokens("true", "/****/true");
    try expectTokens("true", "/* ** * / // **/true");
    try expectTokens("true", "/*/ still open */true");
    try expectTokens("true", "/*\n*\n/\n*/true");
    try expectTokens("true", "/* *\u{e9}/ */true");
}

test "block comments do not nest" {
    try expectTokens("true", "/* /* */ true");
    try expectError(error.SyntaxError, "/* /* */ */ true");
}

test "line comment terminators" {
    try expectTokens("true", "// comment\ntrue");
    try expectTokens("true", "// comment\rtrue");
    try expectTokens("true", "// comment\r\ntrue");
    try expectTokens("true", "// comment\u{2028}true");
    try expectTokens("true", "// comment\u{2029}true");
    // These share leading bytes with U+2028, but do not end the line.
    try expectTokens("true", "// \u{2027} \u{202a} \u{20ac} null\ntrue");
    try expectTokens("true", "// /* \ntrue");
}

test "non-ASCII comments" {
    try expectTokens("true", "/* \u{e9} \u{20ac} \u{2028} \u{1f600} */true");
    try expectTokens("true", "true // \u{e9} \u{20ac} \u{1f600}");
}

test "invalid UTF-8 in comments" {
    const invalid = [_][]const u8{
        "\x80", // Unexpected continuation byte.
        "\xff", // Never valid.
        "\xc0\x80", // Overlong.
        "\xe2\x80 ", // Missing continuation byte.
        "\xed\xa0\x80", // Surrogate half.
        "\xf4\x90\x80\x80", // Too large.
    };
    inline for (invalid) |bytes| {
        try expectError(error.SyntaxError, "/*" ++ bytes ++ "*/true");
        try expectError(error.SyntaxError, "//" ++ bytes ++ "\ntrue");
    }
    // Cut off in the middle of a code point.
    try expectError(error.UnexpectedEndOfInput, "true //\xe2\x80");
}

test "malformed comments" {
    try expectError(error.SyntaxError, "/ true");
    try expectError(error.SyntaxError, "/a");
    try expectError(error.SyntaxError, "true / / comment");
    try expectError(error.SyntaxError, "[1 / 2]");
    try expectError(error.SyntaxError, "# comment\ntrue");
    // A comment separates tokens.
    try expectError(error.SyntaxError, "tr/**/ue");
    try expectError(error.SyntaxError, "1/**/2");
    try expectError(error.SyntaxError, "-/**/1");
}

test "unterminated comments" {
    try expectError(error.UnexpectedEndOfInput, "true /");
    try expectError(error.UnexpectedEndOfInput, "true /*");
    try expectError(error.UnexpectedEndOfInput, "true /* comment");
    try expectError(error.UnexpectedEndOfInput, "true /* comment *");
    try expectError(error.UnexpectedEndOfInput, "true /*/");
    try expectError(error.UnexpectedEndOfInput, "[true // ]");
}

test "only comments" {
    try expectError(error.UnexpectedEndOfInput, "// comment");
    try expectError(error.UnexpectedEndOfInput, "// comment\n");
    try expectError(error.UnexpectedEndOfInput, "/* comment */");
}

test "validate" {
    try std.testing.expect(try json5.validate(allocator, "/* a */ [1, /* b */ 2] // c"));
    try std.testing.expect(!try json5.validate(allocator, "[1, 2] /* a"));
}

test "parse a commented document" {
    const input =
        \\// Server settings
        \\{
        \\    /* Where to listen.
        \\     * Defaults to localhost. */
        \\    host: "http://example.com", // not a comment in the string
        \\    port /* tcp */ : 8080,
        \\    // Ignored: 1,
        \\    unknown: [1, /* 2, */ { "a": /**/ 3 }],
        \\    tags: [
        \\        "a", // first
        \\        /* "b", */
        \\        "c",
        \\    ],
        \\}
        \\// End
    ;
    const Config = struct { host: []const u8, port: u16, tags: []const []const u8 };
    const parsed = try json5.parseFromSlice(Config, allocator, input, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("http://example.com", parsed.value.host);
    try std.testing.expectEqual(8080, parsed.value.port);
    try std.testing.expectEqual(2, parsed.value.tags.len);
    try std.testing.expectEqualStrings("a", parsed.value.tags[0]);
    try std.testing.expectEqualStrings("c", parsed.value.tags[1]);
}

test "parse comments through a Reader" {
    var io_reader: std.Io.Reader = .fixed("/* a */ { \"b\": /* c */ [1, 2 /* d */] } // e");
    var reader: json5.Reader = .init(allocator, &io_reader);
    defer reader.deinit();

    const parsed = try json5.parseFromTokenSource(json5.Value, allocator, &reader, .{});
    defer parsed.deinit();

    const items = parsed.value.object.get("b").?.array.items;
    try std.testing.expectEqual(2, items.len);
    try std.testing.expectEqual(2, items[1].integer);
}

/// Scans `input` until it fails, and checks the reported position with every chunk size.
fn expectErrorPosition(line: u64, column: u64, input: []const u8) !void {
    for (1..input.len + 1) |chunk_len| {
        errdefer std.debug.print("chunk size {d}: {s}\n", .{ chunk_len, input });
        var diagnostics: json5.Diagnostics = .{};
        var scanner: json5.Scanner = .initStreaming(allocator);
        defer scanner.deinit();
        scanner.enableDiagnostics(&diagnostics);

        try check(.{ .err = error.SyntaxError }, &scanner, input, chunk_len);
        try std.testing.expectEqual(line, diagnostics.getLine());
        try std.testing.expectEqual(column, diagnostics.getColumn());
    }
}

test "diagnostics count lines in comments" {
    try expectErrorPosition(4, 3, "/* one\n * two\n */ // three\n  !");
    try expectErrorPosition(2, 4, "[1, // one\n2, !]");
    // Reported at the character after the `/`.
    try expectErrorPosition(1, 5, "[1 /2]");
}

test "diagnostics count a newline after an unquoted key" {
    var diagnostics: json5.Diagnostics = .{};
    var scanner: json5.Scanner = .initCompleteInput(allocator, "{a\n: !}");
    defer scanner.deinit();
    scanner.enableDiagnostics(&diagnostics);

    try check(.{ .err = error.SyntaxError }, &scanner, "", 0);
    try std.testing.expectEqual(2, diagnostics.getLine());
    try std.testing.expectEqual(3, diagnostics.getColumn());
}
