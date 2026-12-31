//! Which match a search gives: the longest of the leftmost, and the overlapping ones, held to
//! every pair of a start and an end tried one by one; and their work counted.
const std = @import("std");
const shakedown = @import("shakedown");
const grammar = @import("testing/grammar.zig");
const pikevm = @import("pikevm.zig");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");
const Syntax = @import("Syntax.zig");
const Limits = @import("Limits.zig");
const testing = std.testing;
const expect = shakedown.expect;
const gpa = testing.allocator;

const Span = Regex.Span;
const ecma: Syntax = .{ .dialect = .ecmascript };
/// The PikeVM alone.
const pikevm_alone: Limits = .{ .lazy_dfa = .fromRaw(0), .backtrack = .fromRaw(0), .onepass = .fromRaw(0) };

fn expectLongest(pattern: []const u8, haystack: []const u8, want: []const []const ?Span) !void {
    for ([_]Limits{ .{}, pikevm_alone }) |limits| for ([_]Syntax{ .{}, ecma }) |syntax| {
        var re = try Regex.compile(gpa, pattern, .{ .syntax = syntax, .limits = limits, .matching = .leftmost_longest });
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        errdefer std.debug.print("/{s}/ on {any}\n", .{ pattern, haystack });
        var spans = re.findAll(&cache, haystack, .{});
        for (want) |w| try expect.equal(w[0], try spans.next());
        try expect.equal(null, try spans.next());
        var groups = re.findAll(&cache, haystack, .{});
        for (want) |w| try expect.equalSlices(?Span, w, (try groups.nextCaptures()).?);
        try expect.equal(null, try groups.nextCaptures());
        try expect.equal(want.len > 0, try re.isMatch(&cache, haystack, .{}));
    };
}

test "the longest of the matches that start leftmost, with the preferred groups that match all of it" {
    try expectLongest("a|ab", "ab", &.{&.{.{ .start = 0, .end = 2 }}});
    // Leftmost before longest.
    try expectLongest("b|bcd|abc", "xabcd", &.{&.{.{ .start = 1, .end = 4 }}});
    // A lazy repetition reaches as far as it can.
    try expectLongest("<.*?>", "<a> <b>", &.{&.{.{ .start = 0, .end = 7 }}});
    // Of the ways to match "abc" whole the pattern prefers (a)(bc) to (ab)(c).
    try expectLongest("(a|ab)(c|bcd|bc)", "abc", &.{&.{ .{ .start = 0, .end = 3 }, .{ .start = 0, .end = 1 }, .{ .start = 1, .end = 3 } }});
    // Each match in turn.
    try expectLongest("a|ab|abc", "abcaba", &.{ &.{.{ .start = 0, .end = 3 }}, &.{.{ .start = 3, .end = 5 }}, &.{.{ .start = 5, .end = 6 }} });
}

test "replace, split and lookaround read the longest match" {
    var re = try Regex.compile(gpa, "(?=(a+))a|aab(?!c)", .{ .syntax = ecma, .matching = .leftmost_longest });
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    try expect.equal(@as(?Span, .{ .start = 1, .end = 4 }), try re.find(&cache, "xaabx", .{}));
    // Before a `c` only the first branch is left, and its lookahead's group is the run it saw.
    const groups = (try re.captures(&cache, "xaabc", .{})).?;
    try expect.equalSlices(?Span, &.{ .{ .start = 1, .end = 2 }, .{ .start = 1, .end = 3 } }, groups);

    var words = try Regex.compile(gpa, ",|, +", .{ .matching = .leftmost_longest });
    defer words.deinit();
    var other = try words.cache(gpa);
    defer other.deinit();
    var buffer: [16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try expect.equal(2, try words.replace(&other, &out, "a,  b, c", .{ .literal = ";" }, .{}));
    try testing.expectEqualStrings("a;b;c", out.buffered());
    var pieces = words.split(&other, "a,  b", .{});
    try testing.expectEqualStrings("a", (try pieces.next()).?.text.?);
    try testing.expectEqualStrings("b", (try pieces.next()).?.text.?);
    try expect.equal(null, try pieces.next());
}

test "a set's longest match is the lowest pattern's of those that reach as far" {
    for ([_]Limits{ .{}, pikevm_alone }) |limits| {
        var set = try Set.compile(gpa, &.{ "if", "[a-z]+", "\\w+", "i(f)(x)?" }, .{ .matching = .leftmost_longest, .groups = true, .limits = limits });
        defer set.deinit();
        var cache = try set.cache(gpa);
        defer cache.deinit();
        var it = set.findAll(&cache, "if ifs x9", .{});
        for ([_]struct { u32, Span }{ .{ 0, .{ .start = 0, .end = 2 } }, .{ 1, .{ .start = 3, .end = 6 } }, .{ 2, .{ .start = 7, .end = 9 } } }) |want| {
            const m = (try it.next()).?;
            try expect.equal(want[0], set.pattern(m).raw());
            try expect.equal(want[1], m.span);
            try expect.equal(@as(?Span, want[1]), set.groups(&cache, "if ifs x9", m)[0]);
        }
        try expect.equal(null, try it.next());
    }
}

test "overlapping matches: at each end the longest, in the order of their ends, starts and patterns" {
    var re = try Regex.compile(gpa, "a+|ba", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    var it = re.overlapping(&cache, "aabaa", .{});
    for ([_]Span{ .{ .start = 0, .end = 1 }, .{ .start = 0, .end = 2 }, .{ .start = 2, .end = 4 }, .{ .start = 3, .end = 5 } }) |want| {
        try expect.equal(@as(?Span, want), try it.next());
    }
    try expect.equal(null, try it.next());
    try expect.equal(null, try it.next());

    var set = try Set.compile(gpa, &.{ "c", "bc", "abc|c", "b" }, .{ .groups = true });
    defer set.deinit();
    var set_cache = try set.cache(gpa);
    defer set_cache.deinit();
    var each = set.overlapping(&set_cache, "abc", .{});
    for ([_]struct { u32, usize }{ .{ 3, 1 }, .{ 2, 0 }, .{ 1, 1 }, .{ 0, 2 } }) |want| {
        const m = (try each.next()).?;
        try expect.equal(want[0], set.pattern(m).raw());
        try expect.equal(want[1], m.span.start);
        // Asked inside the loop: no search.
        try expect.equal(@as(?Span, m.span), set.groups(&set_cache, "abc", m)[0]);
    }
    try expect.equal(null, try each.next());
}

/// The haystack and pattern of a case, and every span of the haystack a pattern of it covers.
const Tried = struct {
    a: std.mem.Allocator,
    haystack: []const u8,
    patterns: []const []const u8,
    syntax: Syntax,
    /// Pattern × start × end.
    covers: []bool,

    fn draw(a: std.mem.Allocator, case: *shakedown.Case, count: usize) !?Tried {
        const s = case.source;
        const syntaxes = [_]Syntax{ .{}, .{ .multi_line = true }, .{ .unicode = false, .utf8 = false }, ecma, .{ .dialect = .ecmascript, .multi_line = true } };
        const syntax = syntaxes[shakedown.gen.intRange(s, usize, 0, syntaxes.len - 1)];
        const patterns = try a.alloc([]const u8, count);
        // A set takes no lookaround.
        const lookaround = count == 1 and syntax.dialect == .ecmascript and shakedown.gen.boolean(s);
        for (patterns) |*p| {
            var out: std.ArrayList(u8) = .empty;
            if (lookaround) try grammar.writeLookaround(s, &out, a, 3) else try grammar.write(s, &out, a, 3);
            p.* = out.items;
        }
        var haystack: std.ArrayList(u8) = .empty;
        const units = [_][]const u8{ "a", "b", "a", "b", " ", "\n", "\u{e9}" };
        for (0..shakedown.gen.intRange(s, usize, 0, 7)) |_| try haystack.appendSlice(a, units[shakedown.gen.intRange(s, usize, 0, units.len - 1)]);
        const h = haystack.items;
        for (patterns) |p| case.note("/{s}/", .{p});
        case.note("{any} on {any}", .{ syntax, h });
        const width = h.len + 1;
        const covers = try a.alloc(bool, count * width * width);
        @memset(covers, false);
        for (patterns, 0..) |p, i| {
            var re = Regex.compile(case.gpa, p, .{ .syntax = syntax }) catch |err| switch (err) {
                error.TooLarge => return null,
                else => return err,
            };
            defer re.deinit();
            var cache = try re.cache(case.gpa);
            defer cache.deinit();
            for (0..width) |start| for (start..width) |end| {
                covers[(i * width + start) * width + end] = try re.isMatch(&cache, h, .{ .span = .{ .start = start, .end = end }, .anchored = .both });
            };
        }
        return .{ .a = a, .haystack = h, .patterns = patterns, .syntax = syntax, .covers = covers };
    }

    fn matches(t: *const Tried, pattern: usize, start: usize, end: usize) bool {
        const width = t.haystack.len + 1;
        return t.covers[(pattern * width + start) * width + end];
    }

    const Found = struct { pattern: u32, span: Span };

    /// The longest match that starts leftmost at `from` or later, of the lowest pattern.
    fn longest(t: *const Tried, from: usize) ?Found {
        for (from..t.haystack.len + 1) |start| {
            var end = t.haystack.len + 1;
            while (end > start) {
                end -= 1;
                // safe: a case has at most three patterns
                for (0..t.patterns.len) |p| if (t.matches(p, start, end)) return .{ .pattern = @intCast(p), .span = .{ .start = start, .end = end } };
            }
        }
        return null;
    }

    /// For each end, start and pattern in that order, the first start of each pattern.
    fn overlapping(t: *const Tried) ![]const Found {
        var out: std.ArrayList(Found) = .empty;
        const seen = try t.a.alloc(bool, t.patterns.len);
        for (0..t.haystack.len + 1) |end| {
            @memset(seen, false);
            for (0..end + 1) |start| for (seen, 0..) |*s, p| {
                if (s.* or !t.matches(p, start, end)) continue;
                s.* = true;
                try out.append(t.a, .{ .pattern = @intCast(p), .span = .{ .start = start, .end = end } }); // safe: as above
            };
        }
        return out.items;
    }
};

fn anyPattern(_: void, case: *shakedown.Case) !void {
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const t = try Tried.draw(state.allocator(), case, 1) orelse return;
    const h = t.haystack;
    for ([_]Limits{ .{}, .{ .lazy_dfa = .fromRaw(2 << 10) }, pikevm_alone }) |limits| {
        var re = Regex.compile(case.gpa, t.patterns[0], .{ .syntax = t.syntax, .limits = limits, .matching = .leftmost_longest }) catch |err| switch (err) {
            error.TooLarge => return,
            else => return err,
        };
        defer re.deinit();
        var cache = try re.cache(case.gpa);
        defer cache.deinit();
        for (0..h.len + 1) |from| {
            const want: ?Span = if (t.longest(from)) |f| f.span else null;
            const options: Regex.SearchOptions = .{ .span = .{ .start = from, .end = h.len } };
            try expect.equal(want, try re.find(&cache, h, options));
            const groups = try re.captures(&cache, h, options);
            try expect.equal(want, if (groups) |g| g[0] else null);
        }
        var it = re.overlapping(&cache, h, .{});
        for (try t.overlapping()) |want| try expect.equal(@as(?Span, want.span), try it.next());
        try expect.equal(null, try it.next());
    }
}

test "fuzz: the longest match and the overlapping ones are what every start and end tried one by one say" {
    try shakedown.check(gpa, {}, anyPattern, .{ .cases = 2000, .seed = 0x10e6 });
}

fn anyEarliest(_: void, case: *shakedown.Case) !void {
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const t = try Tried.draw(state.allocator(), case, 1) orelse return;
    const h = t.haystack;
    for ([_]Limits{ .{}, .{ .lazy_dfa = .fromRaw(2 << 10) }, pikevm_alone }) |limits| {
        var re = Regex.compile(case.gpa, t.patterns[0], .{ .syntax = t.syntax, .limits = limits }) catch |err| switch (err) {
            error.TooLarge => return,
            else => return err,
        };
        defer re.deinit();
        var cache = try re.cache(case.gpa);
        defer cache.deinit();
        for (0..h.len + 1) |from| for (from..h.len + 1) |to| {
            var anywhere: ?usize = null;
            var anchored: ?usize = null;
            var end = to + 1;
            while (end > from) {
                end -= 1;
                if (t.matches(0, from, end)) anchored = end;
                for (from..end + 1) |start| if (t.matches(0, start, end)) {
                    anywhere = end;
                };
            }
            const span: Span = .{ .start = from, .end = to };
            try expect.equal(anywhere, try re.earliestEnd(&cache, h, .{ .span = span }));
            try expect.equal(anchored, try re.earliestEnd(&cache, h, .{ .span = span, .anchored = .start }));
            try expect.equal(if (t.matches(0, from, to)) to else null, try re.earliestEnd(&cache, h, .{ .span = span, .anchored = .both }));
        };
    }
}

test "fuzz: the earliest end is the least of those every start and end tried one by one have" {
    try shakedown.check(gpa, {}, anyEarliest, .{ .cases = 2000, .seed = 0xea1e });
}

test "a match is first certain where one ends, on every path" {
    const cases = [_]struct { []const u8, []const u8, ?usize, Syntax }{
        .{ "a+", "baaa", 2, .{} },
        .{ "abc|a", "abc", 1, .{} },
        // The match that ends first starts after the one that is found.
        .{ "a.*z|b", "abz", 2, .{} },
        .{ "", "abc", 0, .{} },
        .{ "abc", "xxabcabc", 5, .{} },
        .{ "a+$", "aaba", 4, .{} },
        .{ "\\w+foo", "a b.xxfoofoo", 9, .{} },
        .{ "x", "abc", null, .{} },
        .{ "a(?=b)|b", "xab", 2, ecma },
        .{ "(?<=a)b*", "xa", 2, ecma },
    };
    for (cases) |case| for ([_]Limits{ .{}, pikevm_alone }) |limits| {
        errdefer std.debug.print("/{s}/ on {s}\n", .{ case[0], case[1] });
        var re = try Regex.compile(gpa, case[0], .{ .syntax = case[3], .limits = limits });
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        try expect.equal(case[2], try re.earliestEnd(&cache, case[1], .{}));
    };
}

test "an empty match inside a code point does not hide the one that ends first" {
    // `\B` holds inside the two bytes of "é" where bytes are read, but no match is there; `x.*y`
    // goes on past it, and the empty match at 4, between "a" and "b", ends before its `y`.
    for ([_]Limits{ .{}, pikevm_alone }) |limits| {
        var re = try Regex.compile(gpa, "x.*y|(?-u:\\B)", .{ .limits = limits });
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        const text = "x\u{e9}aby";
        var least: ?usize = null;
        for (0..text.len + 1) |end| for (0..end + 1) |start| {
            if (least == null and try re.isMatch(&cache, text, .{ .span = .{ .start = start, .end = end }, .anchored = .both })) least = end;
        };
        try expect.equal(least, try re.earliestEnd(&cache, text, .{}));
    }
}

fn anySet(_: void, case: *shakedown.Case) !void {
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const t = try Tried.draw(state.allocator(), case, shakedown.gen.intRange(case.source, usize, 1, 3)) orelse return;
    const h = t.haystack;
    for ([_]Limits{ .{}, pikevm_alone }) |limits| {
        var set = Set.compile(case.gpa, t.patterns, .{ .syntax = t.syntax, .limits = limits, .matching = .leftmost_longest }) catch |err| switch (err) {
            // Unsupported: a set takes no lookaround, which the grammar writes.
            error.TooLarge, error.Unsupported => return,
            else => return err,
        };
        defer set.deinit();
        var cache = try set.cache(case.gpa);
        defer cache.deinit();
        for (0..h.len + 1) |from| {
            const got = try set.first(&cache, h, .{ .span = .{ .start = from, .end = h.len } });
            const want = t.longest(from);
            try expect.equal(want == null, got == null);
            if (want) |w| {
                try expect.equal(w.span, got.?.span);
                try expect.equal(w.pattern, set.pattern(got.?).raw());
            }
        }
        var it = set.overlapping(&cache, h, .{});
        for (try t.overlapping()) |want| {
            const m = (try it.next()).?;
            try expect.equal(want.span, m.span);
            try expect.equal(want.pattern, set.pattern(m).raw());
        }
        try expect.equal(null, try it.next());
    }
}

test "fuzz: a set's longest match and overlapping ones are what every start and end of each pattern say" {
    try shakedown.check(gpa, {}, anySet, .{ .cases = 1500, .seed = 0x5e71 });
}

// The linear bounds, counted.

const hard = [_]struct { pattern: []const u8, syntax: Syntax = .{} }{
    .{ .pattern = "(a*)*b" },
    .{ .pattern = "(a|aa)+" },
    .{ .pattern = "(?:a?){32}a{32}" },
    .{ .pattern = "(a*)*b", .syntax = ecma },
    .{ .pattern = "((a|)*)*", .syntax = ecma },
};

test "the longest match is linear work: the preferred one's, and the span read once more" {
    const text = shakedown.corpus.repeat("a", 16 * 1024);
    for (hard) |case| for ([_]Limits{ .{}, pikevm_alone }) |limits| {
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        var re = try Regex.compile(gpa, case.pattern, .{ .syntax = case.syntax, .limits = limits, .matching = .leftmost_longest });
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        const threads = pikevm.sizes(&re.nfa).threads;
        for ([_]usize{ 4 * 1024, 16 * 1024 }) |n| {
            _ = try re.find(&cache, text[0..n], .{});
            var work = cache.pike.visited;
            if (cache.lazy) |l| work += l.visited;
            if (cache.reverse) |l| work += l.visited;
            if (cache.longest) |l| work += l.visited;
            if (cache.back) |b| work += b.explored;
            // Two passes of the PikeVM, each a thread twice a position; three of a lazy DFA, each a byte
            // read and at worst a closure built; and the backtracker's, a thread a position.
            try testing.expect(work <= (2 * 2 + 3 + 1) * threads * (n + 1) + 3 * n);
        }
    };
}

test "the overlapping matches are one pass, however many there are" {
    const text = shakedown.corpus.repeat("a", 4 * 1024);
    for (hard) |case| {
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        var re = try Regex.compile(gpa, case.pattern, .{ .syntax = case.syntax });
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        var it = re.overlapping(&cache, text, .{});
        var found: usize = 0;
        while (try it.next()) |_| found += 1;
        try testing.expect(found <= text.len + 1);
        try testing.expect(cache.pike.visited <= 2 * pikevm.sizes(&re.nfa).threads * (text.len + 1));
    }
}

test "a cache for longest matches is what Limits.cache bounds, to the byte" {
    var re = try Regex.compile(gpa, "(a)|ab", .{ .matching = .leftmost_longest });
    defer re.deinit();
    var plain = try Regex.compile(gpa, "(a)|ab", .{});
    defer plain.deinit();
    // The store of one more lazy DFA, for those who ask alone.
    try expect.equal(re.stepper.?.bytes(), re.cacheBytes() - plain.cacheBytes());
    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    var cache = try re.cache(counting.allocator());
    defer cache.deinit();
    try expect.equal(re.cacheBytes(), counting.allocated_bytes);
    try expect.failure(error.TooLarge, Regex.compile(gpa, "(a)|ab", .{ .matching = .leftmost_longest, .limits = .{ .cache = .fromRaw(re.cacheBytes() - 1) } }));
    try testing.checkAllAllocationFailures(gpa, cacheAndFree, .{&re});
}

fn cacheAndFree(a: std.mem.Allocator, re: *const Regex) !void {
    var cache = try re.cache(a);
    cache.deinit();
}
