//! Lookaround through the public engine (docs/design.md, Lookaround): find,
//! captures, is-match and every match of patterns with lookarounds, against ECMA-262's own
//! matcher (testing/ecma.zig), which evaluates each lookaround afresh wherever a path reaches it;
//! the oracle's limit refused by name before a byte is read; zod's patterns.
const std = @import("std");
const shakedown = @import("shakedown");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");
const Syntax = @import("Syntax.zig");
const Ast = @import("syntax/Ast.zig");
const parse_mod = @import("syntax/parse.zig");
const translate_mod = @import("hir/translate.zig");
const spec = @import("testing/ecma.zig");
const grammar = @import("testing/grammar.zig");
const lazy = @import("lazy.zig");
const testing = std.testing;
const expect = @import("shakedown").expect;
const fuzzing = @import("builtin").fuzz;
const gpa = testing.allocator;

const ecma: Syntax = .{ .dialect = .ecmascript, .unicode = true };

fn span(start: usize, end: usize) ?Regex.Span {
    return .{ .start = start, .end = end };
}

test "lookahead and lookbehind, positive and negative, nested, through every search" {
    const cases = [_]struct { pattern: []const u8, haystack: []const u8, want: ?Regex.Span }{
        .{ .pattern = "a(?=b)", .haystack = "aab", .want = span(1, 2) },
        .{ .pattern = "a(?!b)", .haystack = "aba", .want = span(2, 3) },
        .{ .pattern = "(?<=\\$)\\d+", .haystack = "cost $42", .want = span(6, 8) },
        .{ .pattern = "(?<!\\$)\\b\\d+", .haystack = "$1 and 23", .want = span(7, 9) },
        .{ .pattern = "(?<=a(?=b)b)c", .haystack = "acabc", .want = span(4, 5) },
        .{ .pattern = "(?=a(?<!xa)b)\\w+", .haystack = "xab ab", .want = span(4, 6) },
        .{ .pattern = "(?<=^|,)\\w+(?=,|$)", .haystack = "a,bc,d", .want = span(0, 1) },
        .{ .pattern = "q(?=u)", .haystack = "qatar", .want = null },
        // A lookaround inside a group inside a body, among the body's other parts.
        .{ .pattern = "(?=(?:a(?<=a))b)", .haystack = "xab", .want = span(1, 1) },
        .{ .pattern = "(?<=x(?:(?=a)a(?!c)))b", .haystack = "ab xab", .want = span(5, 6) },
        // Unbounded bodies, both ways.
        .{ .pattern = "(?<=a.*)z", .haystack = "zz a z", .want = span(5, 6) },
        .{ .pattern = "\\w(?=.*!$)", .haystack = "ab!", .want = span(0, 1) },
    };
    for (cases) |case| {
        errdefer std.debug.print("/{s}/ on {s}\n", .{ case.pattern, case.haystack });
        var re = try Regex.compile(gpa, case.pattern, .{ .syntax = ecma });
        defer re.deinit();
        var c = try re.cache(gpa);
        defer c.deinit();
        try expect.equal(case.want, try re.find(&c, case.haystack, .{}));
        try expect.equal(Regex.Cache.Path.lookaround_lazy_dfa, c.last);
        try expect.equal(case.want != null, try re.isMatch(&c, case.haystack, .{}));
        try expect.equal(Regex.Cache.Path.lookaround_scan_lazy_dfa, c.last);
    }
    // Every match in turn: the rows built once for the haystack.
    var re = try Regex.compile(gpa, "(?<=,)\\w+", .{ .syntax = ecma });
    defer re.deinit();
    var c = try re.cache(gpa);
    defer c.deinit();
    var it = re.findAll(&c, "a,bc,,d", .{});
    try expect.equal(span(2, 4), try it.next());
    try expect.equal(span(6, 7), try it.next());
    try expect.equal(null, try it.next());
}

test "a lookaround inside a group of another's body is that body's alone" {
    var re = try Regex.compile(gpa, "(?=((?:a(?<=(a)))b))", .{ .syntax = ecma });
    defer re.deinit();
    try expect.equal(0, re.look.?.search.rows[1].parent);
    var c = try re.cache(gpa);
    defer c.deinit();
    const groups = (try re.captures(&c, "xab", .{})).?;
    try expect.equal(span(1, 1), groups[0]);
    try expect.equal(span(1, 3), groups[1]);
    try expect.equal(span(1, 2), groups[2]);
    try expect.equal(null, try re.find(&c, "", .{}));
    try expect.equal(false, try re.isMatch(&c, "", .{}));
}

fn compileAndFree(a: std.mem.Allocator, pattern: []const u8) !void {
    var re = try Regex.compile(a, pattern, .{ .syntax = ecma });
    re.deinit();
}

fn cacheAndFree(a: std.mem.Allocator, re: *const Regex) !void {
    var c = try re.cache(a);
    c.deinit();
}

test "a cache whose allocation fails frees what was made, the stores of the lookarounds' groups among it" {
    // Bodies with groups and without, one inside another, so tables of both kinds are half filled.
    var re = try Regex.compile(gpa, "(?=(a)(?<=(a)))(?!b)(?<=(c)?)a(?=(b))", .{ .syntax = ecma, .limits = .{ .oracle = .literal("1KiB"), .lazy_dfa = .literal("256KiB") } });
    defer re.deinit();
    try testing.checkAllAllocationFailures(gpa, cacheAndFree, .{&re});
}

test "a refusal or a failed allocation among nested lookarounds frees what was made" {
    // The inner lookaround's row is made first, under the higher number.
    try expect.failure(error.TooLarge, Regex.compile(gpa, "(?=(?=a)(?:a{999}){999})", .{ .syntax = ecma }));
    try expect.failure(error.TooLarge, Regex.compile(gpa, "(?<=(?<!b)(?:a{999}){999}(?=(c)))", .{ .syntax = ecma }));
    for ([_][]const u8{ "(?=a(?=b)c)", "(?=(a)(?<=a))b(?<!(?=c)d)" }) |pattern| {
        try testing.checkAllAllocationFailures(gpa, compileAndFree, .{pattern});
    }
}

test "zod's email pattern: every lookahead streams, so is-match stores nothing" {
    const zod = "^(?!\\.)(?!.*\\.\\.)([A-Za-z0-9_'+\\-\\.]*)[A-Za-z0-9_+-]@([A-Za-z0-9][A-Za-z0-9\\-]*\\.)+[A-Za-z]{2,}$";
    var re = try Regex.compile(gpa, zod, .{ .syntax = .{ .dialect = .ecmascript } });
    defer re.deinit();
    var c = try re.cache(gpa);
    defer c.deinit();
    try expect.equal(null, re.longestHaystack(.is_match));
    try testing.expect(try re.isMatch(&c, "ann.lee@example.com", .{}));
    try testing.expect(!try re.isMatch(&c, ".ann@example.com", .{}));
    try testing.expect(!try re.isMatch(&c, "ann..lee@example.com", .{}));
    try testing.expect(!try re.isMatch(&c, "ann@example", .{}));
    // `find` stores the rows of both lookaheads.
    try testing.expect(re.longestHaystack(.find) != null);
    try expect.equal(span(0, 19), try re.find(&c, "ann.lee@example.com", .{}));
}

test "a haystack whose rows pass Limits.oracle is refused by name, before a byte is read" {
    const tiny: @import("Limits.zig") = .{ .oracle = .fromRaw(@sizeOf(usize)) };
    // One stored row of one word: 64 positions, 63 bytes.
    const fits: [@bitSizeOf(usize) - 1]u8 = @splat('a');
    const long: [@bitSizeOf(usize)]u8 = @splat('a');

    // A lookahead is read the other way from find's scan: stored, and refused past the limit.
    var ahead = try Regex.compile(gpa, "a(?=b)", .{ .syntax = ecma, .limits = tiny });
    defer ahead.deinit();
    var ac = try ahead.cache(gpa);
    defer ac.deinit();
    try expect.equal(@as(?usize, @bitSizeOf(usize) - 1), ahead.longestHaystack(.find));
    try expect.equal(null, try ahead.find(&ac, &fits, .{}));
    try expect.failure(error.HaystackTooLong, ahead.find(&ac, &long, .{}));
    try expect.failure(error.HaystackTooLong, ahead.captures(&ac, &long, .{}));
    // Is-match reads backward and streams it: no limit.
    try expect.equal(null, ahead.longestHaystack(.is_match));
    try testing.expect(!try ahead.isMatch(&ac, &long, .{}));
    // Anchored or given a span, it reads as find does, and find's limit is its limit.
    try testing.expect(!try ahead.isMatch(&ac, &fits, .{ .anchored = .start }));
    try expect.failure(error.HaystackTooLong, ahead.isMatch(&ac, &long, .{ .anchored = .start }));
    try expect.failure(error.HaystackTooLong, ahead.isMatch(&ac, &long, .{ .span = .{ .start = 0, .end = 1 } }));

    // A lookbehind streams beside find's PikeVM: no limit there; every match in turn stores it.
    var behind = try Regex.compile(gpa, "(?<=a)b", .{ .syntax = ecma, .limits = tiny });
    defer behind.deinit();
    var bc = try behind.cache(gpa);
    defer bc.deinit();
    try expect.equal(null, behind.longestHaystack(.find));
    try expect.equal(null, behind.longestHaystack(.is_match));
    try expect.equal(@as(?usize, @bitSizeOf(usize) - 1), behind.longestHaystack(.find_all));
    var longer: [@bitSizeOf(usize) + 1]u8 = @splat('a');
    longer[longer.len - 1] = 'b';
    try expect.equal(span(longer.len - 1, longer.len), try behind.find(&bc, &longer, .{}));
    try testing.expect(try behind.captures(&bc, &longer, .{}) != null);
    try testing.expect(try behind.isMatch(&bc, &longer, .{}));
    var it = behind.findAll(&bc, &longer, .{});
    try expect.failure(error.HaystackTooLong, it.next());
}

test "the longest haystack a search takes is one it searches, however small Limits.oracle" {
    // One stored row, two, and two of which one is inside the other.
    for ([_][]const u8{ "a(?=b)", "a(?=b)(?!c)", "a(?=b(?<!c))" }) |pattern| for ([_]usize{ 0, 1, @sizeOf(usize), 2 * @sizeOf(usize) - 1, 3 * @sizeOf(usize) }) |limit| {
        errdefer std.debug.print("/{s}/ under {d} bytes\n", .{ pattern, limit });
        var re = try Regex.compile(gpa, pattern, .{ .syntax = ecma, .limits = .{ .oracle = .fromRaw(limit) } });
        defer re.deinit();
        var c = try re.cache(gpa);
        defer c.deinit();
        try expect.equal(null, try re.find(&c, "", .{}));
        const one = re.longestHaystack(.find).?;
        const all = re.longestHaystack(.find_all).?;
        const haystack = try gpa.alloc(u8, @max(one, all) + 1);
        defer gpa.free(haystack);
        @memset(haystack, 'a');
        try expect.equal(null, try re.find(&c, haystack[0..one], .{}));
        try expect.failure(error.HaystackTooLong, re.find(&c, haystack[0 .. one + 1], .{}));
        var fits = re.findAll(&c, haystack[0..all], .{});
        try expect.equal(null, try fits.next());
        var past = re.findAll(&c, haystack[0 .. all + 1], .{});
        try expect.failure(error.HaystackTooLong, past.next());
    };
}

fn expectGroups(pattern: []const u8, haystack: []const u8, want: []const ?Regex.Span) !void {
    errdefer std.debug.print("/{s}/ on {s}\n", .{ pattern, haystack });
    var re = try Regex.compile(gpa, pattern, .{ .syntax = ecma });
    defer re.deinit();
    var c = try re.cache(gpa);
    defer c.deinit();
    try expect.equalSlices(?Regex.Span, want, (try re.captures(&c, haystack, .{})).?);
}

test "a positive lookaround's groups are its first success's, read its way; a negative one's never take part" {
    // /(?=(a+))/.exec("baaabac"): "" at 1, its group the lookahead's greedy first success.
    try expectGroups("(?=(a+))", "baaabac", &.{ span(1, 1), span(1, 4) });
    // Lookbehind reads backward: the second group, read first, takes as much as it can.
    try expectGroups("(?<=(\\d+)(\\d+))$", "1053", &.{ span(4, 4), span(0, 1), span(1, 4) });
    try expectGroups("(?<=\\$(\\d+)\\.)\\d+", "cost $10.99", &.{ span(9, 11), span(6, 8) });
    // Nested both ways: the inner groups rebuilt from the outer run.
    try expectGroups("(?=(a)(?<=(a)))a", "a", &.{ span(0, 1), span(0, 1), span(0, 1) });
    // Inside a quantifier, the last taking defines them; an iteration clears them first.
    try expectGroups("(?:(?=(\\w))\\w)+", "abc", &.{ span(0, 3), span(2, 3) });
    var d: Regex.Diagnostics = .{};
    var re = try Regex.compile(gpa, "(?!(a))(\\w)", .{ .syntax = ecma });
    defer re.deinit();
    var c = try re.cache(gpa);
    defer c.deinit();
    const groups = (try re.captures(&c, "ab", .{})).?;
    try expect.equal(span(1, 2), groups[0]);
    try expect.equal(null, groups[1]);
    try expect.equal(span(1, 2), groups[2]);

    // A set searches without rows: refused by name, the pattern named.
    const sources = [_][]const u8{ "a", "(?=b)b" };
    try expect.failure(error.Unsupported, Set.compile(gpa, &sources, .{ .syntax = ecma, .diagnostics = &d }));
    try expect.equal(.unsupported_lookaround_in_set, d.reason);
    try expect.equal(1, d.pattern.?);
}

test "the lazy DFA reads up to four stored rows as columns, and past that the PikeVM answers, counted" {
    // Five lookaheads, each stored for find: past four columns.
    var five = try Regex.compile(gpa, "(?=a)(?=\\w)(?=[a-z])(?!b)(?!c)a", .{ .syntax = ecma });
    defer five.deinit();
    var fc = try five.cache(gpa);
    defer fc.deinit();
    try expect.equal(span(1, 2), try five.find(&fc, "ba", .{}));
    try expect.equal(Regex.Cache.Path.pikevm_columns, fc.last);
    // Four: the lazy DFA.
    var four = try Regex.compile(gpa, "(?=a)(?=\\w)(?=[a-z])(?!b)a", .{ .syntax = ecma });
    defer four.deinit();
    var gc = try four.cache(gpa);
    defer gc.deinit();
    try expect.equal(span(1, 2), try four.find(&gc, "ba", .{}));
    try expect.equal(Regex.Cache.Path.lookaround_lazy_dfa, gc.last);
}

test "a search starting past the haystack's start runs the streamed lanes alone up to it, on the lazy DFA" {
    var re = try Regex.compile(gpa, "(?<=a.*)b", .{ .syntax = ecma });
    defer re.deinit();
    var c = try re.cache(gpa);
    defer c.deinit();
    // The a lies before the span: the lanes read it.
    try expect.equal(span(3, 4), try re.find(&c, "axxb", .{ .span = span(2, 4) }));
    try expect.equal(Regex.Cache.Path.lookaround_lazy_dfa, c.last);
    try expect.equal(null, try re.find(&c, "xxxb", .{ .span = span(2, 4) }));
}

test "where the lazy DFA's store keeps clearing, it gives up and the PikeVM finds the same match" {
    // `(?:a|b)*a(?:a|b){5}` needs 2^6 states; a small store clears all along.
    const pattern = "(?<=x)(?:a|b)*a(?:a|b){5}(?=y)";
    var prng: std.Random.DefaultPrng = .init(0x6a1e);
    const random = prng.random();
    var hay: [4000]u8 = undefined;
    for (&hay) |*b| b.* = "ab"[random.uintLessThan(usize, 2)];
    hay[0] = 'x';
    hay[hay.len - 1] = 'y';
    var small = try Regex.compile(gpa, pattern, .{ .syntax = ecma, .limits = .{ .lazy_dfa = .literal("8KiB") } });
    defer small.deinit();
    var sc = try small.cache(gpa);
    defer sc.deinit();
    var alone = try Regex.compile(gpa, pattern, .{ .syntax = ecma, .limits = .{ .lazy_dfa = .fromRaw(0) } });
    defer alone.deinit();
    var ac = try alone.cache(gpa);
    defer ac.deinit();
    try expect.equal(try alone.find(&ac, &hay, .{}), try small.find(&sc, &hay, .{}));
    try expect.equal(Regex.Cache.Path.lookaround_lazy_dfa_fell_back, sc.last);
    try expect.equal(Regex.Cache.Path.lookaround_pikevm, ac.last);
}

// Every search against ECMA-262's matcher.

var reached: struct {
    patterns: usize = 0,
    matched: usize = 0,
    groups: usize = 0,
    inside: usize = 0,
    scans_storing: usize = 0,
    find_streaming: usize = 0,
    budget: usize = 0,
    /// How `find` was answered, and searches started past 0 against the PikeVM alone.
    lazy_dfa: usize = 0,
    fell_back: usize = 0,
    pikevm: usize = 0,
    columns: usize = 0,
    spans: usize = 0,
    /// How is-match was answered, and how the rows were built.
    scan_lazy_dfa: usize = 0,
    scan_fell_back: usize = 0,
    scan_nfa: usize = 0,
    rows_lazy_dfa: usize = 0,
    rows_fell_back: usize = 0,
} = .{};

fn anySearch(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    var text: std.ArrayList(u8) = .empty;
    // One case in four reads five stored rows before the rest: past the lazy DFA's columns.
    if (shakedown.gen.intRange(s, usize, 0, 3) == 0) try text.appendSlice(a, "(?=.?)(?!c)(?=.*)(?!cc)(?=[^c]*)");
    try grammar.writeLookaround(s, &text, a, 4);
    const ast = try a.create(Ast);
    ast.* = parse_mod.parse(a, text.items, .{ .syntax = ecma }) catch return;
    const hir = translate_mod.translate(a, ast, ecma, .{}, null) catch return;
    if (hir.lookarounds == 0) return;
    var d: Regex.Diagnostics = .{};
    var re = Regex.compile(case.gpa, text.items, .{ .syntax = ecma, .diagnostics = &d }) catch |err| switch (err) {
        error.TooLarge => return,
        else => return err,
    };
    // One case in two again on the smallest store a lazy DFA accepts, find's or is-match's, over a
    // longer haystack: it clears and gives up, and the searches that take over are checked too.
    const tight = shakedown.gen.boolean(s);
    if (tight) {
        const l = &re.look.?;
        const target = if (shakedown.gen.boolean(s)) &l.stream_combined else &l.match_dfa.?.combined;
        const forward = target == &l.stream_combined or l.match_scan == .forward;
        const store = lazy.smallest(&target.nfa, if (forward) .forward else .reverse, if (target == &l.stream_combined) .leftmost_first else if (forward) .all else .leftmost_first, target.info());
        if (store) |bytes| {
            re.deinit();
            re = Regex.compile(case.gpa, text.items, .{ .syntax = ecma, .limits = .{ .lazy_dfa = .fromRaw(bytes) } }) catch |err| switch (err) {
                error.TooLarge => return,
                else => return err,
            };
        }
    }
    if (re.look.?.bodies.len > 0) for (re.look.?.bodies) |b| if (b != null) {
        reached.inside += 1;
        break;
    };
    defer re.deinit();
    var c = try re.cache(case.gpa);
    defer c.deinit();
    var hay: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(s, usize, 0, if (tight) 40 else 8)) |_| try hay.append(a, "ab \n"[shakedown.gen.intRange(s, usize, 0, 3)]);
    const want = spec.exec(a, &hir, hay.items, 50_000) catch |err| switch (err) {
        error.Budget => {
            reached.budget += 1;
            return;
        },
        else => return err,
    };
    reached.patterns += 1;
    if (re.longestHaystack(.is_match) != null) reached.scans_storing += 1;
    if (hay.items.len > 1) {
        var alone = try Regex.compile(case.gpa, text.items, .{ .syntax = ecma, .limits = .{ .lazy_dfa = .fromRaw(0) } });
        defer alone.deinit();
        var ac = try alone.cache(case.gpa);
        defer ac.deinit();
        try spanAgrees(&re, &c, &alone, &ac, hay.items, shakedown.gen.intRange(s, usize, 1, hay.items.len));
    }
    // Find streams the main expression's lookbehinds beside the PikeVM.
    if (re.look.?.stream.stored < re.look.?.search.stored) reached.find_streaming += 1;
    errdefer std.debug.print("/{s}/ on {any}: ECMA-262 {any}\n", .{ text.items, hay.items, want });
    try expect.equal(want != null, try re.isMatch(&c, hay.items, .{}));
    switch (c.last) {
        .lookaround_scan_lazy_dfa => reached.scan_lazy_dfa += 1,
        .lookaround_scan_fell_back => reached.scan_fell_back += 1,
        .lookaround_scan => reached.scan_nfa += 1,
        else => unreachable,
    }
    reached.rows_lazy_dfa += c.rows_lazy_dfa;
    reached.rows_fell_back += c.rows_fell_back;
    const found = try re.captures(&c, hay.items, .{});
    try expect.equal(want != null, found != null);
    const w = want orelse return;
    const groups = found.?;
    reached.matched += 1;
    for (groups, w) |g, x| {
        try expect.equal(x == null, g == null);
        if (g) |got| {
            try expect.equal(x.?.start, got.start);
            try expect.equal(x.?.end, got.end);
        }
    }
    if (groups.len > 1) reached.groups += 1;
    const whole = groups[0];
    try expect.equal(whole, try re.find(&c, hay.items, .{}));
    switch (c.last) {
        .lookaround_lazy_dfa => reached.lazy_dfa += 1,
        .lookaround_lazy_dfa_fell_back => reached.fell_back += 1,
        .lookaround_pikevm => reached.pikevm += 1,
        .pikevm_columns => reached.columns += 1,
        else => unreachable,
    }
}

/// A search over a span that starts past 0, on the lazy DFA (its lanes run up to the start) and
/// on the PikeVM alone: the same match.
fn spanAgrees(re: *const Regex, c: *Regex.Cache, alone: *const Regex, ac: *Regex.Cache, haystack: []const u8, start: usize) !void {
    const options: Regex.SearchOptions = .{ .span = span(start, haystack.len) };
    try expect.equal(try alone.find(ac, haystack, options), try re.find(c, haystack, options));
    reached.spans += 1;
}

test "a span search past where a lookbehind's lane died reads the byte before its start" {
    // The hardened fuzz run's case (release run 44120371024), shrunk: `^`'s lane dies after
    // position 0, and the search from 1 took the dead state's context for the byte before it, so
    // `\b` at the end of "aa" saw no word before it.
    const shrunk = [_]struct { pattern: []const u8, haystack: []const u8, start: usize, end: usize, want: ?Regex.Span }{
        .{ .pattern = "(?<!^)\\b", .haystack = "aa", .start = 1, .end = 2, .want = span(2, 2) },
        .{ .pattern = "(?<!^)\\B", .haystack = "aa", .start = 1, .end = 1, .want = span(1, 1) },
        .{ .pattern = "(?<!^a)\\b", .haystack = "aab", .start = 2, .end = 3, .want = span(3, 3) },
    };
    for (shrunk) |case| {
        var re = try Regex.compile(gpa, case.pattern, .{ .syntax = ecma });
        defer re.deinit();
        var c = try re.cache(gpa);
        defer c.deinit();
        try expect.equal(case.want, try re.find(&c, case.haystack, .{ .span = span(case.start, case.end) }));
        try expect.equal(.lookaround_lazy_dfa, c.last);
    }
    // The class: lanes that die (bodies anchored at the start, nested or not) before every look
    // that reads the byte before, over every span, as the PikeVM alone finds.
    const patterns = [_][]const u8{
        "(?<!^)\\b",        "(?<!^)\\B",       "(?<!^a)\\b",      "(?<=^a)\\b",    "(?<!^)(?=\\b)",
        "(?<=(?<!^)a)\\b",  "(?<!^(?=a))\\B",  "(?<!^)(?:\\b|$)", "(?<!^)\\b\\w*", "(?<!^a)(?<!^)\\B",
        "(?<!^)\\b(?<!^a)", "(?<!(?<!^)a)\\B",
    };
    const haystacks = [_][]const u8{ "aa", "aa ", "a a", " a", "ab\n", "a", "\na" };
    var lazy_runs: usize = 0;
    for (patterns) |pattern| {
        var re = try Regex.compile(gpa, pattern, .{ .syntax = ecma });
        defer re.deinit();
        var c = try re.cache(gpa);
        defer c.deinit();
        var alone = try Regex.compile(gpa, pattern, .{ .syntax = ecma, .limits = .{ .lazy_dfa = .fromRaw(0) } });
        defer alone.deinit();
        var ac = try alone.cache(gpa);
        defer ac.deinit();
        for (haystacks) |haystack| for (1..haystack.len + 1) |start| for (start..haystack.len + 1) |end| {
            const options: Regex.SearchOptions = .{ .span = span(start, end) };
            errdefer std.debug.print("/{s}/ on {any} [{d}, {d})\n", .{ pattern, haystack, start, end });
            try expect.equal(try alone.find(&ac, haystack, options), try re.find(&c, haystack, options));
            if (c.last == .lookaround_lazy_dfa) lazy_runs += 1;
        };
    }
    try testing.expect(lazy_runs > 200);
}

test "fuzz: every search of a pattern with lookarounds is what ECMA-262's matcher finds, nested both ways" {
    reached = .{};
    try shakedown.check(gpa, {}, anySearch, .{ .cases = 4000, .seed = 0x10a4 });
    if (fuzzing) return;
    errdefer std.debug.print("{any}\n", .{reached});
    try testing.expect(reached.patterns > 1000 and reached.matched > 500 and reached.groups > 100 and reached.inside > 200 and reached.scans_storing > 100 and reached.find_streaming > 300);
    try testing.expect(reached.lazy_dfa > 500 and reached.spans > 1000 and reached.columns > 300 and reached.fell_back > 20);
    try testing.expect(reached.scan_lazy_dfa > 500 and reached.scan_fell_back > 5 and reached.rows_lazy_dfa > 500 and reached.rows_fell_back > 5);
}
