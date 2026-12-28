//! A haystack in pieces: the same matches as on the whole, wherever it is cut, within the window the
//! caller gives and in counted work.
const std = @import("std");
const shakedown = @import("shakedown");
const grammar = @import("testing/grammar.zig");
const pikevm = @import("pikevm.zig");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");
const Syntax = @import("Syntax.zig");
const testing = std.testing;
const expect = shakedown.expect;
const gpa = testing.allocator;

const Span = Regex.Span;
const ecma: Syntax = .{ .dialect = .ecmascript };

/// What one stream gave: its matches, each one's text and groups, and how it ended.
const Given = struct {
    spans: std.ArrayList(Span) = .empty,
    texts: std.ArrayList([]const u8) = .empty,
    groups: std.ArrayList(?Span) = .empty,
    too_small: bool = false,

    /// Everything `s` gives before it needs more, `false` once it stopped at the window.
    fn take(g: *Given, a: std.mem.Allocator, s: *Regex.Stream, options: Regex.StreamOptions) !bool {
        while (true) {
            const span = (s.next() catch |err| switch (err) {
                error.WindowTooSmall => {
                    g.too_small = true;
                    return false;
                },
            }) orelse return true;
            try g.spans.append(a, span);
            if (options.text) try g.texts.append(a, try a.dupe(u8, s.text()));
            if (options.groups) try g.groups.appendSlice(a, s.groups());
        }
    }

    /// `haystack` in the pieces `cuts` ends, in order, and what is left after the last.
    fn all(a: std.mem.Allocator, re: *const Regex, haystack: []const u8, cuts: []const usize, options: Regex.StreamOptions) !Given {
        var g: Given = .{};
        var s = try re.stream(testing.allocator, options);
        defer s.deinit();
        var from: usize = 0;
        for (cuts) |cut| {
            try s.feed(haystack[from..cut]);
            from = cut;
            if (!try g.take(a, &s, options)) return g;
        }
        try s.feed(haystack[from..]);
        s.finish();
        if (try g.take(a, &s, options)) try expect.equal(null, try s.next()) else try expect.failure(error.WindowTooSmall, s.next());
        return g;
    }
};

/// `pattern` over `haystack` whole, cut everywhere, and cut in two at each place.
fn expectCut(pattern: []const u8, syntax: Syntax, haystack: []const u8, want: []const Span) !void {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const a = state.allocator();
    var re = try Regex.compile(gpa, pattern, .{ .syntax = syntax });
    defer re.deinit();
    errdefer std.debug.print("/{s}/ on {any}\n", .{ pattern, haystack });
    try expect.equalSlices(Span, want, (try Given.all(a, &re, haystack, &.{}, .{})).spans.items);
    const every = try a.alloc(usize, haystack.len);
    for (every, 0..) |*cut, i| cut.* = i;
    try expect.equalSlices(Span, want, (try Given.all(a, &re, haystack, every, .{})).spans.items);
    for (0..haystack.len + 1) |cut| try expect.equalSlices(Span, want, (try Given.all(a, &re, haystack, &.{cut}, .{})).spans.items);
}

test "a match that spans pieces is found, and its place counts from the haystack's start" {
    try expectCut("hel+o", .{}, "say hello, helllo", &.{ .{ .start = 4, .end = 9 }, .{ .start = 11, .end = 17 } });
    try expectCut("a+", ecma, "aaaa", &.{.{ .start = 0, .end = 4 }});
    try expectCut("", .{}, "", &.{.{ .start = 0, .end = 0 }});
}

test "assertions see the pieces before and after" {
    try expectCut("\\bcat\\b", .{}, "concat cat cats cat", &.{ .{ .start = 7, .end = 10 }, .{ .start = 16, .end = 19 } });
    try expectCut("(?m)^b$", .{}, "ab\nb\nbb\nb", &.{ .{ .start = 3, .end = 4 }, .{ .start = 8, .end = 9 } });
    try expectCut("(?mR)^b$", .{}, "b\r\nb\r", &.{ .{ .start = 0, .end = 1 }, .{ .start = 3, .end = 4 } });
    try expectCut("^a|a$", .{}, "aaa", &.{ .{ .start = 0, .end = 1 }, .{ .start = 2, .end = 3 } });
    // U+00E9 is a letter and U+20AC none, each cut through its encoding.
    try expectCut("\\ba\\b", .{}, "\u{e9}a \u{20ac}a\u{20ac}", &.{.{ .start = 7, .end = 8 }});
    // U+10400 is a letter: cut after its third byte, it is not yet one.
    try expectCut("a\\b", .{}, "a\u{10400}a", &.{.{ .start = 5, .end = 6 }});
    try expectCut("a\\B", .{}, "a\u{10400}a", &.{.{ .start = 0, .end = 1 }});
    // An empty match is at every code point's edge, and inside none.
    try expectCut("b*", .{}, "\u{10400}", &.{ .{ .start = 0, .end = 0 }, .{ .start = 4, .end = 4 } });
    try expectCut("", .{}, "\u{20ac}a", &.{ .{ .start = 0, .end = 0 }, .{ .start = 3, .end = 3 }, .{ .start = 4, .end = 4 } });
    try expectCut("", ecma, "\u{20ac}a", &.{ .{ .start = 0, .end = 0 }, .{ .start = 3, .end = 3 }, .{ .start = 4, .end = 4 } });
}

test "a match is given once nothing after it can change it" {
    var re = try Regex.compile(gpa, "ab|c+", .{});
    defer re.deinit();
    var s = try re.stream(gpa, .{});
    defer s.deinit();
    try s.feed("xab");
    try expect.equal(null, try s.next());
    try s.feed("c");
    try expect.equal(@as(?Span, .{ .start = 1, .end = 3 }), try s.next());
    // More of the run may come.
    try expect.equal(null, try s.next());
    try s.feed("");
    try expect.equal(null, try s.next());
    s.finish();
    try expect.equal(@as(?Span, .{ .start = 3, .end = 4 }), try s.next());
    try expect.equal(null, try s.next());
    try expect.equal(null, try s.next());
}

test "a pattern held to the start has nothing left once it fails, and takes what follows" {
    var re = try Regex.compile(gpa, "\\Aab", .{});
    defer re.deinit();
    var s = try re.stream(gpa, .{ .window = .fromRaw(0) });
    defer s.deinit();
    for ([_][]const u8{ "xx", "ab", "ab" }) |piece| {
        try s.feed(piece);
        try expect.equal(null, try s.next());
    }
    s.finish();
    try expect.equal(null, try s.next());
    // Not the haystack's length: what cannot match is not read.
    try testing.expect(s.search.positions <= 2);
}

test "a match's text and groups, whatever pieces held it" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const a = state.allocator();
    var re = try Regex.compile(gpa, "(\\w+)=(\\d+)?;", .{});
    defer re.deinit();
    const haystack = "one=1; two=; three=33;";
    for (0..haystack.len + 1) |cut| {
        const got = try Given.all(a, &re, haystack, &.{cut}, .{ .text = true, .groups = true });
        try expect.equal(3, got.texts.items.len);
        for ([_][]const u8{ "one=1;", "two=;", "three=33;" }, got.texts.items) |want, text| try testing.expectEqualStrings(want, text);
        try expect.equalSlices(?Span, &.{
            .{ .start = 0, .end = 6 },   .{ .start = 0, .end = 3 },   .{ .start = 4, .end = 5 },
            .{ .start = 7, .end = 12 },  .{ .start = 7, .end = 10 },  null,
            .{ .start = 13, .end = 22 }, .{ .start = 13, .end = 18 }, .{ .start = 19, .end = 21 },
        }, got.groups.items);
    }
}

test "the window bounds what is read past a match, to the byte" {
    var re = try Regex.compile(gpa, "a(?:.*b)?", .{});
    defer re.deinit();
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const a = state.allocator();
    // The match "a" ends at 1; a longer one that the pattern prefers may still end at a `b`.
    for (0..6) |cut| {
        const fits = try Given.all(a, &re, "axxxx", &.{@min(cut, 5)}, .{ .window = .fromRaw(4) });
        try testing.expect(!fits.too_small);
        try expect.equalSlices(Span, &.{.{ .start = 0, .end = 1 }}, fits.spans.items);
        const past = try Given.all(a, &re, "axxxxx", &.{cut}, .{ .window = .fromRaw(4) });
        try testing.expect(past.too_small);
        try expect.equal(0, past.spans.items.len);
    }
    // A long match needs no more than the byte it may still grow by.
    var run = try Regex.compile(gpa, "x[a-z]+", .{});
    defer run.deinit();
    const long = "x" ++ "abcdefgh";
    try expect.equalSlices(Span, &.{.{ .start = 0, .end = 9 }}, (try Given.all(a, &run, long, &.{ 1, 2, 3 }, .{ .window = .fromRaw(1) })).spans.items);
    // Its text does.
    try testing.expect(!(try Given.all(a, &run, long, &.{ 1, 5 }, .{ .window = .fromRaw(9), .text = true })).too_small);
    try testing.expect((try Given.all(a, &run, long, &.{ 1, 5 }, .{ .window = .fromRaw(8), .text = true })).too_small);
}

test "lookaround is refused, and a haystack longer than positions count" {
    var look = try Regex.compile(gpa, "a(?=b)", .{ .syntax = ecma });
    defer look.deinit();
    try expect.failure(error.Unsupported, look.stream(gpa, .{}));
    var re = try Regex.compile(gpa, "a", .{});
    defer re.deinit();
    try expect.failure(error.OutOfMemory, re.stream(gpa, .{ .window = .fromRaw(std.math.maxInt(usize)) }));
    var s = try re.stream(gpa, .{});
    defer s.deinit();
    s.search.fed = std.math.maxInt(usize) - 2;
    try expect.failure(error.StreamTooLong, s.feed("aa"));
    try expect.failure(error.StreamTooLong, s.feed("aaa"));
    // Refused, it is as it was.
    try s.feed("a");
}

test "a set's stream gives each match's pattern, and its longest where asked" {
    var set = try Set.compile(gpa, &.{ "if", "[a-z]+", "\\d+" }, .{ .matching = .leftmost_longest });
    defer set.deinit();
    var s = try set.stream(gpa, .{ .text = true });
    defer s.deinit();
    const Want = struct { u32, []const u8 };
    var at: usize = 0;
    const wants = [_]Want{ .{ 0, "if" }, .{ 1, "iffy" }, .{ 2, "12" } };
    for ([_][]const u8{ "i", "f if", "fy 1", "2" }, 0..) |piece, i| {
        try s.feed(piece);
        if (i == 3) s.finish();
        while (try s.next()) |m| : (at += 1) {
            try expect.equal(wants[at][0], set.pattern(m).raw());
            try testing.expectEqualStrings(wants[at][1], s.text());
        }
    }
    try expect.equal(wants.len, at);
}

/// A haystack of few characters, some of them longer than a byte.
fn drawHaystack(s: anytype, a: std.mem.Allocator, most: usize) ![]const u8 {
    const units = [_][]const u8{ "a", "b", "a", "b", " ", "\n", "\r", "\u{e9}", "\u{20ac}", "\u{1f600}" };
    var out: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(s, usize, 0, most)) |_| try out.appendSlice(a, units[shakedown.gen.intRange(s, usize, 0, units.len - 1)]);
    return out.items;
}

/// Where to cut `len` bytes, in order; the same place may be cut twice.
fn drawCuts(s: anytype, a: std.mem.Allocator, len: usize) ![]const usize {
    const cuts = try a.alloc(usize, shakedown.gen.intRange(s, usize, 0, 6));
    for (cuts) |*cut| cut.* = shakedown.gen.intRange(s, usize, 0, len);
    std.mem.sort(usize, cuts, {}, std.sort.asc(usize));
    return cuts;
}

fn drawSyntax(s: anytype) Syntax {
    const syntaxes = [_]Syntax{ .{}, .{ .multi_line = true }, .{ .unicode = false, .utf8 = false }, ecma, .{ .dialect = .ecmascript, .multi_line = true } };
    return syntaxes[shakedown.gen.intRange(s, usize, 0, syntaxes.len - 1)];
}

fn anyCuts(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    var pattern: std.ArrayList(u8) = .empty;
    try grammar.write(s, &pattern, a, 3);
    const syntax = drawSyntax(s);
    const h = try drawHaystack(s, a, 14);
    const cuts = try drawCuts(s, a, h.len);
    const longest = shakedown.gen.boolean(s);
    case.note("/{s}/ {any} on {any} cut at {any}", .{ pattern.items, syntax, h, cuts });
    var re = Regex.compile(case.gpa, pattern.items, .{ .syntax = syntax, .matching = if (longest) .leftmost_longest else .leftmost_first }) catch |err| switch (err) {
        error.TooLarge => return,
        else => return err,
    };
    defer re.deinit();
    var cache = try re.cache(case.gpa);
    defer cache.deinit();
    var spans: std.ArrayList(Span) = .empty;
    var groups: std.ArrayList(?Span) = .empty;
    var it = re.findAll(&cache, h, .{});
    while (try it.nextCaptures()) |g| {
        try spans.append(a, g[0].?);
        try groups.appendSlice(a, g);
    }
    const options: Regex.StreamOptions = .{ .text = true, .groups = true };
    const got = try Given.all(a, &re, h, cuts, options);
    try testing.expect(!got.too_small);
    try expect.equalSlices(Span, spans.items, got.spans.items);
    try expect.equalSlices(?Span, groups.items, got.groups.items);
    for (spans.items, got.texts.items) |span, text| try testing.expectEqualStrings(h[span.start..span.end], text);
    // Without its slots, the start alone.
    try expect.equalSlices(Span, spans.items, (try Given.all(a, &re, h, cuts, .{})).spans.items);

    // In a small window it gives the first of them, and where it stops does not depend on the cuts.
    const window: usize = shakedown.gen.intRange(s, usize, 0, 6);
    const small: Regex.StreamOptions = .{ .window = .fromRaw(window), .text = shakedown.gen.boolean(s) };
    const one = try Given.all(a, &re, h, cuts, small);
    const other = try Given.all(a, &re, h, try drawCuts(s, a, h.len), small);
    try expect.equal(one.too_small, other.too_small);
    try expect.equalSlices(Span, one.spans.items, other.spans.items);
    try testing.expect(one.spans.items.len <= spans.items.len);
    try expect.equalSlices(Span, spans.items[0..one.spans.items.len], one.spans.items);
    if (!one.too_small) try expect.equal(spans.items.len, one.spans.items.len);
}

test "fuzz: a stream gives what findAll gives on the whole, with its groups and texts, over random cuts" {
    try shakedown.check(gpa, {}, anyCuts, .{ .cases = 4000, .seed = 0x57e4 });
}

fn anySetCuts(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    const patterns = try a.alloc([]const u8, shakedown.gen.intRange(s, usize, 1, 3));
    for (patterns) |*p| {
        var out: std.ArrayList(u8) = .empty;
        try grammar.write(s, &out, a, 3);
        p.* = out.items;
        case.note("/{s}/", .{p.*});
    }
    const syntax = drawSyntax(s);
    const h = try drawHaystack(s, a, 14);
    const cuts = try drawCuts(s, a, h.len);
    case.note("{any} on {any} cut at {any}", .{ syntax, h, cuts });
    var set = Set.compile(case.gpa, patterns, .{ .syntax = syntax, .matching = if (shakedown.gen.boolean(s)) .leftmost_longest else .leftmost_first }) catch |err| switch (err) {
        error.TooLarge => return,
        else => return err,
    };
    defer set.deinit();
    var cache = try set.cache(case.gpa);
    defer cache.deinit();
    var it = set.findAll(&cache, h, .{});
    var stream = try set.stream(case.gpa, .{ .text = true });
    defer stream.deinit();
    var from: usize = 0;
    for (0..cuts.len + 1) |i| {
        const to = if (i < cuts.len) cuts[i] else h.len;
        try stream.feed(h[from..to]);
        from = to;
        if (i == cuts.len) stream.finish();
        while (try stream.next()) |m| {
            const want = (try it.next()).?;
            try expect.equal(want.span, m.span);
            try expect.equal(set.pattern(want).raw(), set.pattern(m).raw());
            try testing.expectEqualStrings(h[want.span.start..want.span.end], stream.text());
        }
    }
    try expect.equal(null, try it.next());
}

test "fuzz: a set's stream gives what findAll gives on the whole, over random cuts" {
    try shakedown.check(gpa, {}, anySetCuts, .{ .cases = 2000, .seed = 0x5e7c });
}

test "a stream steps each position once, and once more for each match that ends on it" {
    const text = shakedown.corpus.repeat("a", 64 * 1024);
    for ([_]struct { pattern: []const u8, syntax: Syntax = .{} }{
        .{ .pattern = "(a*)*b" },
        .{ .pattern = "(a|aa)+" },
        .{ .pattern = "(?:a?){32}a{32}" },
        .{ .pattern = "\\baa\\B|b" },
        .{ .pattern = "(a*)*b", .syntax = ecma },
    }) |case| for ([_]usize{ 1, 1000, text.len }) |size| {
        errdefer std.debug.print("/{s}/ in pieces of {d}\n", .{ case.pattern, size });
        var re = try Regex.compile(gpa, case.pattern, .{ .syntax = case.syntax });
        defer re.deinit();
        var s = try re.stream(gpa, .{ .groups = true });
        defer s.deinit();
        var matches: u64 = 0;
        var from: usize = 0;
        while (from < text.len) {
            const to = @min(from + size, text.len);
            try s.feed(text[from..to]);
            from = to;
            while (try s.next()) |_| matches += 1;
        }
        s.finish();
        while (try s.next()) |_| matches += 1;
        // These take back no more than where a match ends.
        try testing.expect(s.search.positions <= text.len + 1 + (2 * (matches + 1)));
        try testing.expect(s.search.pike.visited <= 2 * pikevm.sizes(&re.nfa).threads * s.search.positions);
    };
}

test "bytes a match gives back are read again within the window, once for each match" {
    const window = 64;
    // A match at every `a`, each reading on for a `b` that never comes, to its line's end.
    const line = comptime (shakedown.corpus.repeat("a", window) ++ "\n");
    var re = try Regex.compile(gpa, "a(?:.*b)?", .{});
    defer re.deinit();
    var s = try re.stream(gpa, .{ .window = .fromRaw(window) });
    defer s.deinit();
    var matches: u64 = 0;
    for (0..32) |_| {
        try s.feed(line);
        while (try s.next()) |_| matches += 1;
    }
    s.finish();
    while (try s.next()) |_| matches += 1;
    try expect.equal(32 * window, matches);
    try testing.expect(s.search.positions <= (32 * line.len) + 1 + ((window + 1) * matches));
}

test "a stream allocates its threads and its window at its start, and nothing after" {
    var re = try Regex.compile(gpa, "(a)(b)?", .{});
    defer re.deinit();
    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    var s = try re.stream(counting.allocator(), .{ .window = .fromRaw(100) });
    defer s.deinit();
    const held = counting.allocated_bytes;
    var size = pikevm.sizes(&re.nfa);
    size.slots = 1;
    try expect.equal(size.bytes().? + 216, held);
    for (0..100) |_| {
        try s.feed("xxabxxxa");
        while (try s.next()) |_| {}
    }
    try expect.equal(held, counting.allocated_bytes);
    try testing.checkAllAllocationFailures(gpa, streamAndFree, .{&re});
}

fn streamAndFree(a: std.mem.Allocator, re: *const Regex) !void {
    var s = try re.stream(a, .{ .groups = true, .text = true });
    s.deinit();
}
