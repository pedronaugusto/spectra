//! The public engine: compile, is-match, find, captures and iteration; the PikeVM agreeing with
//! the test backtracker on any pattern and haystack; and its work counted linear on the patterns
//! that make a backtracker exponential.
const std = @import("std");
const shakedown = @import("shakedown");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");
const Limits = @import("Limits.zig");
const Syntax = @import("Syntax.zig");
const pikevm = @import("pikevm.zig");
const backtrack = @import("testing/backtrack.zig");
const bounded = @import("backtrack.zig");
const onepass = @import("onepass.zig");
const lazy = @import("lazy.zig");
const grammar = @import("testing/grammar.zig");
const testing = std.testing;
const expect = @import("shakedown").expect;
const fuzzing = @import("builtin").fuzz;
const gpa = testing.allocator;

const ecma: Syntax = .{ .dialect = .ecmascript };

fn compiled(pattern: []const u8, syntax: Syntax) !Regex {
    return Regex.compile(gpa, pattern, .{ .syntax = syntax });
}

test "is-match, find, captures and names" {
    var re = try compiled("(?<year>\\d{4})-(\\d{2})(x)?", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    try testing.expect(try re.isMatch(&cache, "on 2026-11 then", .{}));
    try testing.expect(!(try re.isMatch(&cache, "on 26-11", .{})));
    try expect.equal(@as(?Regex.Span, .{ .start = 3, .end = 10 }), (try re.find(&cache, "on 2026-11 then", .{})));
    try expect.equal(@as(u32, 4), re.captureCount());
    try expect.equal(@as(?u32, 1), re.captureIndex("year"));
    try expect.equal(@as(?u32, null), re.captureIndex("month"));
    // Every group's name in turn, and none past them.
    for ([_]?[]const u8{ null, "year", null, null, null }, 0..) |want, group| {
        const name = re.captureName(@intCast(group));
        if (want) |w| try testing.expectEqualStrings(w, name.?) else try expect.equal(null, name);
    }
    const groups = (try re.captures(&cache, "on 2026-11 then", .{})).?;
    try expect.equal(4, groups.len);
    try expect.equal(@as(?Regex.Span, .{ .start = 3, .end = 10 }), groups[0]);
    try expect.equal(@as(?Regex.Span, .{ .start = 3, .end = 7 }), groups[1]);
    try expect.equal(@as(?Regex.Span, .{ .start = 8, .end = 10 }), groups[2]);
    try expect.equal(@as(?Regex.Span, null), groups[3]);
}

test "a group's name may be any script's, and is found by its bytes" {
    var re = try compiled("(?<année>\\d{4})-(?<月>\\d{2})", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    try expect.equal(@as(?u32, 1), re.captureIndex("année"));
    try expect.equal(@as(?u32, 2), re.captureIndex("月"));
    var buffer: [16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    _ = try re.replace(&cache, &out, "2026-11", .{ .template = "${月}/${année}" }, .{});
    try testing.expectEqualStrings("11/2026", out.buffered());
}

test "a span of the haystack is searched, its assertions seeing the whole haystack" {
    var re = try compiled("^a|b$", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    // `^` holds at the haystack's start only, not the span's.
    try expect.equal(@as(?Regex.Span, null), (try re.find(&cache, "xab", .{ .span = .{ .start = 1, .end = 2 } })));
    try expect.equal(@as(?Regex.Span, .{ .start = 2, .end = 3 }), (try re.find(&cache, "xab", .{ .span = .{ .start = 1, .end = 3 } })));
    var anchored = try compiled("b", .{});
    defer anchored.deinit();
    var c2 = try anchored.cache(gpa);
    defer c2.deinit();
    try expect.equal(@as(?Regex.Span, null), (try anchored.find(&c2, "ab", .{ .anchored = .start })));
    try expect.equal(@as(?Regex.Span, .{ .start = 1, .end = 2 }), (try anchored.find(&c2, "ab", .{ .span = .{ .start = 1, .end = 2 }, .anchored = .start })));
}

fn expectAll(pattern: []const u8, syntax: Syntax, haystack: []const u8, want: []const [2]usize) !void {
    var re = try compiled(pattern, syntax);
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    var it = re.findAll(&cache, haystack, .{});
    var got: std.ArrayList([2]usize) = .empty;
    defer got.deinit(gpa);
    while (try it.next()) |m| try got.append(gpa, .{ m.start, m.end });
    errdefer std.debug.print("/{s}/ on \"{s}\": {any}\n", .{ pattern, haystack, got.items });
    try expect.equalSlices([2]usize, want, got.items);
}

test "every match in turn: an empty match right after another is passed over, and none splits a code point" {
    try expectAll("a*", .{}, "baaab", &.{ .{ 0, 0 }, .{ 1, 4 }, .{ 5, 5 } });
    try expectAll("|b", .{}, "abc", &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 }, .{ 3, 3 } });
    try expectAll("b|", .{}, "abc", &.{ .{ 0, 0 }, .{ 1, 2 }, .{ 3, 3 } });
    // U+2603 is three bytes: no empty match inside it.
    try expectAll("", .{}, "\u{2603}", &.{ .{ 0, 0 }, .{ 3, 3 } });
    try expectAll("", .{ .utf8 = false }, "\u{2603}", &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 }, .{ 3, 3 } });
    try expectAll("\\b", .{}, "ab cd", &.{ .{ 0, 0 }, .{ 2, 2 }, .{ 3, 3 }, .{ 5, 5 } });
    try expectAll("\\B", .{}, "\u{e9}", &.{});
    try expectAll("^", .{ .dialect = .ecmascript, .multi_line = true }, "a\u{2028}b\rc", &.{ .{ 0, 0 }, .{ 4, 4 }, .{ 6, 6 } });
    try expectAll("$", .{ .dialect = .ecmascript, .multi_line = true }, "a\u{2028}b", &.{ .{ 1, 1 }, .{ 5, 5 } });
    try expectAll("(?Rm)^", .{}, "a\r\nb\rc", &.{ .{ 0, 0 }, .{ 3, 3 }, .{ 5, 5 } });
}

test "every match in turn, anchored: each starts where the last ended, or the one covers the span" {
    for ([_]Syntax{ .{}, ecma }) |syntax| {
        var re = try compiled("a|ab|b*", syntax);
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        var next = re.findAll(&cache, "xaab", .{ .span = .{ .start = 1, .end = 4 }, .anchored = .start });
        try expect.equal(@as(?Regex.Span, .{ .start = 1, .end = 2 }), try next.next());
        try expect.equal(@as(?Regex.Span, .{ .start = 2, .end = 3 }), try next.next());
        try expect.equal(@as(?Regex.Span, .{ .start = 3, .end = 4 }), try next.next());
        // "ab" whole, by the second branch, and no empty match after it, which covers no span.
        var whole = re.findAll(&cache, "xaab", .{ .span = .{ .start = 2, .end = 4 }, .anchored = .both });
        try expect.equal(@as(?Regex.Span, .{ .start = 2, .end = 4 }), try whole.next());
        try expect.equal(null, try whole.next());
    }
}

test "every match in turn, anchored: the one after an empty match starts a character on, in Rust a byte" {
    for ([_]Syntax{ .{}, ecma }) |syntax| {
        var re = try compiled("(a*)", syntax);
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        // One, two, three and four bytes on.
        for ([_][]const u8{ "b", "\u{e9}", "\u{2603}", "\u{1f600}" }) |character| {
            var buffer: [8]u8 = undefined;
            const haystack = try std.mem.print(&buffer, "{s}a", .{character});
            const first: Regex.Span = .{ .start = 0, .end = 0 };
            // Rust's next search starts one byte on, where nothing matches inside a character.
            const ends = syntax.dialect == .rust and character.len > 1;
            const second: ?Regex.Span = if (ends) null else .{ .start = character.len, .end = haystack.len };
            var spans = re.findAll(&cache, haystack, .{ .anchored = .start });
            try expect.equal(@as(?Regex.Span, first), try spans.next());
            try expect.equal(second, try spans.next());
            var groups = re.findAll(&cache, haystack, .{ .anchored = .start });
            try expect.equal(@as(?Regex.Span, first), (try groups.nextCaptures()).?[1]);
            const after = try groups.nextCaptures();
            try expect.equal(second, if (after) |g| g[1] else null);
            // A span that ends inside the character holds no match past the first.
            if (character.len == 1) continue;
            var cut = re.findAll(&cache, haystack, .{ .span = .{ .start = 0, .end = 1 }, .anchored = .start });
            try expect.equal(@as(?Regex.Span, first), try cut.next());
            try expect.equal(null, try cut.next());
        }
    }
    // Where the haystack is bytes, a character is a byte.
    var bytes = try compiled("a*", .{ .utf8 = false });
    defer bytes.deinit();
    var cache = try bytes.cache(gpa);
    defer cache.deinit();
    var each = bytes.findAll(&cache, "\u{e9}a", .{ .anchored = .start });
    for ([_]Regex.Span{ .{ .start = 0, .end = 0 }, .{ .start = 1, .end = 1 }, .{ .start = 2, .end = 3 } }) |want| {
        try expect.equal(@as(?Regex.Span, want), try each.next());
    }
}

test "an anchored search for a literal reads the literal's length, whatever follows" {
    const haystack = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(haystack);
    @memset(haystack, 'a');
    @memcpy(haystack[haystack.len - 4 ..], "zzqx");
    @memcpy(haystack[100..104], "zzqx");
    // A literal of several bytes, and single bytes.
    for ([_]struct { pattern: []const u8, len: usize }{ .{ .pattern = "zzqx", .len = 4 }, .{ .pattern = "z", .len = 1 } }) |case| {
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        var re = try compiled(case.pattern, .{});
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        try expect.equal(null, try re.find(&cache, haystack, .{ .anchored = .start }));
        try expect.equal(.literal, cache.last);
        try expect.equal(case.len, cache.literal_window);
        try expect.equal(false, try re.isMatch(&cache, haystack, .{ .anchored = .start }));
        try expect.equal(case.len, cache.literal_window);
        // Where it is at the start, past it, and cut short by the span.
        const at: Regex.Span = .{ .start = 100, .end = haystack.len };
        try expect.equal(@as(?Regex.Span, .{ .start = 100, .end = 100 + case.len }), try re.find(&cache, haystack, .{ .span = at, .anchored = .start }));
        try expect.equal(null, try re.find(&cache, haystack, .{ .span = .{ .start = 99, .end = haystack.len }, .anchored = .start }));
        try expect.equal(null, try re.find(&cache, haystack, .{ .span = .{ .start = 100, .end = 99 + case.len }, .anchored = .start }));
        // Unanchored, it goes on to the first.
        try expect.equal(@as(?Regex.Span, .{ .start = 100, .end = 100 + case.len }), try re.find(&cache, haystack, .{}));
        try expect.equal(haystack.len, cache.literal_window);
    }
}

test "a class of surrogates alone compiles, and matches nothing" {
    for ([_]struct { pattern: []const u8, syntax: Syntax, want: ?Regex.Span }{
        .{ .pattern = "[\\uD800-\\uDBFF]", .syntax = ecma, .want = null },
        .{ .pattern = "[\\uD800-\\uDFFF]+a", .syntax = ecma, .want = null },
        .{ .pattern = "\\p{Surrogate}", .syntax = ecma, .want = null },
        .{ .pattern = "\\p{Cs}", .syntax = .{}, .want = null },
        // The rest of the pattern still matches, and so does a lookaround that denies the class.
        .{ .pattern = "a|\\p{Cs}", .syntax = .{}, .want = .{ .start = 0, .end = 1 } },
        .{ .pattern = "(?![\\uD800-\\uDBFF])\\u00e9", .syntax = ecma, .want = .{ .start = 1, .end = 3 } },
        .{ .pattern = "a(?=[\\uD800-\\uDBFF])", .syntax = ecma, .want = null },
    }) |case| {
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        var re = try compiled(case.pattern, case.syntax);
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        for ([_][]const u8{ "", "\xed\xa0\x80", "\xed\xb0\x80a" }) |haystack| {
            if (case.want == null) try expect.equal(null, try re.find(&cache, haystack, .{}));
        }
        const haystack = "a\u{e9}\u{d7ff}\u{e000}";
        try expect.equal(case.want, try re.find(&cache, haystack, .{}));
        try expect.equal(case.want != null, try re.isMatch(&cache, haystack, .{}));
    }
}

test "a class's first hyphens stand for themselves, and x's whitespace nowhere in it" {
    for ([_]struct { pattern: []const u8, haystack: []const u8, want: ?Regex.Span }{
        .{ .pattern = "[--a]+", .haystack = "b-a-", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = "[^--a]", .haystack = "-ab", .want = .{ .start = 2, .end = 3 } },
        // `]`, `-` and `a`, no range from `]`: `^` lies between them.
        .{ .pattern = "[]-a]+", .haystack = "^]-a", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = "(?x)[ a ]", .haystack = " a", .want = .{ .start = 1, .end = 2 } },
        .{ .pattern = "(?x)[a - z]", .haystack = " -m", .want = .{ .start = 2, .end = 3 } },
        .{ .pattern = "(?x)[ ^a]", .haystack = "ab", .want = .{ .start = 1, .end = 2 } },
        .{ .pattern = "(?x)\u{a0}a\u{3000}b\u{85}", .haystack = " ab", .want = .{ .start = 1, .end = 3 } },
    }) |case| {
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        var re = try compiled(case.pattern, .{});
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        try expect.equal(case.want, try re.find(&cache, case.haystack, .{}));
    }
}

fn expectGroups(pattern: []const u8, syntax: Syntax, haystack: []const u8, want: []const ?Regex.Span) !void {
    var re = try compiled(pattern, syntax);
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const got = (try re.captures(&cache, haystack, .{})).?;
    errdefer std.debug.print("/{s}/ on \"{s}\": {any}\n", .{ pattern, haystack, got });
    try expect.equalSlices(?Regex.Span, want, got);
}

test "in UTF-8, a match may end before a byte of no code point, and never inside one" {
    var re = try compiled("a|", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    // `\x80` after `a` is no code point's: the match `a` splits none, and stands.
    try expect.equal(@as(?Regex.Span, .{ .start = 0, .end = 1 }), try re.find(&cache, "a\x80", .{ .span = .{ .start = 0, .end = 1 } }));
    try expect.equal(@as(?Regex.Span, .{ .start = 0, .end = 1 }), try re.find(&cache, "a\x80", .{}));
    // A sequence cut short is no code point either.
    try expect.equal(@as(?Regex.Span, .{ .start = 0, .end = 1 }), try re.find(&cache, "a\x98\x83", .{}));
    // Inside `é` an empty match would split it: the next one is after it.
    try expect.equal(@as(?Regex.Span, .{ .start = 2, .end = 2 }), try re.find(&cache, "\xc3\xa9", .{ .span = .{ .start = 1, .end = 2 } }));
}

test "an ECMAScript iteration starts with its atom's captures cleared; Rust's keep the last" {
    const ab: Regex.Span = .{ .start = 0, .end = 2 };
    try expectGroups("(?:(a)|b)+", ecma, "ab", &.{ ab, null });
    try expectGroups("(?:(a)|b)+", .{}, "ab", &.{ ab, .{ .start = 0, .end = 1 } });
    try expectGroups("(?:(a)|(b))+", ecma, "ab", &.{ ab, null, .{ .start = 1, .end = 2 } });
    try expectGroups("((a)|b)*", ecma, "ab", &.{ ab, .{ .start = 1, .end = 2 }, null });
    // One iteration only: nothing to clear, and the group stays.
    try expectGroups("(?:(a)|b)?b", ecma, "ab", &.{ ab, .{ .start = 0, .end = 1 } });
    try expectGroups("(?:(a)|b){2}", ecma, "ab", &.{ ab, null });
}

test "an ECMAScript iteration past the minimum that matches empty fails; Rust's is taken" {
    const none: Regex.Span = .{ .start = 0, .end = 0 };
    // Node's verdicts on each.
    try expectGroups("(a*)*", ecma, "b", &.{ none, null });
    try expectGroups("(a*)*", .{}, "b", &.{ none, none });
    // The minimum's iteration is not checked.
    try expectGroups("(a*)+", ecma, "", &.{ none, none });
    // The empty alternative fails past the first time, so the next takes `a`.
    try expectGroups("(|a)+", ecma, "a", &.{ .{ .start = 0, .end = 1 }, .{ .start = 0, .end = 1 } });
    try expectGroups("(a?)?", ecma, "", &.{ none, null });
    try expectGroups("(?:a?){1,3}", ecma, "a", &.{.{ .start = 0, .end = 1 }});
    // The third time would match `b?` empty, so it fails and the second's captures stand,
    // the inner group cleared at its start.
    try expectGroups("((a)|b?)*", ecma, "ab", &.{ .{ .start = 0, .end = 2 }, .{ .start = 1, .end = 2 }, null });
}

test "a refused pattern says where and why" {
    var d: Regex.Diagnostics = .{};
    try expect.failure(error.Invalid, Regex.compile(gpa, "a(b", .{ .diagnostics = &d }));
    try testing.expect(d.reason != .none);
    d = .{};
    try expect.failure(error.Unsupported, Regex.compile(gpa, "(a)\\1", .{ .syntax = ecma, .diagnostics = &d }));
    try expect.equal(Regex.Diagnostics{ .span = .{ .start = 3, .end = 5 }, .reason = .unsupported_backreference }, d);
    d = .{};
    try expect.failure(error.TooLarge, Regex.compile(gpa, "(?:\\pL{1000}){1000}", .{ .diagnostics = &d }));
}

// The PikeVM against the backtracker.

const alphabet = "ab()[]{}|*+?^$.\\-&:<>=!,019dDsSwWpPbBkqxuLniUmR_ ";
const pieces = [_][]const u8{ "a", "b", "1", "_", " ", "\n", "\r", "\u{e9}", "\u{212a}", "\u{2028}", "\u{1f600}", "\xff", "\x80" };

fn anyAgreement(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const n = shakedown.gen.intRange(s, usize, 0, 20);
    const pattern = try case.gpa.alloc(u8, n);
    defer case.gpa.free(pattern);
    for (pattern) |*b| b.* = alphabet[shakedown.gen.intRange(s, usize, 0, alphabet.len - 1)];
    const options = [_]Syntax{ .{}, .{ .unicode = false }, .{ .utf8 = false, .unicode = false }, .{ .utf8 = false }, .{ .case_insensitive = true }, .{ .multi_line = true }, ecma, .{ .dialect = .ecmascript, .unicode = false }, .{ .dialect = .ecmascript, .unicode_sets = true, .case_insensitive = true } };
    const syntax = options[shakedown.gen.intRange(s, usize, 0, options.len - 1)];
    var haystack: std.ArrayList(u8) = .empty;
    defer haystack.deinit(case.gpa);
    for (0..shakedown.gen.intRange(s, usize, 0, 8)) |_| try haystack.appendSlice(case.gpa, pieces[shakedown.gen.intRange(s, usize, 0, pieces.len - 1)]);
    case.note("/{s}/ {any} on {any}", .{ pattern, syntax, haystack.items });
    // The lazy DFA's store, small enough at times that it clears and gives up.
    const stores = [_]usize{ 2 << 20, 64 << 10, 16 << 10, 8 << 10 };
    const store = stores[shakedown.gen.intRange(s, usize, 0, stores.len - 1)];
    // The backtracker's bits and stack, small enough at times that a span is too long for them
    // or the stack fills.
    // The three small ones are counted in stack entries, whose size follows the word: the stack is
    // a quarter of the budget, so it holds four, one and one.
    const budgets = [_]usize{ 256 << 10, 4 << 10, 16 * @sizeOf(bounded.Job), 5 * @sizeOf(bounded.Job), 4 * @sizeOf(bounded.Job) };
    const budget = budgets[shakedown.gen.intRange(s, usize, 0, budgets.len - 1)];
    var re = Regex.compile(case.gpa, pattern, .{ .syntax = syntax, .limits = .{ .lazy_dfa = .fromRaw(store), .backtrack = .fromRaw(budget) } }) catch |err| switch (err) {
        error.Invalid, error.Unsupported, error.TooLarge => return,
        error.OutOfMemory => return err,
    };
    defer re.deinit();
    var cache = try re.cache(case.gpa);
    defer cache.deinit();
    const h = haystack.items;
    var lo = shakedown.gen.intRange(s, usize, 0, h.len);
    var hi = shakedown.gen.intRange(s, usize, 0, h.len);
    if (lo > hi) std.mem.swap(usize, &lo, &hi);
    const anchored = shakedown.gen.boolean(s);
    const input: pikevm.Input = .{ .haystack = h, .span = .{ .start = lo, .end = hi }, .anchored = anchored };
    const slots = re.nfa.slots();
    const want = try case.gpa.alloc(?usize, slots);
    defer case.gpa.free(want);
    const want_end = try backtrack.search(case.gpa, &re.nfa, h, .{ .start = lo, .end = hi }, anchored, want);
    const got = cache.pike.slots;
    const got_end = pikevm.search(&re.nfa, &cache.pike, input, got);
    try expect.equal(want_end, got_end);
    if (got_end != null) try expect.equalSlices(?usize, want, got);
    // Is-match agrees, and stops no later than the match.
    var earliest = input;
    earliest.earliest = true;
    try expect.equal(want_end != null, pikevm.search(&re.nfa, &cache.pike, earliest, &.{}) != null);
    // The one-pass DFA, anchored, finds the same, every slot.
    if (re.onepass) |*d| if (anchored) {
        try expect.equal(want_end, onepass.search(d, input, got));
        if (want_end != null) try expect.equalSlices(?usize, want, got);
        agreed.onepass += 1;
    };
    // The bounded backtracker finds the same, every slot, where the span fits its bits, or its
    // stack fills.
    if (re.backtracker) |b| if (hi - lo <= b.longest().?) {
        if (bounded.search(&re.nfa, &cache.back.?, input, got)) |ended| {
            try expect.equal(want_end, ended);
            if (ended != null) try expect.equalSlices(?usize, want, got);
            agreed.backtracked += 1;
        } else |_| agreed.deep += 1;
    } else {
        agreed.too_long += 1;
    };
    // The lazy DFA finds the same end, or quits or gives up; with `earliest`, whether one exists.
    if (re.dfa) |*d| {
        if (lazy.search(&re.nfa, d, &cache.lazy.?, input)) |ended| try expect.equal(want_end, ended) else |_| {}
        if (lazy.search(&re.nfa, d, &cache.lazy.?, earliest)) |any| try expect.equal(want_end != null, any != null) else |_| {}
    }
    // And the public engine, on whichever path it takes: the match, and every group's span.
    const searched: Regex.SearchOptions = .{ .span = input.span, .anchored = if (anchored) .start else .no };
    if (try re.find(&cache, h, searched)) |m| {
        try expect.equal(want_end, m.end);
        try expect.equal(want[0], m.start);
    } else try expect.equal(null, want_end);
    try expect.equal(want_end != null, try re.isMatch(&cache, h, searched));
    if (try re.captures(&cache, h, searched)) |groups| {
        try testing.expect(want_end != null);
        for (groups, 0..) |g, k| {
            const w: ?Regex.Span = if (want[2 * k]) |start| .{ .start = start, .end = want[2 * k + 1].? } else null;
            try expect.equal(w, g);
        }
    } else try expect.equal(null, want_end);
}

/// What the fuzz above reached of the bounded backtracker.
var agreed: struct { backtracked: usize = 0, deep: usize = 0, too_long: usize = 0, onepass: usize = 0 } = .{};

test "fuzz: the PikeVM's match and captures are the backtracker's" {
    agreed = .{};
    // `a|` on `a\x80` in 0..1: the match `a` passed over as if it split a code point, while
    // is-match stopped at the empty one at 0.
    try shakedown.check(gpa, {}, anyAgreement, .{ .cases = 5000, .seed = 0x91e, .regressions = &.{"2:0:8:0:2:0:c:0:0:0:1"} });
    // Under Zig's fuzzer the property runs the fuzzer's inputs, not these cases: nothing to count.
    if (fuzzing) return;
    errdefer std.debug.print("{any}\n", .{agreed});
    // Spans here are short: the one too long for the bits is the test below's.
    try testing.expect(agreed.backtracked > 1000 and agreed.deep > 100 and agreed.onepass > 300);
}

// The lazy DFA against the PikeVM.

/// What the fuzz below reached, so a change that stops it reaching them shows.
var reached: struct {
    answered: usize = 0,
    cleared: usize = 0,
    gave_up: usize = 0,
    quit: usize = 0,
    checked: usize = 0,
    /// The reverse lazy DFA's start, against the PikeVM's: found, with empty checks forward, and
    /// given up.
    reversed: usize = 0,
    reversed_checked: usize = 0,
    reverse_gave_up: usize = 0,
    /// Reversed, a look forward never has may quit: ECMAScript keeps no time of `(?:^)*`, Rust's
    /// shape one.
    reverse_quit: usize = 0,
} = .{};

fn anyLazy(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    var out: std.ArrayList(u8) = .empty;
    try grammar.write(s, &out, a, 4);
    const options = [_]Syntax{ .{}, .{ .multi_line = true }, .{ .unicode = false }, ecma, .{ .dialect = .ecmascript, .multi_line = true }, .{ .dialect = .ecmascript, .unicode = false } };
    const syntax = options[shakedown.gen.intRange(s, usize, 0, options.len - 1)];
    const stores = [_]usize{ 2 << 20, 4 << 10, 2 << 10, 1 << 10 };
    const store = stores[shakedown.gen.intRange(s, usize, 0, stores.len - 1)];
    var haystack: std.ArrayList(u8) = .empty;
    const bits = [_][]const u8{ "a", "b", "a", "b", "\n", "_", " ", "\u{e9}" };
    for (0..shakedown.gen.intRange(s, usize, 0, 24)) |_| try haystack.appendSlice(a, bits[shakedown.gen.intRange(s, usize, 0, bits.len - 1)]);
    case.note("/{s}/ {any} store {d} on {any}", .{ out.items, syntax, store, haystack.items });
    var re = Regex.compile(case.gpa, out.items, .{ .syntax = syntax, .limits = .{ .lazy_dfa = .fromRaw(store) } }) catch |err| switch (err) {
        error.Invalid, error.Unsupported, error.TooLarge => return,
        error.OutOfMemory => return err,
    };
    defer re.deinit();
    const d = &(re.dfa orelse return);
    var cache = try re.cache(case.gpa);
    defer cache.deinit();
    const h = haystack.items;
    // One cache over many searches: its states, clears and give-up carry from one to the next.
    for (0..8) |_| {
        var lo = shakedown.gen.intRange(s, usize, 0, h.len);
        var hi = shakedown.gen.intRange(s, usize, 0, h.len);
        if (lo > hi) std.mem.swap(usize, &lo, &hi);
        if (shakedown.gen.boolean(s)) lo = 0;
        if (shakedown.gen.boolean(s)) hi = h.len;
        var input: pikevm.Input = .{ .haystack = h, .span = .{ .start = lo, .end = hi }, .anchored = shakedown.gen.intRange(s, u8, 0, 3) == 0 };
        var slots: [2]?usize = undefined;
        const want = pikevm.search(&re.nfa, &cache.pike, input, &slots);
        var from: usize = undefined;
        if (lazy.searchFrom(&re.nfa, d, &cache.lazy.?, input, &from, if (re.prefilter) |*p| p else null, null)) |got| {
            try expect.equal(want, got);
            reached.answered += 1;
            if (re.nfa.loop_checks) reached.checked += 1;
            // Read back from the end, the earliest start of a match ending there is the
            // leftmost-first match's: forward with ECMAScript's empty checks, reversed without.
            if (got) |end| if (re.reverse) |*r| {
                var back = input;
                back.span = .{ .start = from, .end = end };
                if (lazy.searchReverse(&r.nfa, &r.dfa, &cache.reverse.?, back)) |start| {
                    try expect.equal(slots[0], start);
                    reached.reversed += 1;
                    if (re.nfa.loop_checks) reached.reversed_checked += 1;
                } else |err| switch (err) {
                    error.Quit => reached.reverse_quit += 1,
                    error.GaveUp => reached.reverse_gave_up += 1,
                }
            };
        } else |err| switch (err) {
            error.Quit => reached.quit += 1,
            error.GaveUp => reached.gave_up += 1,
        }
        input.earliest = true;
        if (lazy.search(&re.nfa, d, &cache.lazy.?, input)) |got| try expect.equal(want != null, got != null) else |_| {}
    }
    reached.cleared += cache.lazy.?.clears;
}

test "fuzz: the lazy DFA's match ends are the PikeVM's, in both dialects, through clears and give-ups" {
    reached = .{};
    try shakedown.check(gpa, {}, anyLazy, .{ .cases = 4000, .seed = 0x1a2d });
    // Under Zig's fuzzer the property runs the fuzzer's inputs, not these cases: nothing to count.
    if (fuzzing) return;
    errdefer std.debug.print("{any}\n", .{reached});
    try testing.expect(reached.answered > 10_000 and reached.checked > 1_000);
    try testing.expect(reached.cleared > 100 and reached.gave_up > 10 and reached.quit > 100);
    try testing.expect(reached.reversed > 5_000 and reached.reversed_checked > 1_000 and reached.reverse_gave_up > 0);
}

test "the lazy DFA runs a position's closure whole, as the PikeVM does: an alternation a loop returns to is entered once" {
    // Rust's `(?:\b|a)*` on "a": `\b` holds at 0, so the first time is empty and the loop
    // returns to the alternation, already entered: the empty match outranks reading `a`.
    // The fuzz found it where a closure stopped at the look and resumed from it alone.
    const cases = [_]struct { pattern: []const u8, haystack: []const u8 }{
        .{ .pattern = "(?:\\b|a)*", .haystack = "a" },
        .{ .pattern = "(?:^|a)*", .haystack = "a" },
        .{ .pattern = "(?:\\b|a)*?b", .haystack = "ab" },
        .{ .pattern = "(?:(?:\\b|$)|a)+", .haystack = "aa" },
    };
    for (cases) |case| for ([_]Syntax{ .{}, ecma }) |syntax| {
        var re = try compiled(case.pattern, syntax);
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        const want = pikevm.search(&re.nfa, &cache.pike, .of(case.haystack), &.{});
        try expect.equal(want, try lazy.search(&re.nfa, &re.dfa.?, &cache.lazy.?, .of(case.haystack)));
    };
    var re = try compiled("(?:\\b|a)*", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    try expect.equal(Regex.Span{ .start = 0, .end = 0 }, (try re.find(&cache, "a", .{})).?);
    try expect.equal(.lazy_dfa, cache.last);
}

test "a cache's counts of work are 64 bits on every target: a store that never fills counts for its whole life" {
    var re = try compiled("[a-z]+x", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    cache.lazy.?.bytes_since = std.math.maxInt(u32);
    try expect.equal(Regex.Span{ .start = 0, .end = 3 }, try re.find(&cache, "abx", .{}));
    try testing.expect(cache.lazy.?.bytes_since > std.math.maxInt(u32));
}

// The linear bound, counted.

/// A search's work, every engine's: the lazy DFA's bytes read and threads entered building
/// transitions, and the PikeVM's threads entered.
fn visited(pattern: []const u8, syntax: Syntax, haystack: []const u8) !struct { visited: u64, threads: usize } {
    var re = try compiled(pattern, syntax);
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    _ = (try re.find(&cache, haystack, .{}));
    return .{ .visited = cache.pike.visited + cache.lazy.?.visited + cache.reverse.?.visited + cache.back.?.explored, .threads = pikevm.sizes(&re.nfa).threads };
}

test "a search's work is linear in the haystack on what makes a backtracker exponential" {
    const cases = [_]struct { pattern: []const u8, syntax: Syntax = .{}, fill: u8, checked: bool = false }{
        .{ .pattern = "(a*)*b", .fill = 'a' },
        .{ .pattern = "(a|a)*b", .fill = 'a' },
        .{ .pattern = "(x+x+)+y", .fill = 'x' },
        .{ .pattern = "(?:a?){32}a{32}", .fill = 'a' },
        .{ .pattern = "(\\w+\\s?)+$", .fill = 'w' },
        // ECMAScript's empty checks: each thread a state and a bit, twice the threads, and
        // still linear.
        .{ .pattern = "(a*)*b", .syntax = ecma, .fill = 'a', .checked = true },
        .{ .pattern = "(a?)*b", .syntax = ecma, .fill = 'a', .checked = true },
        .{ .pattern = "((a|)*)*b", .syntax = ecma, .fill = 'a', .checked = true },
        .{ .pattern = "(|a)+b", .syntax = ecma, .fill = 'a', .checked = true },
        .{ .pattern = "(?:a?){0,32}a{32}", .syntax = ecma, .fill = 'a', .checked = true },
    };
    const big = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(big);
    for (cases) |case| {
        @memset(big, case.fill);
        const small = try visited(case.pattern, case.syntax, big[0 .. 16 * 1024]);
        const large = try visited(case.pattern, case.syntax, big);
        errdefer std.debug.print("/{s}/: {d} then {d}\n", .{ case.pattern, small.visited, large.visited });
        var re = try compiled(case.pattern, case.syntax);
        defer re.deinit();
        try expect.equal(case.checked, re.nfa.loop_checks);
        // Each position enters each thread at most twice in the PikeVM, and once more in a
        // state the lazy DFA builds, which reads each byte once more.
        try testing.expect(large.visited <= 3 * large.threads * (big.len + 1) + big.len);
        // Four times the haystack is four times the work, give or take the ends.
        try testing.expect(large.visited <= 4 * small.visited + 4 * large.threads);
    }
}

test "passing over empty matches inside code points is linear, in every engine" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 3000;
    for ([_]struct { pattern: []const u8, unit: []const u8, tail: []const u8 = "" }{
        // `\B` holds inside the one code point past ASCII and nowhere else.
        .{ .pattern = "\\B", .unit = "a-", .tail = "a\u{e9}a" },
        // Inside each of many.
        .{ .pattern = "\\B", .unit = "a\u{e9}", .tail = "a" },
        // Inside each of many, while a preferred alternative reads on to the end and fails.
        .{ .pattern = "[^z]*z|\\B", .unit = "a\u{e9}", .tail = "a" },
        // With a lookbehind, whose lane starts at the haystack's start.
        .{ .pattern = "(?<!q)\\B", .unit = "a\u{e9}", .tail = "a" },
    }) |case| {
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        var re = try compiled(case.pattern, ecma);
        defer re.deinit();
        var work: [2]struct { find: u64, pike: u64 = 0, back: u64 = 0 } = undefined;
        for ([_]usize{ n, 4 * n }, &work) |times, *w| {
            const h = try std.mem.concat(a, u8, &.{ try repeatText(a, case.unit, times), case.tail });
            var cache = try re.cache(gpa);
            defer cache.deinit();
            try expect.equal(null, try re.find(&cache, h, .{}));
            w.* = .{ .find = cache.pike.visited };
            if (cache.lazy) |l| w.find += l.visited;
            if (cache.reverse) |r| w.find += r.visited;
            if (cache.back) |b| w.find += b.explored;
            if (cache.look_stream_lazy) |l| w.find += l.visited;
            if (cache.look_stream) |l| w.find += l.visited;
            try expect.equal(false, try re.isMatch(&cache, h, .{}));
            if (re.look != null) continue;
            // Each engine alone: the backtracker on what its bits hold.
            const threads = pikevm.sizes(&re.nfa).threads;
            try expect.equal(null, pikevm.search(&re.nfa, &cache.pike, .of(h), &.{}));
            try testing.expect(cache.pike.visited <= 2 * threads * (h.len + 1));
            // It starts at a code point, as `h` does.
            const short = h[h.len - @min(h.len, 1000) ..];
            if (bounded.search(&re.nfa, &cache.back.?, .of(short), &.{})) |end| {
                try expect.equal(null, end);
                try testing.expect(cache.back.?.explored <= threads * (short.len + 1));
            } else |err| try expect.equal(error.Deep, err);
        }
        errdefer std.debug.print("{d} then {d}\n", .{ work[0].find, work[1].find });
        try testing.expect(work[1].find <= 4 * work[0].find + 4 * pikevm.sizes(&re.nfa).threads);
    }
}

test "an empty match inside a code point hides no match begun before it, nor one after" {
    for ([_]struct { pattern: []const u8, syntax: Syntax = ecma, haystack: []const u8, want: ?Regex.Span }{
        .{ .pattern = "\\u00e9a|\\B", .haystack = "a\u{e9}a", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = "(?-u:\\B)|\u{e9}a", .syntax = .{}, .haystack = "a\u{e9}a", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = "\\B|b", .haystack = "a\u{e9}a-b", .want = .{ .start = 5, .end = 6 } },
        .{ .pattern = "\\B", .haystack = "a\u{e9}a--", .want = .{ .start = 5, .end = 5 } },
        .{ .pattern = "(?<!q)\\B", .haystack = "a\u{e9}a--", .want = .{ .start = 5, .end = 5 } },
        .{ .pattern = "\\B", .haystack = "a\u{e9}a", .want = null },
    }) |case| {
        errdefer std.debug.print("/{s}/ on {s}\n", .{ case.pattern, case.haystack });
        var re = try compiled(case.pattern, case.syntax);
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        try expect.equal(case.want, try re.find(&cache, case.haystack, .{}));
        try expect.equal(case.want != null, try re.isMatch(&cache, case.haystack, .{}));
        if (try re.captures(&cache, case.haystack, .{})) |groups| try expect.equal(case.want, groups[0]) else try expect.equal(null, case.want);
        // Anchored inside the code point, there is none.
        try expect.equal(null, try re.find(&cache, case.haystack, .{ .span = .{ .start = 2, .end = case.haystack.len }, .anchored = .start }));
    }
}

test "a cache holds what Limits.cache bounds: counted once, refused at compile past it" {
    // What Cache.init allocates is the figure the compiler checked, byte for byte.
    var re = try Regex.compile(testing.allocator, "(a)(b)+(?:c|d|e)\\w{3}", .{});
    defer re.deinit();
    const want = re.cacheBytes();
    try testing.expect(re.engines().lazy_dfa);
    var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var cache = try re.cache(counting.allocator());
    try expect.equal(want, counting.allocated_bytes);
    cache.deinit();

    // At the figure it compiles; a byte under it is refused by name.
    const at: Limits = .{ .cache = .fromRaw(want) };
    var held = try Regex.compile(testing.allocator, "(a)(b)+(?:c|d|e)\\w{3}", .{ .limits = at });
    held.deinit();
    var d: Regex.Diagnostics = .{};
    const under: Limits = .{ .cache = .fromRaw(want - 1) };
    try expect.failure(error.TooLarge, Regex.compile(testing.allocator, "(a)(b)+(?:c|d|e)\\w{3}", .{ .limits = under, .diagnostics = &d }));
    try expect.equal(.cache_too_large, d.reason);

    // Many groups in a row: the slot tables grow as states times groups. 300 fit the default,
    // 800 do not, on a 32-bit machine too, where a slot is half the bytes.
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var few = try Regex.compile(testing.allocator, try repeatText(a.allocator(), "(a)", 300), .{});
    few.deinit();
    try expect.failure(error.TooLarge, Regex.compile(testing.allocator, try repeatText(a.allocator(), "(a)", 800), .{ .diagnostics = &d }));
    try expect.equal(.cache_too_large, d.reason);
}

test "a pattern says the bytes it holds, byte for byte what it allocated and has not freed" {
    for ([_]struct { pattern: []const u8, syntax: Syntax = .{} }{
        .{ .pattern = "" },
        .{ .pattern = "a.*" },
        .{ .pattern = "(?<year>\\d{4})-(\\d{2})(x)?" },
        .{ .pattern = "foo|bar|quux" },
        .{ .pattern = "(?i:sherlock|holmes|watson|moriarty|lestrade)" },
        .{ .pattern = "\\w+ing" },
        .{ .pattern = "\\w+@\\w+\\.com" },
        .{ .pattern = "\\p{L}+$" },
        .{ .pattern = "(?=(a+))(\\w)(?<=(a))", .syntax = ecma },
        .{ .pattern = "(?<!x)(?=a(?!b))\\w+", .syntax = ecma },
    }) |case| {
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        var re = try Regex.compile(counting.allocator(), case.pattern, .{ .syntax = case.syntax });
        defer re.deinit();
        try expect.equal(counting.allocated_bytes - counting.freed_bytes, re.patternBytes());
    }
}

test "groups fit within Limits.cache" {
    // The groups are the cache's: counted among its bytes, allocated once with it, and written by
    // every search after with nothing more.
    for ([_]struct { pattern: []const u8, syntax: Syntax = .{}, haystack: []const u8, groups: usize }{
        .{ .pattern = "ab", .haystack = "ab", .groups = 1 },
        .{ .pattern = "(a)(b)(c)(d)(e)(f)(g)(h)", .haystack = "abcdefgh", .groups = 9 },
        .{ .pattern = "(?=(a+))(\\w)(?<=(a))", .syntax = ecma, .haystack = "xaab", .groups = 4 },
    }) |case| {
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        var re = try compiled(case.pattern, case.syntax);
        defer re.deinit();
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        var cache = try re.cache(counting.allocator());
        defer cache.deinit();
        const allocated = counting.allocated_bytes;
        const held = re.cacheBytes();
        try expect.equal(held, allocated);
        const groups = (try re.captures(&cache, case.haystack, .{})).?;
        try expect.equal(case.groups, groups.len);
        for (groups) |g| try testing.expect(g != null);
        var it = re.findAll(&cache, case.haystack, .{});
        while (try it.nextCaptures()) |again| try testing.expect(groups.ptr == again.ptr);
        try expect.equal(allocated, counting.allocated_bytes);
        // At the figure the pattern compiles; without room for its groups it is refused.
        var fits = try Regex.compile(gpa, case.pattern, .{ .syntax = case.syntax, .limits = .{ .cache = .fromRaw(held) } });
        fits.deinit();
        const short = held - case.groups * @sizeOf(?Regex.Span);
        try expect.failure(error.TooLarge, Regex.compile(gpa, case.pattern, .{ .syntax = case.syntax, .limits = .{ .cache = .fromRaw(short) } }));
    }
}

fn repeatText(a: std.mem.Allocator, unit: []const u8, n: usize) ![]const u8 {
    const out = try a.alloc(u8, unit.len * n);
    for (0..n) |i| @memcpy(out[i * unit.len ..][0..unit.len], unit);
    return out;
}

// The lazy DFA's paths: answered, quit, given up, absent.

test "a lazy DFA that clears too often gives up, the PikeVM searches the span from its start, and the work stays linear" {
    // (a|b)*a(a|b){20} has a DFA state for each of the last 21 bytes' a and b: on random a and b
    // nearly every byte builds one, and a store of 64 KiB holds some hundreds.
    const pattern = "(a|b)*a(a|b){20}";
    var re = try Regex.compile(gpa, pattern, .{ .limits = .{ .lazy_dfa = .literal("64KiB") } });
    defer re.deinit();
    var alone = try Regex.compile(gpa, pattern, .{ .limits = .{ .lazy_dfa = .fromRaw(0), .backtrack = .fromRaw(0), .onepass = .fromRaw(0) }, .prefilter = false });
    defer alone.deinit();
    try testing.expect(re.engines().lazy_dfa and !alone.engines().lazy_dfa);
    var alone_cache = try alone.cache(gpa);
    defer alone_cache.deinit();
    const big = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(big);
    var prng: std.Random.DefaultPrng = .init(0x9a7e);
    for (big) |*b| b.* = if (prng.random().boolean()) 'a' else 'b';
    var work: [2]struct { lazy: u64, pike: u64 } = undefined;
    for ([_]usize{ 16 * 1024, big.len }, 0..) |n, i| {
        // A cache of its own: one that gave up already gives up at its next clear.
        var cache = try re.cache(gpa);
        defer cache.deinit();
        const got = (try re.find(&cache, big[0..n], .{}));
        try expect.equal(.lazy_dfa_fell_back, cache.last);
        try expect.equal((try alone.find(&alone_cache, big[0..n], .{})), got);
        work[i] = .{ .lazy = cache.lazy.?.visited, .pike = cache.pike.visited };
    }
    // The give-up comes at the same byte whatever follows: the lazy DFA's work does not grow.
    try expect.equal(work[0].lazy, work[1].lazy);
    // Four times the haystack is four times the work, both engines' together.
    errdefer std.debug.print("{any}\n", .{work});
    try testing.expect(work[1].lazy + work[1].pike <= 4 * (work[0].lazy + work[0].pike));
    try testing.expect(work[1].pike >= 3 * work[0].pike);
}

test "a reverse lazy DFA that gives up leaves the start to the PikeVM, over the span cut at the end, and the work stays linear" {
    // Forward, (a|b){20}a(a|b)* counts to twenty and is small; read back from the end, every match
    // counts, so the state holds which of the last twenty-one bytes read were an a: on random a
    // and b nearly every byte builds one.
    const pattern = "(a|b){20}a(a|b)*";
    var re = try Regex.compile(gpa, pattern, .{ .limits = .{ .lazy_dfa = .literal("64KiB") } });
    defer re.deinit();
    try expect.equal(Regex.Engines{ .lazy_dfa = true, .reverse_dfa = true, .backtrack = true, .onepass = true, .prefilter = true }, re.engines());
    const big = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(big);
    var prng: std.Random.DefaultPrng = .init(0x7e5e);
    for (big) |*b| b.* = if (prng.random().boolean()) 'a' else 'b';
    big[20] = 'a';
    var work: [2]struct { reverse: u64, pike: u64 } = undefined;
    for ([_]usize{ 16 * 1024, big.len }, 0..) |n, i| {
        var cache = try re.cache(gpa);
        defer cache.deinit();
        try expect.equal(Regex.Span{ .start = 0, .end = n }, (try re.find(&cache, big[0..n], .{})).?);
        try expect.equal(.lazy_dfa, cache.last);
        try expect.equal(.reverse_dfa_fell_back, cache.last_start);
        work[i] = .{ .reverse = cache.reverse.?.visited, .pike = cache.pike.visited };
    }
    errdefer std.debug.print("{any}\n", .{work});
    // The give-up comes after about as many bytes read back, whatever the haystack's length.
    try testing.expect(work[1].reverse <= 2 * work[0].reverse);
    try testing.expect(work[1].reverse + work[1].pike <= 4 * (work[0].reverse + work[0].pike));
}

test "the reverse lazy DFA finds where the leftmost-first match starts, with each look read the other way" {
    const cases = [_]struct { pattern: []const u8, syntax: Syntax = .{}, haystack: []const u8, want: Regex.Span }{
        .{ .pattern = "abc", .haystack = "xxabcxx", .want = .{ .start = 2, .end = 5 } },
        .{ .pattern = "a+", .haystack = "baaab", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = "\\bfoo\\b", .haystack = "afoo foo", .want = .{ .start = 5, .end = 8 } },
        .{ .pattern = "\\Bo+", .haystack = "o foo", .want = .{ .start = 3, .end = 5 } },
        .{ .pattern = "(?m)^b$", .haystack = "a\nb\nc", .want = .{ .start = 2, .end = 3 } },
        .{ .pattern = "(?Rm)^b$", .haystack = "a\r\nb\r\nc", .want = .{ .start = 3, .end = 4 } },
        .{ .pattern = "\\Ab|c\\z", .haystack = "bc", .want = .{ .start = 0, .end = 1 } },
        .{ .pattern = "\\p{Greek}+\\d", .haystack = "x\u{3b1}\u{3b2}7", .want = .{ .start = 1, .end = 6 } },
        .{ .pattern = "[\u{e9}\u{10000}-\u{10ffff}]+", .haystack = "a\u{e9}\u{1f600}b", .want = .{ .start = 1, .end = 7 } },
        .{ .pattern = "(?:a?)*b", .syntax = ecma, .haystack = "xaab", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = "(a*)*b", .syntax = ecma, .haystack = "cb", .want = .{ .start = 1, .end = 2 } },
    };
    for (cases) |case| {
        // No prefilter: a literal pattern would be the prefilter's alone.
        var re = try Regex.compile(gpa, case.pattern, .{ .syntax = case.syntax, .prefilter = false });
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        errdefer std.debug.print("/{s}/ on {s}\n", .{ case.pattern, case.haystack });
        try expect.equal(case.want, (try re.find(&cache, case.haystack, .{})).?);
        try expect.equal(.reverse_dfa, cache.last_start);
    }
}

test "a look that needs more than a byte quits the lazy DFA on a byte past 0x7f, and the PikeVM answers" {
    const cases = [_]struct { pattern: []const u8, syntax: Syntax = .{}, ascii: []const u8, wide: []const u8, want: [2]Regex.Span }{
        .{ .pattern = "\\bb\\b", .ascii = "a b c", .wide = "\u{e9} b c", .want = .{ .{ .start = 2, .end = 3 }, .{ .start = 3, .end = 4 } } },
        .{ .pattern = "^b", .syntax = .{ .dialect = .ecmascript, .multi_line = true }, .ascii = "a\nb", .wide = "a\u{2028}b", .want = .{ .{ .start = 2, .end = 3 }, .{ .start = 4, .end = 5 } } },
    };
    for (cases) |case| {
        // No prefilter: it would skip to the candidate past the wide byte, and nothing would quit.
        var re = try Regex.compile(gpa, case.pattern, .{ .syntax = case.syntax, .prefilter = false });
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        try expect.equal(case.want[0], (try re.find(&cache, case.ascii, .{})).?);
        try expect.equal(.lazy_dfa, cache.last);
        try expect.equal(case.want[1], (try re.find(&cache, case.wide, .{})).?);
        try expect.equal(.lazy_dfa_fell_back, cache.last);
    }
    // ASCII's `\b` reads one byte: no quit.
    var re = try compiled("(?-u:\\b)b", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    try expect.equal(Regex.Span{ .start = 3, .end = 4 }, (try re.find(&cache, "\u{e9} b", .{})).?);
    try expect.equal(.lazy_dfa, cache.last);
}

test "a store too small for the fewest states leaves the pattern no lazy DFA, and says so" {
    var re = try Regex.compile(gpa, "a+b", .{ .limits = .{ .lazy_dfa = .fromRaw(64) } });
    defer re.deinit();
    try expect.equal(Regex.Engines{ .lazy_dfa = false, .reverse_dfa = false, .backtrack = true, .onepass = true, .prefilter = false }, re.engines());
    var cache = try re.cache(gpa);
    defer cache.deinit();
    try expect.equal(Regex.Span{ .start = 1, .end = 4 }, (try re.find(&cache, "xaab", .{})).?);
    try expect.equal(.pikevm, cache.last);
    var roomy = try Regex.compile(gpa, "a+b", .{});
    defer roomy.deinit();
    try expect.equal(Regex.Engines{ .lazy_dfa = true, .reverse_dfa = true, .backtrack = true, .onepass = true, .prefilter = false }, roomy.engines());
}

// Every match in turn, counted.

const Iteration = struct { work: u64, matches: usize };

/// Every engine's work over `findAll`, summed over its searches.
fn iterationWork(pattern: []const u8, haystack: []const u8) !Iteration {
    var re = try compiled(pattern, .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    var it = re.findAll(&cache, haystack, .{});
    var total: Iteration = .{ .work = 0, .matches = 0 };
    while (true) {
        const m = (try it.next());
        total.work += cache.pike.visited + (if (cache.lazy) |l| l.visited else 0) + (if (cache.reverse) |r| r.visited else 0) + (if (cache.back) |b| b.explored else 0);
        if (m == null) break;
        total.matches += 1;
    }
    return total;
}

test "every match in turn is linear over many matches and near misses, and quadratic where a preferred branch outlives each match" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Many matches and near misses: each search reads to its match and stops there.
    const unit = "abxab abc ";
    for ([_][]const u8{ "abc", "a[bx]c|b", "\\babc\\b" }) |pattern| {
        const small = try iterationWork(pattern, try repeatText(a, unit, 1000));
        const large = try iterationWork(pattern, try repeatText(a, unit, 4000));
        errdefer std.debug.print("/{s}/: {any} then {any}\n", .{ pattern, small, large });
        try expect.equal(4 * small.matches, large.matches);
        try testing.expect(large.work <= 4 * small.work + 64);
    }
    // `\w+X|\w` over word bytes and no X: each match is one byte, but the preferred `\w+X` lives to
    // the haystack's end, so each search reads the rest of it. Twice the haystack is four times
    // the work: the iteration is quadratic, in every leftmost-first engine (regex's too), and
    // `Regex.findAll` says so.
    const small = try iterationWork("\\w+X|\\w", try repeatText(a, "w", 1000));
    const large = try iterationWork("\\w+X|\\w", try repeatText(a, "w", 2000));
    try expect.equal(@as(usize, 1000), small.matches);
    try testing.expect(large.work >= 3 * small.work and large.work <= 5 * small.work);
}

// The strategies.

test "a pattern whose every match ends at the haystack's end is read back from there, and never forward" {
    const Strategy = @import("strategy.zig").Strategy;
    const chosen = [_]struct { pattern: []const u8, syntax: Syntax = .{}, want: Strategy }{
        .{ .pattern = "\\w+\\z", .want = .reverse_anchored },
        .{ .pattern = "a$|b\\z", .want = .reverse_anchored },
        .{ .pattern = "a$", .syntax = ecma, .want = .reverse_anchored },
        .{ .pattern = "(?m)a$", .want = .core },
        .{ .pattern = "a$|b", .want = .core },
        .{ .pattern = "^a$", .want = .core },
        .{ .pattern = "a", .want = .core },
    };
    for (chosen) |case| {
        var re = try compiled(case.pattern, case.syntax);
        defer re.deinit();
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        try expect.equal(case.want, re.strategy);
    }
    var re = try compiled("(\\w+)\\z", .{});
    defer re.deinit();
    // The work is the tail's, whatever comes before it: the states built and the bytes read, each
    // in a cache of its own.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var work: [2]u64 = undefined;
    for ([_]usize{ 1000, 4000 }, 0..) |n, i| {
        var cache = try re.cache(gpa);
        defer cache.deinit();
        const h = try std.mem.concat(arena.allocator(), u8, &.{ try repeatText(arena.allocator(), "ab ", n), "end" });
        try expect.equal(Regex.Span{ .start = h.len - 3, .end = h.len }, (try re.find(&cache, h, .{})).?);
        try expect.equal(.reverse_anchored, cache.last);
        try expect.equal(0, cache.lazy.?.visited + cache.pike.visited + cache.back.?.explored);
        work[i] = cache.reverse.?.visited;
        const groups = (try re.captures(&cache, h, .{})).?;
        try expect.equal(Regex.Span{ .start = h.len - 3, .end = h.len }, groups[1].?);
        // A span short of the end holds no match; anchored, the match starts at the span's start.
        try expect.equal(null, (try re.find(&cache, h, .{ .span = .{ .start = 0, .end = h.len - 1 } })));
        try expect.equal(null, (try re.find(&cache, h, .{ .span = .{ .start = h.len - 4, .end = h.len }, .anchored = .start })));
        try expect.equal(Regex.Span{ .start = h.len - 2, .end = h.len }, (try re.find(&cache, h, .{ .span = .{ .start = h.len - 2, .end = h.len }, .anchored = .start })).?);
    }
    try expect.equal(work[0], work[1]);
    var cache = try re.cache(gpa);
    defer cache.deinit();
    try testing.expect((try re.isMatch(&cache, "x end", .{})) and !(try re.isMatch(&cache, "end ", .{})));
    // A quit reading back goes on as the core strategy, which says how it went.
    var wide = try compiled("\\Bfoo\\z", .{});
    defer wide.deinit();
    var wide_cache = try wide.cache(gpa);
    defer wide_cache.deinit();
    try expect.equal(Regex.Span{ .start = 2, .end = 5 }, (try wide.find(&wide_cache, "\u{e9}foo", .{})).?);
    try expect.equal(.lazy_dfa_fell_back, wide_cache.last);
}

test "captures are the backtracker's over the match alone where the lazy DFAs found it" {
    // Not one-pass: `a` leads two ways.
    var re = try compiled("(a|ab)(c|bcd)?", .{});
    defer re.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var work: [2]u64 = undefined;
    for ([_]usize{ 1000, 4000 }, 0..) |n, i| {
        var cache = try re.cache(gpa);
        defer cache.deinit();
        const h = try std.mem.concat(arena.allocator(), u8, &.{ try repeatText(arena.allocator(), "x", n), "abcd" });
        const groups = (try re.captures(&cache, h, .{})).?;
        try expect.equal(.reverse_dfa, cache.last_start);
        try expect.equal(.backtrack, cache.last_slots);
        try expect.equalSlices(?Regex.Span, &.{ .{ .start = n, .end = n + 4 }, .{ .start = n, .end = n + 1 }, .{ .start = n + 1, .end = n + 4 } }, groups);
        try expect.equal(0, cache.pike.visited);
        work[i] = cache.back.?.explored;
    }
    // The backtracker reads the match, not what comes before it.
    try expect.equal(work[0], work[1]);
}

// The bounded backtracker.

test "the bounded backtracker explores each state and position once, and leaves longer spans and deep stacks to the PikeVM" {
    // Work: at most one exploration per (state, bit, position), whatever the pattern.
    for ([_]struct { pattern: []const u8, syntax: Syntax = .{} }{
        .{ .pattern = "(a*)*b" },
        .{ .pattern = "(a|a)*b" },
        .{ .pattern = "(x+x+)+y" },
        .{ .pattern = "(a*)*b", .syntax = ecma },
    }) |case| {
        var re = try compiled(case.pattern, case.syntax);
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        const fill = case.pattern[1];
        var h: [200]u8 = undefined;
        @memset(&h, fill);
        var slots: [4]?usize = undefined;
        try expect.equal(null, try bounded.search(&re.nfa, &cache.back.?, .of(&h), &slots));
        try testing.expect(cache.back.?.explored <= re.backtracker.?.threads * (h.len + 1));
    }
    // A span longer than the bits hold is the PikeVM's; one that fits, the backtracker's.
    var re = try Regex.compile(gpa, "(a|ab)+", .{ .limits = .{ .backtrack = .literal("4KiB") } });
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const longest = re.backtracker.?.longest().?;
    var a: std.heap.ArenaAllocator = .init(gpa);
    defer a.deinit();
    const short = try repeatText(a.allocator(), "a", 4);
    try testing.expect(try re.captures(&cache, short, .{}) != null);
    try expect.equal(.backtrack, cache.last_slots);
    const long = try repeatText(a.allocator(), "a", longest + 1);
    const groups = (try re.captures(&cache, long, .{})).?;
    try expect.equal(.pikevm, cache.last_slots);
    try expect.equal(Regex.Span{ .start = long.len - 1, .end = long.len }, groups[1].?);
    // `(a|ab)*` waits on two alternatives per a: past the stack, the PikeVM answers.
    var deep = try Regex.compile(gpa, "(a|ab)*", .{ .limits = .{ .backtrack = .literal("4KiB") } });
    defer deep.deinit();
    var deep_cache = try deep.cache(gpa);
    defer deep_cache.deinit();
    const run = try repeatText(a.allocator(), "a", @min(deep.backtracker.?.longest().?, 1000));
    const deep_groups = (try deep.captures(&deep_cache, run, .{})).?;
    try expect.equal(.backtrack_fell_back, deep_cache.last_slots);
    try expect.equal(Regex.Span{ .start = run.len - 1, .end = run.len }, deep_groups[1].?);
}

// The one-pass DFA.

test "a one-pass pattern's captures follow one path; a pattern where a byte leads two ways has no one-pass DFA" {
    for ([_]struct { pattern: []const u8, syntax: Syntax = .{}, onepass: bool }{
        .{ .pattern = "(\\w+)-(\\d+)", .onepass = true },
        .{ .pattern = "a+b", .onepass = true },
        .{ .pattern = "(a)(b)?", .onepass = true },
        .{ .pattern = "(?i)([a-z]+)@([a-z]+)\\.com", .onepass = true },
        .{ .pattern = "\\bfoo\\b", .onepass = true },
        .{ .pattern = "(a|ab)", .onepass = false },
        .{ .pattern = "\\ba|a", .onepass = false },
        .{ .pattern = "(a*)*", .onepass = false },
        .{ .pattern = "(\\w+)(\\d+)", .onepass = false },
        // ECMAScript's iterations clear their captures: not a path's alone.
        .{ .pattern = "(a)*", .syntax = ecma, .onepass = false },
        .{ .pattern = "(a)*", .onepass = true },
    }) |case| {
        var re = try compiled(case.pattern, case.syntax);
        defer re.deinit();
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        try expect.equal(case.onepass, re.engines().onepass);
    }
    // Leftmost-first: greedy, the b is taken over the match; lazy, the match wins.
    for ([_]struct { pattern: []const u8, end: usize }{ .{ .pattern = "ab?", .end = 2 }, .{ .pattern = "ab??", .end = 1 } }) |case| {
        var re = try compiled(case.pattern, .{});
        defer re.deinit();
        var slots: [2]?usize = undefined;
        try expect.equal(case.end, onepass.search(&re.onepass.?, .of("ab"), &slots).?);
    }
    // Through the public engine: the lazy DFAs find the match, the one-pass DFA its groups.
    var re = try compiled("(\\w+)-(\\d+)", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const groups = (try re.captures(&cache, "id: abc-123!", .{})).?;
    try expect.equal(.onepass, cache.last_slots);
    try expect.equalSlices(?Regex.Span, &.{ .{ .start = 4, .end = 11 }, .{ .start = 4, .end = 7 }, .{ .start = 8, .end = 11 } }, groups);
}

// The prefilters.

const prefilter = @import("prefilter.zig");
const literals = @import("hir/literals.zig");

fn anyPrefilter(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    // Literals over a small alphabet, so they occur; a rare byte among them, so a prefilter is chosen.
    const alphabet_ = "abc\x00\x01xyz";
    var lits: std.ArrayList([]const u8) = .empty;
    for (0..shakedown.gen.intRange(s, usize, 1, 8)) |_| {
        const lit = try a.alloc(u8, shakedown.gen.intRange(s, usize, 1, 5));
        for (lit) |*b| b.* = alphabet_[shakedown.gen.intRange(s, usize, 0, alphabet_.len - 1)];
        try lits.append(a, lit);
    }
    const seq = try literals.Seq.exactOf(a, lits.items);
    // Teddy where this CPU has its kernel, or Aho-Corasick: both reached.
    const kernel = if (shakedown.gen.boolean(s)) prefilter.teddyKernel() else null;
    var p = try prefilter.chooseWith(case.gpa, &seq, 1 << 20, kernel) orelse return;
    defer p.deinit(case.gpa);
    const h = try a.alloc(u8, shakedown.gen.intRange(s, usize, 0, 80));
    for (h) |*b| b.* = alphabet_[shakedown.gen.intRange(s, usize, 0, alphabet_.len - 1)];
    const start = shakedown.gen.intRange(s, usize, 0, h.len);
    const end = shakedown.gen.intRange(s, usize, start, h.len);
    case.note("{any} in {any} [{d}, {d})", .{ lits.items, h, start, end });
    // A plain scan: the first position where a literal starts (bytes) or is whole (pair).
    var want: ?usize = null;
    var at = start;
    scan: while (at < end) : (at += 1) for (lits.items) |lit| switch (p) {
        .bytes => if (h[at] == lit[0]) {
            want = at;
            break :scan;
        },
        .pair, .aho, .teddy => if (at + lit.len <= end and std.mem.eql(u8, h[at..][0..lit.len], lit)) {
            want = at;
            break :scan;
        },
    };
    try expect.equal(want, p.find(h, start, end));
    reached_prefilter[@backingInt(p)] += 1;
}

var reached_prefilter: [4]usize = .{ 0, 0, 0, 0 };

test "fuzz: a prefilter finds the first place a literal starts, as a plain scan does" {
    reached_prefilter = .{ 0, 0, 0, 0 };
    try shakedown.check(gpa, {}, anyPrefilter, .{ .cases = 6000, .seed = 0x9fe });
    // Under Zig's fuzzer the property runs the fuzzer's inputs, not these cases: nothing to count.
    if (fuzzing) return;
    errdefer std.debug.print("{any}\n", .{reached_prefilter});
    try testing.expect(reached_prefilter[0] > 300 and reached_prefilter[1] > 300 and reached_prefilter[2] > 300);
    // Teddy where this CPU has a kernel for it.
    if (prefilter.teddyKernel() != null) try testing.expect(reached_prefilter[3] > 300);
}

test "a prefilter skips what cannot start a match, the literal strategy answers alone, and one that stops every few bytes is set aside" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // `needle\d+` over text: the lazy DFA reads a few bytes per candidate, not the haystack.
    const h = try std.mem.concat(a, u8, &.{ try repeatText(a, "a quiet line of text, no match here. ", 400), "needle42" });
    var re = try compiled("needle\\d+", .{});
    defer re.deinit();
    try testing.expect(re.engines().prefilter);
    var cache = try re.cache(gpa);
    defer cache.deinit();
    try expect.equal(Regex.Span{ .start = h.len - 8, .end = h.len }, (try re.find(&cache, h, .{})).?);
    try expect.equal(.lazy_dfa, cache.last);
    try testing.expect(cache.lazy.?.candidates >= 1 and cache.lazy.?.skipped >= h.len - 8 - 64);
    var off = try Regex.compile(gpa, "needle\\d+", .{ .prefilter = false });
    defer off.deinit();
    var off_cache = try off.cache(gpa);
    defer off_cache.deinit();
    try expect.equal((try re.find(&cache, h, .{})), (try off.find(&off_cache, h, .{})));
    try testing.expect(cache.lazy.?.visited * 10 < off_cache.lazy.?.visited);
    // A literal, and single bytes: the prefilter alone, the leftmost one's.
    for ([_]struct { pattern: []const u8, haystack: []const u8, want: ?Regex.Span }{
        .{ .pattern = "needle", .haystack = "hay needle hay", .want = .{ .start = 4, .end = 10 } },
        .{ .pattern = "(needle)", .haystack = "hay needle", .want = .{ .start = 4, .end = 10 } },
        .{ .pattern = "x|y|z", .haystack = "abzyx", .want = .{ .start = 2, .end = 3 } },
        .{ .pattern = "needle", .haystack = "hay", .want = null },
    }) |case| {
        var lit = try compiled(case.pattern, .{});
        defer lit.deinit();
        var lit_cache = try lit.cache(gpa);
        defer lit_cache.deinit();
        const Strategy = @import("strategy.zig").Strategy;
        try expect.equal(Strategy.literal, lit.strategy);
        try expect.equal(case.want, (try lit.find(&lit_cache, case.haystack, .{})));
        try expect.equal(case.want != null, (try lit.isMatch(&lit_cache, case.haystack, .{})));
    }
    // Many literals: Aho-Corasick finds where one starts.
    var many = try compiled("(?:apple|banana|cherry|damson|elder)\\d", .{});
    defer many.deinit();
    if (prefilter.teddyKernel() != null) try testing.expect(many.prefilter.? == .teddy) else try testing.expect(many.prefilter.? == .aho);
    var many_cache = try many.cache(gpa);
    defer many_cache.deinit();
    const fruit = try std.mem.concat(a, u8, &.{ try repeatText(a, "a quiet line of text. ", 500), "cherry7" });
    try expect.equal(Regex.Span{ .start = fruit.len - 7, .end = fruit.len }, (try many.find(&many_cache, fruit, .{})).?);
    try testing.expect(many_cache.lazy.?.skipped >= fruit.len - 7 - 64);
    // `\x00y` over zeros: a candidate at every byte, so after sixteen it is set aside.
    var zeros = try compiled("(?-u:\\x00)y", .{});
    defer zeros.deinit();
    var zeros_cache = try zeros.cache(gpa);
    defer zeros_cache.deinit();
    const z = try a.alloc(u8, 4096);
    @memset(z, 0);
    try expect.equal(null, (try zeros.find(&zeros_cache, z, .{})));
    try testing.expect(zeros_cache.lazy.?.candidates <= 16);
}

// The reverse suffix strategy.

test "the reverse suffix strategy leads only where the suffix's order is the matches' order" {
    const Strategy = @import("strategy.zig").Strategy;
    for ([_]struct { pattern: []const u8, haystack: []const u8, want: ?Regex.Span, strategy: Strategy }{
        // An earlier-starting match can end past the first z: not taken, and the answer stands.
        .{ .pattern = "[0-9a-q][^x]*zz|bz", .haystack = "abzz", .want = .{ .start = 0, .end = 4 }, .strategy = .core },
        // Q's length is fixed.
        .{ .pattern = "[A-Z][0-9]XYZ", .haystack = "a1XYZ B2XYZ", .want = .{ .start = 6, .end = 11 }, .strategy = .reverse_suffix },
        // Q cannot read X.
        .{ .pattern = "\\d+XYZ", .haystack = "XYZ 12XYZ", .want = .{ .start = 4, .end = 9 }, .strategy = .reverse_suffix },
        // \\s+ ends Q and shares nothing with \\w or the suffix.
        .{ .pattern = "\\w+\\s+Holmes", .haystack = "Mr Sherlock  Holmes", .want = .{ .start = 3, .end = 19 }, .strategy = .reverse_suffix },
        // \\s begins Q and shares nothing with the rest.
        .{ .pattern = "\\s[A-Za-z]{0,12}ing", .haystack = "a thing sing", .want = .{ .start = 1, .end = 7 }, .strategy = .reverse_suffix },
        .{ .pattern = "\\d+XYZ", .haystack = "XYZ", .want = null, .strategy = .reverse_suffix },
    }) |case| {
        var re = try compiled(case.pattern, .{});
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        errdefer std.debug.print("/{s}/ on {s}\n", .{ case.pattern, case.haystack });
        try expect.equal(case.strategy, re.strategy);
        try expect.equal(case.want, (try re.find(&cache, case.haystack, .{})));
        if (case.strategy == .reverse_suffix and case.want != null) try expect.equal(.reverse_suffix, cache.last);
    }
    // Reading back from one occurrence after another never reads a byte twice: where it would,
    // the core strategy answers.
    var re = try compiled("\\d+XYZ", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    try expect.equal(Regex.Span{ .start = 0, .end = 7 }, (try re.find(&cache, "1234XYZ", .{})).?);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const digits = try std.mem.concat(arena.allocator(), u8, &.{ try repeatText(arena.allocator(), "1", 2000), "XYZXYZ" });
    try expect.equal(Regex.Span{ .start = 0, .end = 2003 }, (try re.find(&cache, digits, .{})).?);
}

test "a chain of repetitions as long as the pattern compiles, and is searched" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const chain = try repeatText(a, "+", 65_000);
    for ([_]struct { pattern: []const u8, haystack: []const u8, want: ?Regex.Span }{
        .{ .pattern = try std.mem.concat(a, u8, &.{ "[a-z]", chain, "b" }), .haystack = "1xxb", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = try std.mem.concat(a, u8, &.{ "[0-9]b", chain }), .haystack = "b1bb", .want = .{ .start = 1, .end = 4 } },
    }) |case| {
        var re = try compiled(case.pattern, .{});
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        try expect.equal(case.want, try re.find(&cache, case.haystack, .{}));
    }
}

/// An allocator that holds at most `limit` bytes at once, and is out of memory past them.
const Capped = struct {
    child: std.mem.Allocator,
    limit: usize,
    held: usize = 0,

    fn allocator(c: *Capped) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn fits(c: *const Capped, from: usize, to: usize) bool {
        return c.held - from + to <= c.limit;
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const c: *Capped = @ptrCast(@alignCast(ctx));
        if (!c.fits(0, len)) return null;
        const p = c.child.rawAlloc(len, alignment, ret) orelse return null;
        c.held += len;
        return p;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const c: *Capped = @ptrCast(@alignCast(ctx));
        if (!c.fits(memory.len, new_len) or !c.child.rawResize(memory, alignment, new_len, ret)) return false;
        c.held = c.held - memory.len + new_len;
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const c: *Capped = @ptrCast(@alignCast(ctx));
        if (!c.fits(memory.len, new_len)) return null;
        const p = c.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        c.held = c.held - memory.len + new_len;
        return p;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const c: *Capped = @ptrCast(@alignCast(ctx));
        c.held -= memory.len;
        c.child.rawFree(memory, alignment, ret);
    }
};

test "a compile holds a small multiple of its limits, whatever the pattern's literals and lookarounds" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cap = 192 * 1024 * 1024;
    for ([_]struct { pattern: []const u8, syntax: Syntax = .{} }{
        // 250 literals carried across as many assertions as the pattern holds, read forward, as a
        // repetition's operand, and backward.
        .{ .pattern = try std.mem.concat(a, u8, &.{ "[a-e][a-e][a-j]", try repeatText(a, "^", 65_500) }) },
        .{ .pattern = try std.mem.concat(a, u8, &.{ "[a-e][a-e][a-j]", try repeatText(a, "(?:)?", 13_000) }) },
        .{ .pattern = try std.mem.concat(a, u8, &.{ "\\w", try repeatText(a, "^", 65_500), "[a-e][a-e][a-j]" }) },
        // Lookarounds each within the limit alone, and many small ones: every automaton of the
        // pattern, with the tables beside them, is within it together.
        .{ .pattern = try repeatText(a, "(?=(?:a{999}){150})", 50), .syntax = ecma },
        .{ .pattern = try repeatText(a, "(?=)", 8192), .syntax = ecma },
        // Groups in as many bodies: each body's automaton counts the pattern's groups, and holds
        // nothing for the others'.
        .{ .pattern = try repeatText(a, "(?=(a))", 5000), .syntax = ecma },
    }) |case| {
        var capped: Capped = .{ .child = gpa, .limit = cap };
        if (Regex.compile(capped.allocator(), case.pattern, .{ .syntax = case.syntax })) |compiled_re| {
            var re = compiled_re;
            re.deinit();
        } else |err| try expect.equal(error.TooLarge, err);
        try expect.equal(0, capped.held);
    }
}

test "a set's compile holds a small multiple of its limits, however many its patterns" {
    // Each pattern's classes are translated within the limit; 300 of them are far past it.
    const words = try repeatText(gpa, "\\w", 50);
    defer gpa.free(words);
    const patterns: [300][]const u8 = @splat(words);
    var capped: Capped = .{ .child = gpa, .limit = 192 * 1024 * 1024 };
    var diagnostics: Regex.Diagnostics = .{};
    try expect.failure(error.TooLarge, Set.compile(capped.allocator(), &patterns, .{ .diagnostics = &diagnostics }));
    try expect.equal(.nfa_too_large, diagnostics.reason);
    // The set is too large, no one pattern of it.
    try expect.equal(null, diagnostics.pattern);
    try expect.equal(0, capped.held);
}

test "a pattern's lookarounds are charged to Limits.nfa together" {
    const one = "(?<=(?:a{999}){20}b)";
    var alone = try compiled(one, ecma);
    alone.deinit();
    const twelve = try repeatText(gpa, one, 12);
    defer gpa.free(twelve);
    var diagnostics: Regex.Diagnostics = .{};
    try expect.failure(error.TooLarge, Regex.compile(gpa, twelve, .{ .syntax = ecma, .diagnostics = &diagnostics }));
    try expect.equal(.nfa_too_large, diagnostics.reason);
}

fn anySuffixed(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    // Q then a literal: some proofs hold, some do not, and the strategy is checked either way.
    const qs = [_][]const u8{ "[0-9a-q]", "[^x]*", "\\w+", "\\s+", "\\d", "[a-z]{2}", "zz", "b", "(?:ab|cd)", "[A-Z]?", "x+", "\\s" };
    const ls = [_][]const u8{ "zz", "XYZ", "ab", "z", "bz", "x" };
    var out: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(s, usize, 1, 2)) |alt| {
        if (alt > 0) try out.append(a, '|');
        for (0..shakedown.gen.intRange(s, usize, 1, 3)) |_| try out.appendSlice(a, qs[shakedown.gen.intRange(s, usize, 0, qs.len - 1)]);
        try out.appendSlice(a, ls[shakedown.gen.intRange(s, usize, 0, ls.len - 1)]);
    }
    var h: std.ArrayList(u8) = .empty;
    const bits = [_][]const u8{ "a", "b", "z", "zz", "x", "XYZ", " ", "1", "q", "cd" };
    for (0..shakedown.gen.intRange(s, usize, 0, 12)) |_| try h.appendSlice(a, bits[shakedown.gen.intRange(s, usize, 0, bits.len - 1)]);
    case.note("/{s}/ on {s}", .{ out.items, h.items });
    var re = Regex.compile(case.gpa, out.items, .{}) catch return;
    defer re.deinit();
    var alone = try Regex.compile(case.gpa, out.items, .{ .limits = .{ .lazy_dfa = .fromRaw(0), .backtrack = .fromRaw(0), .onepass = .fromRaw(0) }, .prefilter = false });
    defer alone.deinit();
    var cache = try re.cache(case.gpa);
    defer cache.deinit();
    var alone_cache = try alone.cache(case.gpa);
    defer alone_cache.deinit();
    const lo = shakedown.gen.intRange(s, usize, 0, h.items.len);
    const options: Regex.SearchOptions = .{ .span = .{ .start = lo, .end = h.items.len } };
    try expect.equal((try alone.find(&alone_cache, h.items, options)), (try re.find(&cache, h.items, options)));
    if (re.strategy == .reverse_suffix) suffixed.taken += 1 else suffixed.refused += 1;
}

var suffixed: struct { taken: usize = 0, refused: usize = 0 } = .{};

test "fuzz: the reverse suffix strategy finds what the PikeVM finds, where it leads and where it is refused" {
    suffixed = .{};
    try shakedown.check(gpa, {}, anySuffixed, .{ .cases = 4000, .seed = 0x5ff });
    // Under Zig's fuzzer the property runs the fuzzer's inputs, not these cases: nothing to count.
    if (fuzzing) return;
    errdefer std.debug.print("{any}\n", .{suffixed});
    try testing.expect(suffixed.taken > 500 and suffixed.refused > 500);
}

// The reverse inner strategy.

test "the reverse inner strategy leads only where the inner literals' order is the matches' order" {
    const Strategy = @import("strategy.zig").Strategy;
    for ([_]struct { pattern: []const u8, haystack: []const u8, want: ?Regex.Span, strategy: Strategy }{
        // \w reads no @: the occurrence cannot lie inside an earlier match's \w+. (With a
        // literal end, `\w+@\w+\.com`, the reverse suffix strategy leads instead.)
        .{ .pattern = "\\w+@\\w+", .haystack = "mail me: ann@example or", .want = .{ .start = 9, .end = 20 }, .strategy = .reverse_inner },
        .{ .pattern = "\\w+@\\w+", .haystack = "a@ @b", .want = null, .strategy = .reverse_inner },
        // Anchored at the start, the forward search ends where the match cannot go on: nothing
        // is scanned for past it.
        .{ .pattern = "^[a-z]+@x", .haystack = "ann@x", .want = .{ .start = 0, .end = 5 }, .strategy = .core },
        .{ .pattern = "^[a-z]+@x", .haystack = "1 ann@x", .want = null, .strategy = .core },
        // P is one alternation that reads z: nothing proves it, so not taken.
        .{ .pattern = "(?:[0-9a-q][^x]*z|b)z+", .haystack = "abzz", .want = .{ .start = 0, .end = 4 }, .strategy = .core },
    }) |case| {
        var re = try compiled(case.pattern, .{});
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        errdefer std.debug.print("/{s}/ on {s}\n", .{ case.pattern, case.haystack });
        try expect.equal(case.strategy, re.strategy);
        try expect.equal(case.want, (try re.find(&cache, case.haystack, .{})));
        if (case.strategy == .reverse_inner and case.want != null) try expect.equal(.reverse_inner, cache.last);
    }
}

fn anyInner(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    // P, an inner literal, and what follows: some proofs hold, some do not.
    const ps = [_][]const u8{ "[0-9a-q]", "[^x]*", "\\w+", "\\s+", "\\d", "[a-z]{2}", "b", "(?:ab|cd)", "x+", "\\s", "(?:a|bz)" };
    const ls = [_][]const u8{ "@", "zz", "XY", "z", "-" };
    const xs = [_][]const u8{ "", "\\w+", "\\d*", "[a-z]", "(?:q|zz)" };
    var out: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(s, usize, 1, 3)) |_| try out.appendSlice(a, ps[shakedown.gen.intRange(s, usize, 0, ps.len - 1)]);
    try out.appendSlice(a, ls[shakedown.gen.intRange(s, usize, 0, ls.len - 1)]);
    try out.appendSlice(a, xs[shakedown.gen.intRange(s, usize, 0, xs.len - 1)]);
    var h: std.ArrayList(u8) = .empty;
    const bits = [_][]const u8{ "a", "b", "z", "zz", "x", "XY", " ", "1", "q", "cd", "@", "-" };
    for (0..shakedown.gen.intRange(s, usize, 0, 14)) |_| try h.appendSlice(a, bits[shakedown.gen.intRange(s, usize, 0, bits.len - 1)]);
    case.note("/{s}/ on {s}", .{ out.items, h.items });
    var re = Regex.compile(case.gpa, out.items, .{}) catch return;
    defer re.deinit();
    var alone = try Regex.compile(case.gpa, out.items, .{ .limits = .{ .lazy_dfa = .fromRaw(0), .backtrack = .fromRaw(0), .onepass = .fromRaw(0) }, .prefilter = false });
    defer alone.deinit();
    var cache = try re.cache(case.gpa);
    defer cache.deinit();
    var alone_cache = try alone.cache(case.gpa);
    defer alone_cache.deinit();
    const lo = shakedown.gen.intRange(s, usize, 0, h.items.len);
    const options: Regex.SearchOptions = .{ .span = .{ .start = lo, .end = h.items.len } };
    try expect.equal((try alone.find(&alone_cache, h.items, options)), (try re.find(&cache, h.items, options)));
    if (re.strategy == .reverse_inner) inner_reached.taken += 1 else inner_reached.refused += 1;
}

var inner_reached: struct { taken: usize = 0, refused: usize = 0 } = .{};

test "fuzz: the reverse inner strategy finds what the PikeVM finds, where it leads and where it is refused" {
    inner_reached = .{};
    try shakedown.check(gpa, {}, anyInner, .{ .cases = 4000, .seed = 0x1a3e });
    // Under Zig's fuzzer the property runs the fuzzer's inputs, not these cases: nothing to count.
    if (fuzzing) return;
    errdefer std.debug.print("{any}\n", .{inner_reached});
    try testing.expect(inner_reached.taken > 500 and inner_reached.refused > 500);
}

// The whole pipeline on any bytes.

fn anyBytes(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    const pattern = try a.alloc(u8, shakedown.gen.intRange(s, usize, 0, 24));
    for (pattern) |*b| b.* = shakedown.gen.intRange(s, u8, 0, 255);
    const options = [_]Syntax{ .{}, .{ .unicode = false }, .{ .unicode = false, .utf8 = false }, ecma, .{ .dialect = .ecmascript, .unicode = false }, .{ .dialect = .ecmascript, .unicode_sets = true } };
    const syntax = options[shakedown.gen.intRange(s, usize, 0, options.len - 1)];
    const haystack = try a.alloc(u8, shakedown.gen.intRange(s, usize, 0, 32));
    for (haystack) |*b| b.* = shakedown.gen.intRange(s, u8, 0, 255);
    case.note("{any} {any} on {any}", .{ pattern, syntax, haystack });
    var d: Regex.Diagnostics = .{};
    var re = Regex.compile(case.gpa, pattern, .{ .syntax = syntax, .diagnostics = &d }) catch |err| switch (err) {
        error.Invalid, error.Unsupported, error.TooLarge => {
            // Every refusal says where and why, inside the pattern.
            try testing.expect(d.reason != .none and d.span.start <= d.span.end and d.span.end <= pattern.len);
            return;
        },
        error.OutOfMemory => return err,
    };
    defer re.deinit();
    var alone = try Regex.compile(case.gpa, pattern, .{ .syntax = syntax, .limits = .{ .lazy_dfa = .fromRaw(0), .backtrack = .fromRaw(0), .onepass = .fromRaw(0) }, .prefilter = false });
    defer alone.deinit();
    var cache = try re.cache(case.gpa);
    defer cache.deinit();
    var alone_cache = try alone.cache(case.gpa);
    defer alone_cache.deinit();
    try expect.equal((try alone.find(&alone_cache, haystack, .{})), (try re.find(&cache, haystack, .{})));
    try expect.equal((try alone.isMatch(&alone_cache, haystack, .{})), (try re.isMatch(&cache, haystack, .{})));
    try expect.equal((try alone.captures(&alone_cache, haystack, .{})) != null, (try re.captures(&cache, haystack, .{})) != null);
    var it = re.findAll(&cache, haystack, .{});
    var count: usize = 0;
    while (try it.next()) |_| count += 1;
    try testing.expect(count <= haystack.len + 1);
    compiled_bytes += 1;
}

var compiled_bytes: usize = 0;

test "fuzz: any bytes as a pattern in any dialect are refused by name, or compile to engines that agree with the PikeVM alone" {
    compiled_bytes = 0;
    try shakedown.check(gpa, {}, anyBytes, .{ .cases = 4000, .seed = 0xb17e });
    // Under Zig's fuzzer the property runs the fuzzer's inputs, not these cases: nothing to count.
    if (fuzzing) return;
    try testing.expect(compiled_bytes > 300);
}

test "Teddy runs on the widest kernel this CPU has, says which, and finds what a plain search finds" {
    const builtin = @import("builtin");
    const ladar = @import("ladar");
    const kernel = prefilter.teddyKernel();
    // The test log's record of which kernel ran: on an x86-64 runner with AVX2, the AVX2 one,
    // except under Zig's own x86-64 backend (Debug's default on Linux), where ladar reports AVX2
    // only when the target guarantees it, so the SSSE3 kernel runs.
    std.debug.print("spectra: Teddy kernel on this CPU: {s}\n", .{if (kernel) |k| @tagName(k) else "none"});
    if (comptime builtin.target.cpu.arch == .x86_64 and ladar.available(.x86_avx2)) {
        if (ladar.has(.x86_avx2)) try expect.equal(prefilter.Kernel.x86_avx2, kernel.?);
    }
    // The "Teddy on AVX2" job's build: it exists to show the AVX2 kernel ran, so any other
    // CPU or build fails it by name, never passing on SSSE3.
    if (@import("teddy_job").require_avx2) {
        if (comptime builtin.target.cpu.arch != .x86_64 or !ladar.available(.x86_avx2)) return error.Avx2KernelNotBuilt;
        if (!ladar.has(.x86_avx2)) return error.CpuHasNoAvx2;
        try expect.equal(prefilter.Kernel.x86_avx2, kernel.?);
    }
    const k = kernel orelse return;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const a = state.allocator();
    const pattern = "(?:alpha|bravo|charlie|delta|echo|foxtrot|golf|hotel|india|juliet)\\d";
    var re = try compiled(pattern, .{});
    defer re.deinit();
    try testing.expect(re.prefilter.? == .teddy and re.prefilter.?.teddy.kernel == k);
    var plain = try Regex.compile(gpa, pattern, .{ .prefilter = false });
    defer plain.deinit();
    var c = try re.cache(gpa);
    defer c.deinit();
    var pc = try plain.cache(gpa);
    defer pc.deinit();
    // A long haystack, the literals spread through it, across many of the kernel's blocks.
    var prng: std.Random.DefaultPrng = .init(0x7edd);
    const random = prng.random();
    const words = [_][]const u8{ "alpha1", "bravo", "charlie2", "delt", "echo3", "foxtrot", "golf4", "hote", "india5", "juliet6" };
    var hay: std.ArrayList(u8) = .empty;
    while (hay.items.len < 20_000) {
        if (random.uintLessThan(usize, 20) == 0) try hay.appendSlice(a, words[random.uintLessThan(usize, words.len)]) else try hay.append(a, "abcdefghijklmnopqrstuvwxyz0123456789 "[random.uintLessThan(usize, 37)]);
    }
    var it = re.findAll(&c, hay.items, .{});
    var pit = plain.findAll(&pc, hay.items, .{});
    var n: usize = 0;
    while (try pit.next()) |want| : (n += 1) try expect.equal(want, (try it.next()).?);
    try expect.equal(null, try it.next());
    try testing.expect(n > 100);
}
