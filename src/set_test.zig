//! Sets: each pattern's own answer is its bit in `matches`, `first` is the leftmost-first match of
//! the patterns as one alternation, and a whole search counts only a match covering the span.
const std = @import("std");
const shakedown = @import("shakedown");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");
const Syntax = @import("Syntax.zig");
const grammar = @import("testing/grammar.zig");
const Reused = @import("testing/Reused.zig");
const testing = std.testing;
const expect = @import("shakedown").expect;
const fuzzing = @import("builtin").fuzz;
const gpa = testing.allocator;

test "a set says which patterns match, whether any does, and the leftmost-first match with its pattern" {
    const patterns = [_][]const u8{ "a+", "b", "(?i)C", "z" };
    var set = try Set.compile(gpa, &patterns, .{});
    defer set.deinit();
    try expect.equal(4, set.len());
    var cache = try set.cache(gpa);
    defer cache.deinit();
    var out = try set.patterns(gpa);
    defer out.deinit();

    try testing.expect(try set.matches(&cache, "xbaac", &out, .{}));
    try expect.equal(3, out.count());
    try testing.expect(out.contains(@fromBackingInt(0)) and out.contains(@fromBackingInt(1)) and out.contains(@fromBackingInt(2)));
    try testing.expect(!out.contains(@fromBackingInt(3)));
    try expect.equal(0, out.first().?.raw());
    try expect.equal(2, out.last().?.raw());
    var it = out.iterator();
    var seen: usize = 0;
    while (it.next()) |p| : (seen += 1) try testing.expect(p.raw() < 3);
    try expect.equal(3, seen);

    try testing.expect(try set.isMatch(&cache, "xbaac", .{}));
    try testing.expect(!try set.isMatch(&cache, "xyw", .{}));
    try testing.expect(!try set.matches(&cache, "xyw", &out, .{}));
    try expect.equal(0, out.count());

    // Leftmost first: "b" at 1 comes before "a+" at 2, whatever their order in the set.
    const m = (try set.first(&cache, "xbaac", .{})).?;
    try expect.equal(Set.Span{ .start = 1, .end = 2 }, m.span);
    try expect.equal(1, set.pattern(m).raw());
    // At one start, the earlier pattern is preferred, as in an alternation.
    const both = [_][]const u8{ "ab", "a" };
    var pair = try Set.compile(gpa, &both, .{});
    defer pair.deinit();
    var pair_cache = try pair.cache(gpa);
    defer pair_cache.deinit();
    const ab = (try pair.first(&pair_cache, "ab", .{})).?;
    try expect.equal(0, pair.pattern(ab).raw());
    try expect.equal(Set.Span{ .start = 0, .end = 2 }, ab.span);
}

test "thousands of patterns that match at one place are each reported, on every path" {
    // By turns: one whose match leaves nothing to read, one that reads on, and one that is no match.
    var patterns: [3000][]const u8 = undefined;
    for (&patterns, 0..) |*p, i| p.* = ([_][]const u8{ "a", "ab*", "b?c" })[i % 3];
    for ([_]Set.Cache.Path{ .lazy_dfa, .pikevm }) |path| {
        var set = try Set.compile(gpa, &patterns, .{ .limits = if (path == .pikevm) .{ .lazy_dfa = .fromRaw(0) } else .{} });
        defer set.deinit();
        var cache = try set.cache(gpa);
        defer cache.deinit();
        var out = try set.patterns(gpa);
        defer out.deinit();
        try testing.expect(try set.matches(&cache, "xabb", &out, .{}));
        try expect.equal(path, cache.last);
        try expect.equal(2000, out.count());
        for (0..patterns.len) |i| try expect.equal(i % 3 != 2, out.contains(@fromBackingInt(@as(u32, @intCast(i)))));
        // Anchored at both ends, only those that read on cover "abb".
        try testing.expect(try set.matches(&cache, "abb", &out, .{ .anchored = .both }));
        try expect.equal(1000, out.count());
        try expect.equal(1, out.first().?.raw());
    }
}

test "a whole search counts only a match that covers the span" {
    const patterns = [_][]const u8{ "a", "ab", "a|ab", "b*" };
    var set = try Set.compile(gpa, &patterns, .{});
    defer set.deinit();
    var cache = try set.cache(gpa);
    defer cache.deinit();
    var out = try set.patterns(gpa);
    defer out.deinit();
    const whole: Set.SearchOptions = .{ .anchored = .both };
    try testing.expect(try set.matches(&cache, "ab", &out, whole));
    // "a|ab" covers "ab" by its second branch, though leftmost-first prefers the first.
    try testing.expect(!out.contains(@fromBackingInt(0)) and out.contains(@fromBackingInt(1)) and out.contains(@fromBackingInt(2)) and !out.contains(@fromBackingInt(3)));
    try expect.equal(Set.Cache.Path.lazy_dfa, cache.last);
    const m = (try set.first(&cache, "ab", whole)).?;
    try expect.equal(1, set.pattern(m).raw());
    try expect.equal(Set.Span{ .start = 0, .end = 2 }, m.span);
    // Regex's whole search agrees.
    var re = try Regex.compile(gpa, "a|ab", .{});
    defer re.deinit();
    var rc = try re.cache(gpa);
    defer rc.deinit();
    try expect.equal(Regex.Span{ .start = 0, .end = 2 }, (try re.find(&rc, "ab", whole)).?);
    try expect.equal(Regex.Cache.Path.whole, rc.last);
    try expect.equal(null, try re.find(&rc, "abc", whole));
}

test "a refused pattern is named by its index, and a set too large names none" {
    var diagnostics: Regex.Diagnostics = .{};
    const patterns = [_][]const u8{ "a", "(b", "c" };
    try expect.failure(error.Invalid, Set.compile(gpa, &patterns, .{ .diagnostics = &diagnostics }));
    try expect.equal(1, diagnostics.pattern.?);
    try expect.equal(.unclosed_group, diagnostics.reason);

    var big: Regex.Diagnostics = .{};
    const many = [_][]const u8{ "\\pL{100}", "\\pL{100}" };
    try expect.failure(error.TooLarge, Set.compile(gpa, &many, .{ .diagnostics = &big, .limits = .{ .nfa = .literal("64KiB") } }));
    try expect.equal(null, big.pattern);
}

test "what a set's cache allocates is what Limits.cache bounds, to the byte" {
    const patterns = [_][]const u8{ "a+", "b|c" };
    var set = try Set.compile(gpa, &patterns, .{});
    defer set.deinit();
    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    var cache = try set.cache(counting.allocator());
    defer cache.deinit();
    var fits = try Set.compile(gpa, &patterns, .{ .limits = .{ .cache = .fromRaw(counting.allocated_bytes) } });
    fits.deinit();
    try expect.failure(error.TooLarge, Set.compile(gpa, &patterns, .{ .limits = .{ .cache = .fromRaw(counting.allocated_bytes - 1) } }));
}

// Random sets against each pattern alone and against their alternation.

var reached: struct {
    sets: usize = 0,
    matched: usize = 0,
    firsts: usize = 0,
    wholes: usize = 0,
    ecma: usize = 0,
    /// Searches each path answered, over the three ways each set is compiled.
    lazy_dfa: usize = 0,
    fell_back: usize = 0,
    pikevm: usize = 0,
} = .{};

fn countPath(path: Set.Cache.Path) void {
    switch (path) {
        .lazy_dfa => reached.lazy_dfa += 1,
        .lazy_dfa_fell_back => reached.fell_back += 1,
        .pikevm => reached.pikevm += 1,
    }
}

/// The same set with the lazy DFAs in a store of the fewest states, which clears and gives up,
/// and with none, the PikeVM alone: every answer the same.
fn sameOnEveryPath(a: std.mem.Allocator, ra: std.mem.Allocator, patterns: []const []const u8, syntax: Syntax, haystack: []const u8, want: *const Set.Patterns, want_whole: *const Set.Patterns, want_first: ?Set.Match, first_index: ?u32) !void {
    // A longer haystack, the case's repeated, so the small store clears and gives up: its answers
    // are the PikeVM's alone (`store` 0, run first).
    var long: std.ArrayList(u8) = .empty;
    for (0..40) |_| try long.appendSlice(a, haystack);
    var long_want: ?std.bit_set.Dynamic = null;
    defer if (long_want) |*w| w.deinit(gpa);
    for ([_]usize{ 0, 1200 }) |store| {
        var set = Set.compile(ra, patterns, .{ .syntax = syntax, .limits = .{ .lazy_dfa = .fromRaw(store) } }) catch |err| switch (err) {
            error.TooLarge => continue,
            else => return err,
        };
        defer set.deinit();
        var cache = try set.cache(ra);
        defer cache.deinit();
        var out = try set.patterns(ra);
        defer out.deinit();
        _ = try set.matches(&cache, haystack, &out, .{});
        countPath(cache.last);
        try testing.expect(out.bits.eql(want.bits));
        _ = try set.matches(&cache, haystack, &out, .{ .anchored = .both });
        countPath(cache.last);
        try testing.expect(out.bits.eql(want_whole.bits));
        const m = try set.first(&cache, haystack, .{});
        countPath(cache.last);
        try expect.equal(want_first == null, m == null);
        if (m) |got| {
            try expect.equal(want_first.?.span, got.span);
            try expect.equal(first_index.?, set.pattern(got).raw());
        }
        try expect.equal(want.count() > 0, try set.isMatch(&cache, haystack, .{}));
        countPath(cache.last);
        _ = try set.matches(&cache, long.items, &out, .{});
        countPath(cache.last);
        if (long_want) |w| try testing.expect(out.bits.eql(w)) else long_want = try out.bits.clone(gpa);
    }
}

fn anySet(compiled: *Reused, case: *shakedown.Case) !void {
    const s = case.source;
    // Each case's sets and regexes in the pages the last case's left (`Reused`).
    const ra = compiled.next();
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    const syntax: Syntax = if (shakedown.gen.boolean(s)) .{} else .{ .dialect = .ecmascript };
    const n = shakedown.gen.intRange(s, usize, 1, 4);
    const texts = try a.alloc([]const u8, n);
    for (texts) |*t| {
        var out: std.ArrayList(u8) = .empty;
        try grammar.write(s, &out, a, 3);
        t.* = out.items;
    }
    var hay: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(s, usize, 0, 8)) |_| try hay.append(a, "ab "[shakedown.gen.intRange(s, usize, 0, 2)]);
    const haystack = hay.items;

    var set = Set.compile(ra, texts, .{ .syntax = syntax }) catch |err| switch (err) {
        error.TooLarge => return,
        else => return err,
    };
    defer set.deinit();
    var cache = try set.cache(ra);
    defer cache.deinit();
    var out = try set.patterns(ra);
    defer out.deinit();
    var whole_out = try set.patterns(ra);
    defer whole_out.deinit();
    const any = try set.matches(&cache, haystack, &out, .{});
    countPath(cache.last);
    _ = try set.matches(&cache, haystack, &whole_out, .{ .anchored = .both });
    countPath(cache.last);
    try expect.equal(any, try set.isMatch(&cache, haystack, .{}));
    const set_first = try set.first(&cache, haystack, .{});
    countPath(cache.last);
    try sameOnEveryPath(a, ra, texts, syntax, haystack, &out, &whole_out, set_first, if (set_first) |m| set.pattern(m).raw() else null);
    reached.sets += 1;
    if (syntax.dialect == .ecmascript) reached.ecma += 1;
    if (any) reached.matched += 1;

    // Each pattern alone: its bit, and its whole bit.
    var top = try a.alloc(u32, n);
    var group: u32 = 1;
    for (texts, 0..) |text, i| {
        var re = try Regex.compile(ra, text, .{ .syntax = syntax });
        defer re.deinit();
        var rc = try re.cache(ra);
        defer rc.deinit();
        const pattern: Set.Pattern = @fromBackingInt(@as(u32, @intCast(i)));
        try expect.equal(try re.isMatch(&rc, haystack, .{}), out.contains(pattern));
        const covers = (try re.find(&rc, haystack, .{ .anchored = .both })) != null;
        try expect.equal(covers, whole_out.contains(pattern));
        if (covers) reached.wholes += 1;
        top[i] = group;
        group += re.captureCount();
    }

    // The alternation, each pattern in a group of its own: the group that took part is the
    // pattern `first` names, and the match is the same.
    var alt: std.ArrayList(u8) = .empty;
    for (texts, 0..) |text, i| {
        if (i > 0) try alt.append(a, '|');
        try alt.append(a, '(');
        try alt.appendSlice(a, text);
        try alt.append(a, ')');
    }
    var re = try Regex.compile(ra, alt.items, .{ .syntax = syntax });
    defer re.deinit();
    var rc = try re.cache(ra);
    defer rc.deinit();
    const found = try set.first(&cache, haystack, .{});
    const groups = try re.captures(&rc, haystack, .{}) orelse {
        try expect.equal(null, found);
        return;
    };
    const m = found.?;
    try expect.equal(groups[0].?, m.span);
    const index = set.pattern(m).raw();
    try testing.expect(groups[top[index]] != null);
    for (top[0..index]) |g| try expect.equal(null, groups[g]);
    reached.firsts += 1;
}

test "fuzz: a set's matches are each pattern's own, and its first is the alternation's leftmost-first match" {
    reached = .{};
    // On the page allocator: what a case leaves for the next outlives each input the fuzzer
    // checks alone.
    var compiled: Reused = .init(std.heap.page_allocator);
    defer compiled.deinit();
    try shakedown.check(gpa, &compiled, anySet, .{ .cases = 3000, .seed = 0x5e7 });
    if (fuzzing) return;
    errdefer std.debug.print("{any}\n", .{reached});
    try testing.expect(reached.sets > 2500 and reached.matched > 1000 and reached.firsts > 1000 and reached.wholes > 300 and reached.ecma > 1000);
    try testing.expect(reached.lazy_dfa > 5000 and reached.fell_back > 50 and reached.pikevm > 5000);
}
