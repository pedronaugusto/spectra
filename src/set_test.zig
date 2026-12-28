//! Sets: each pattern's own answer is its bit in `matches`, `first` is the leftmost-first match of
//! the patterns as one alternation, and a whole search counts only a match covering the span.
const std = @import("std");
const shakedown = @import("shakedown");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");
const Syntax = @import("Syntax.zig");
const pikevm = @import("pikevm.zig");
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

test "every match of a set in turn, each with its pattern and its groups" {
    const patterns = [_][]const u8{ "(?<key>\\w+)=(?<value>\\d+)?", "#(.*)", "\\w+" };
    var set = try Set.compile(gpa, &patterns, .{ .groups = true });
    defer set.deinit();
    var cache = try set.cache(gpa);
    defer cache.deinit();
    const haystack = "a=1 bc d= #e=2";
    const Want = struct { index: u32, span: Set.Span, groups: []const ?Set.Span };
    // "e=2" is inside the comment's match, and "a" is the first pattern's by its place in the set.
    const want = [_]Want{
        .{ .index = 0, .span = .{ .start = 0, .end = 3 }, .groups = &.{ .{ .start = 0, .end = 3 }, .{ .start = 0, .end = 1 }, .{ .start = 2, .end = 3 } } },
        .{ .index = 2, .span = .{ .start = 4, .end = 6 }, .groups = &.{.{ .start = 4, .end = 6 }} },
        .{ .index = 0, .span = .{ .start = 7, .end = 9 }, .groups = &.{ .{ .start = 7, .end = 9 }, .{ .start = 7, .end = 8 }, null } },
        .{ .index = 1, .span = .{ .start = 10, .end = 14 }, .groups = &.{ .{ .start = 10, .end = 14 }, .{ .start = 11, .end = 14 } } },
    };
    var it = set.findAll(&cache, haystack, .{});
    for (want) |w| {
        const m = (try it.next()).?;
        try expect.equal(w.index, set.pattern(m).raw());
        try expect.equal(w.span, m.span);
        // Asked inside the loop: no search, so the iteration goes on.
        try expect.equalSlices(?Set.Span, w.groups, set.groups(&cache, haystack, m));
        try expect.equal(w.groups.len, set.captureCount(set.pattern(m)));
    }
    try expect.equal(null, try it.next());

    const pair: Set.Pattern = @fromBackingInt(0);
    try expect.equal(2, set.captureIndex(pair, "value").?);
    try expect.equal(null, set.captureIndex(@fromBackingInt(1), "value"));
    try testing.expectEqualStrings("key", set.captureName(pair, 1).?);
    try expect.equal(null, set.captureName(pair, 0));
    try expect.equal(null, set.captureName(pair, 9));
}

test "a set's matches in turn keep the rules of their dialect, and of their anchors" {
    // An empty match right after a match: passed over in Rust, taken in ECMAScript.
    const patterns = [_][]const u8{ "ab", "x*" };
    for ([_]Syntax{ .{}, .{ .dialect = .ecmascript } }) |syntax| {
        var set = try Set.compile(gpa, &patterns, .{ .syntax = syntax });
        defer set.deinit();
        var cache = try set.cache(gpa);
        defer cache.deinit();
        var it = set.findAll(&cache, "abx", .{});
        try expect.equal(Set.Span{ .start = 0, .end = 2 }, (try it.next()).?.span);
        try expect.equal(Set.Span{ .start = 2, .end = 3 }, (try it.next()).?.span);
        const last = try it.next();
        if (syntax.dialect == .rust) try expect.equal(null, last) else try expect.equal(Set.Span{ .start = 3, .end = 3 }, last.?.span);
        try expect.equal(null, try it.next());
        // Covering the span there is one at most.
        var whole = set.findAll(&cache, "abx", .{ .span = .{ .start = 0, .end = 2 }, .anchored = .both });
        try expect.equal(0, set.pattern((try whole.next()).?).raw());
        try expect.equal(null, try whole.next());
        // Each starts where the one before ended.
        var next = set.findAll(&cache, "ababcab", .{ .anchored = .start });
        try expect.equal(Set.Span{ .start = 0, .end = 2 }, (try next.next()).?.span);
        try expect.equal(Set.Span{ .start = 2, .end = 4 }, (try next.next()).?.span);
    }
}

test "every match of a set is linear work where each search stops near its match" {
    const patterns = [_][]const u8{ "(\\w+)=(\\w+);", "(a*)*b", "#(\\d+)" };
    var set = try Set.compile(gpa, &patterns, .{ .groups = true, .limits = .{ .lazy_dfa = .fromRaw(0) } });
    defer set.deinit();
    var cache = try set.cache(gpa);
    defer cache.deinit();
    const text = shakedown.corpus.repeat("key=value;#123 aaab ", 512);
    var work: [2]u64 = undefined;
    for (&work, [_]usize{ 128, 512 }) |*sum, times| {
        const haystack = text[0 .. times * (text.len / 512)];
        sum.* = 0;
        var found: usize = 0;
        var it = set.findAll(&cache, haystack, .{});
        while (try it.next()) |m| : (found += 1) {
            sum.* += cache.pike.visited;
            _ = set.groups(&cache, haystack, m);
            // The groups cost the pattern's own automaton over the match.
            const threads = pikevm.sizes(&set.captors[set.pattern(m).raw()]).threads;
            try testing.expect(cache.captor.?.visited <= 2 * threads * (m.span.len() + 1));
            sum.* += cache.captor.?.visited;
        }
        try expect.equal(3 * times, found);
    }
    // Four times the haystack is four times the work, give or take the last search.
    try testing.expect(work[1] <= 4 * work[0] + 2 * pikevm.sizes(&set.nfa).threads * text.len / 512);
}

test "a set with groups gives back what it holds wherever memory runs out" {
    try testing.checkAllAllocationFailures(gpa, compileAndSearch, .{});
}

fn compileAndSearch(a: std.mem.Allocator) !void {
    var set = try Set.compile(a, &.{ "(a)(b)?", "c(d)" }, .{ .groups = true });
    defer set.deinit();
    var cache = try set.cache(a);
    defer cache.deinit();
    const m = (try set.first(&cache, "xcd", .{})).?;
    try expect.equal(Set.Span{ .start = 2, .end = 3 }, set.groups(&cache, "xcd", m)[1].?);
}

test "the patterns kept for their groups are charged to Limits.nfa together" {
    // Each group is two states the set's own automaton goes without.
    const patterns: [8][]const u8 = @splat(shakedown.corpus.repeat("(a)", 100));
    var low: usize = 0;
    var high: usize = 10 << 20;
    // The least limit the set without groups compiles at.
    while (low + 1 < high) {
        const middle = low + (high - low) / 2;
        if (Set.compile(gpa, &patterns, .{ .limits = .{ .nfa = .fromRaw(middle) } })) |held| {
            var set = held;
            set.deinit();
            high = middle;
        } else |err| {
            try expect.equal(error.TooLarge, err);
            low = middle;
        }
    }
    // One of them fits there with its groups, and the eight do not.
    var one = try Set.compile(gpa, patterns[0..1], .{ .groups = true, .limits = .{ .nfa = .fromRaw(high) } });
    one.deinit();
    var d: Regex.Diagnostics = .{};
    try expect.failure(error.TooLarge, Set.compile(gpa, &patterns, .{ .groups = true, .limits = .{ .nfa = .fromRaw(high) }, .diagnostics = &d }));
    try expect.equal(.nfa_too_large, d.reason);
    try expect.equal(null, d.pattern);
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
    const patterns = [_][]const u8{ "a+", "(b)|(c)" };
    for ([_]bool{ false, true }) |groups| {
        var set = try Set.compile(gpa, &patterns, .{ .groups = groups });
        defer set.deinit();
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        var cache = try set.cache(counting.allocator());
        defer cache.deinit();
        var fits = try Set.compile(gpa, &patterns, .{ .groups = groups, .limits = .{ .cache = .fromRaw(counting.allocated_bytes) } });
        fits.deinit();
        try expect.failure(error.TooLarge, Set.compile(gpa, &patterns, .{ .groups = groups, .limits = .{ .cache = .fromRaw(counting.allocated_bytes - 1) } }));
    }
}

// Random sets against each pattern alone and against their alternation.

var reached: struct {
    sets: usize = 0,
    matched: usize = 0,
    firsts: usize = 0,
    wholes: usize = 0,
    ecma: usize = 0,
    /// Matches in turn held to the alternation's, and those of a pattern with groups.
    listed: usize = 0,
    grouped: usize = 0,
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

/// Every match in turn, with its pattern and groups, is the alternation's: pattern `i` is its group
/// `top[i]`, and the pattern's groups those after it.
fn everyMatch(ra: std.mem.Allocator, texts: []const []const u8, syntax: Syntax, re: *const Regex, top: []const u32, haystack: []const u8) !void {
    var set = Set.compile(ra, texts, .{ .syntax = syntax, .groups = true }) catch |err| switch (err) {
        error.TooLarge => return,
        else => return err,
    };
    defer set.deinit();
    var cache = try set.cache(ra);
    defer cache.deinit();
    var rc = try re.cache(ra);
    defer rc.deinit();
    var want = re.findAll(&rc, haystack, .{});
    var it = set.findAll(&cache, haystack, .{});
    while (try want.nextCaptures()) |groups| {
        const m = (try it.next()).?;
        try expect.equal(groups[0].?, m.span);
        const index = set.pattern(m).raw();
        const own = set.groups(&cache, haystack, m);
        try expect.equal(groups[top[index]], own[0]);
        try expect.equalSlices(?Set.Span, groups[top[index] + 1 ..][0 .. own.len - 1], own[1..]);
        reached.listed += 1;
        if (own.len > 1) reached.grouped += 1;
    }
    try expect.equal(null, try it.next());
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
    try everyMatch(ra, texts, syntax, &re, top, haystack);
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
    try testing.expect(reached.listed > 1000 and reached.grouped > 200);
    try testing.expect(reached.lazy_dfa > 5000 and reached.fell_back > 50 and reached.pikevm > 5000);
}
