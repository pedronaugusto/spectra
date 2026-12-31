//! regex's own test suite (regex 1.13.1's testdata/*.toml, vendored in testdata/regex), read
//! through strand's TOML and run as regex runs it on its own engine: each test as is-match,
//! every match in turn, and every match's captures. A test of several patterns runs on a `Set`:
//! an overlapping search of the all kind as `matches` (which patterns match), a leftmost-first
//! one as `first` taken in turn. What spectra does not offer is passed over and counted by
//! reason: earliest searches, leftmost searches of the all kind, and a set of no patterns. A line
//! terminator other than `\n`, and an overlapping search of a single pattern, are passed over here
//! and run in tests of their own (line_terminator_test.zig, and `overlapping` at the end here).
//!
//! regex bounds a repetition only by the automaton's size, so the suite compiles with
//! `Limits.repetition` at its largest. Every test run must agree, on every engine path: each is
//! run with the lazy DFA and again without it (`Limits.lazy_dfa` of nothing), and which path
//! answered each search is counted.
const std = @import("std");
const strand = @import("strand");
const regex_suite = @import("regex_suite");
const nfa_dump = @import("testing/nfa_dump.zig");
const Reused = @import("testing/Reused.zig");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");
const Syntax = @import("Syntax.zig");
const testing = std.testing;
const expect = @import("shakedown").expect;
const Value = strand.toml.Value;

const Span = Regex.Span;

const Expected = struct {
    /// Each match's groups, the whole match first; a span-only file gives the whole match alone.
    matches: []const []const ?Span,
    groups_given: bool,
};

const Tally = struct {
    run: usize = 0,
    passed: usize = 0,
    failed: usize = 0,
    /// Tests of several patterns, run on a `Set`: as `matches`, and as `first` in turn.
    sets_matches: usize = 0,
    sets_first: usize = 0,
    /// Set searches on each path (`Set.Cache.Path`).
    set_path_pikevm: usize = 0,
    set_path_lazy_dfa: usize = 0,
    set_path_lazy_dfa_fell_back: usize = 0,
    skipped_sets: usize = 0,
    skipped_search_kind: usize = 0,
    skipped_match_kind: usize = 0,
    skipped_line_terminator: usize = 0,
    /// Every compiled pattern's automaton, written out (testing/nfa_dump.zig) and hashed in
    /// order with its pattern: the Rust dialect's automata, pinned, so a change made for another
    /// dialect that moves one byte of them shows.
    automata: u64 = 0,
    /// Patterns with no lazy DFA at the default `Limits.lazy_dfa`.
    no_lazy_dfa: usize = 0,
    /// Searches answered on each path (`Regex.Cache.Path`).
    path_pikevm: usize = 0,
    path_lazy_dfa: usize = 0,
    path_lazy_dfa_fell_back: usize = 0,
    path_reverse_anchored: usize = 0,
    path_literal: usize = 0,
    path_reverse_suffix: usize = 0,
    path_reverse_inner: usize = 0,
    path_whole: usize = 0,
    path_lookaround_pikevm: usize = 0,
    path_lookaround_scan: usize = 0,
    path_lookaround_lazy_dfa: usize = 0,
    path_lookaround_lazy_dfa_fell_back: usize = 0,
    path_pikevm_columns: usize = 0,
    path_lookaround_scan_lazy_dfa: usize = 0,
    path_lookaround_scan_fell_back: usize = 0,
    /// Searches where the lazy DFA's prefilter skipped ahead.
    prefiltered: usize = 0,
    /// Patterns with a lazy DFA but no reverse one.
    no_reverse_dfa: usize = 0,
    /// Matches found whose start each way found (`Regex.Cache.Start`).
    start_pikevm: usize = 0,
    start_reverse_dfa: usize = 0,
    start_reverse_dfa_fell_back: usize = 0,
    start_prefilter: usize = 0,
    /// Captures found, by the engine that wrote them (`Regex.Cache.Slots`).
    slots_pikevm: usize = 0,
    slots_backtrack: usize = 0,
    slots_backtrack_fell_back: usize = 0,
    slots_onepass: usize = 0,

    fn countStart(tally: *Tally, start: Regex.Cache.Start) void {
        switch (start) {
            .pikevm => tally.start_pikevm += 1,
            .reverse_dfa => tally.start_reverse_dfa += 1,
            .reverse_dfa_fell_back => tally.start_reverse_dfa_fell_back += 1,
            .prefilter => tally.start_prefilter += 1,
        }
    }

    fn countSet(tally: *Tally, path: Set.Cache.Path) void {
        switch (path) {
            .pikevm => tally.set_path_pikevm += 1,
            .lazy_dfa => tally.set_path_lazy_dfa += 1,
            .lazy_dfa_fell_back => tally.set_path_lazy_dfa_fell_back += 1,
        }
    }

    fn count(tally: *Tally, path: Regex.Cache.Path) void {
        switch (path) {
            .pikevm => tally.path_pikevm += 1,
            .lazy_dfa => tally.path_lazy_dfa += 1,
            .lazy_dfa_fell_back => tally.path_lazy_dfa_fell_back += 1,
            .reverse_anchored => tally.path_reverse_anchored += 1,
            .literal => tally.path_literal += 1,
            .reverse_suffix => tally.path_reverse_suffix += 1,
            .reverse_inner => tally.path_reverse_inner += 1,
            .whole => tally.path_whole += 1,
            .lookaround_pikevm => tally.path_lookaround_pikevm += 1,
            .lookaround_scan => tally.path_lookaround_scan += 1,
            .lookaround_lazy_dfa => tally.path_lookaround_lazy_dfa += 1,
            .lookaround_lazy_dfa_fell_back => tally.path_lookaround_lazy_dfa_fell_back += 1,
            .pikevm_columns => tally.path_pikevm_columns += 1,
            .lookaround_scan_lazy_dfa => tally.path_lookaround_scan_lazy_dfa += 1,
            .lookaround_scan_fell_back => tally.path_lookaround_scan_fell_back += 1,
        }
    }
};

/// The engines a run asks for: the default ones, or the PikeVM alone.
const Engines = enum { default, pikevm };

fn field(test_value: Value, key: []const u8) ?Value {
    return test_value.get(key);
}

fn flag(test_value: Value, key: []const u8, default: bool) bool {
    const v = field(test_value, key) orelse return default;
    return v.boolean;
}

fn text(test_value: Value, key: []const u8) ?[]const u8 {
    const v = field(test_value, key) orelse return null;
    return v.string;
}

fn int(v: Value) usize {
    return @intCast(v.integer);
}

fn spanOf(v: Value) ?Span {
    switch (v) {
        .array => |pair| {
            if (pair.len == 0) return null;
            return .{ .start = int(pair[0]), .end = int(pair[1]) };
        },
        .table => return .{ .start = int(v.get("start").?), .end = int(v.get("end").?) },
        else => unreachable,
    }
}

fn syntaxOf(t: Value) Syntax {
    return .{
        .unicode = flag(t, "unicode", true),
        .utf8 = flag(t, "utf8", true),
        .case_insensitive = flag(t, "case-insensitive", false),
    };
}

fn haystackOf(a: std.mem.Allocator, t: Value) ![]const u8 {
    const haystack = text(t, "haystack").?;
    return if (flag(t, "unescape", false)) try unescape(a, haystack) else haystack;
}

/// Where a test searches: its bounds, and whether it is anchored.
fn searchOf(t: Value) Regex.SearchOptions {
    return .{ .span = if (field(t, "bounds")) |b| spanOf(b) else null, .anchored = if (flag(t, "anchored", false)) .start else .no };
}

/// regex-test's unescaping of a haystack: `\xNN`, `\n`, `\r`, `\t`, `\0` and `\\`.
fn unescape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '\\' or i + 1 == s.len) {
            try out.append(a, s[i]);
            continue;
        }
        i += 1;
        switch (s[i]) {
            'x' => {
                try out.append(a, try std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16));
                i += 2;
            },
            'n' => try out.append(a, '\n'),
            'r' => try out.append(a, '\r'),
            't' => try out.append(a, '\t'),
            '0' => try out.append(a, 0),
            '\\' => try out.append(a, '\\'),
            else => try out.appendSlice(a, s[i - 1 .. i + 1]),
        }
    }
    return out.items;
}

fn expected(a: std.mem.Allocator, matches: []const Value) !Expected {
    var list: std.ArrayList([]const ?Span) = .empty;
    var groups_given = false;
    for (matches) |m| {
        // [s, e]; [[s, e], [], ...]; { id, span }; { id, spans }.
        const groups: []const Value, const one: bool = switch (m) {
            .array => |items| if (items.len > 0 and items[0] == .integer) .{ &.{m}, true } else .{ items, false },
            .table => if (m.get("spans")) |spans| .{ spans.array, false } else .{ &.{m.get("span").?}, true },
            else => unreachable,
        };
        if (!one) groups_given = true;
        const spans = try a.alloc(?Span, groups.len);
        for (groups, spans) |g, *s| s.* = spanOf(g);
        try list.append(a, spans);
    }
    return .{ .matches = list.items, .groups_given = groups_given };
}

fn runOne(compiled: *Reused, a: std.mem.Allocator, file: []const u8, t: Value, tally: *Tally) !void {
    const name = text(t, "name").?;
    const pattern: []const u8 = switch (field(t, "regex").?) {
        .string => |s| s,
        .array => |list| if (list.len == 1) list[0].string else return runSet(compiled, a, file, name, t, list, tally),
        else => unreachable,
    };
    if (text(t, "search-kind")) |kind| if (!std.mem.eql(u8, kind, "leftmost")) {
        tally.skipped_search_kind += 1;
        return;
    };
    if (text(t, "match-kind")) |kind| if (!std.mem.eql(u8, kind, "leftmost-first")) {
        tally.skipped_match_kind += 1;
        return;
    };
    if (text(t, "line-terminator")) |term| if (!std.mem.eql(u8, term, "\n")) {
        tally.skipped_line_terminator += 1;
        return;
    };
    tally.run += 1;
    for ([_]Engines{ .default, .pikevm }) |engines| {
        if (!try runWith(compiled, a, file, name, t, pattern, engines, tally)) return;
    }
    tally.passed += 1;
}

/// Runs a test on one engine path: whether it agreed, the failure counted where not. A pattern
/// the test expects refused is counted passed and not run again.
fn runWith(compiled: *Reused, a: std.mem.Allocator, file: []const u8, name: []const u8, t: Value, pattern: []const u8, engines: Engines, tally: *Tally) !bool {
    const haystack = try haystackOf(a, t);
    const syntax = syntaxOf(t);
    var d: Regex.Diagnostics = .{};
    var limits: @import("Limits.zig") = .{ .repetition = .literal(100_000) };
    if (engines == .pikevm) {
        limits.lazy_dfa = .fromRaw(0);
        limits.backtrack = .fromRaw(0);
        limits.onepass = .fromRaw(0);
    }
    // Each pattern in the pages the last one's left (`Reused`).
    const ra = compiled.next();
    var re = Regex.compile(ra, pattern, .{ .syntax = syntax, .limits = limits, .diagnostics = &d, .prefilter = engines != .pikevm }) catch |err| {
        if (flag(t, "compiles", true)) {
            std.debug.print("{s}/{s}: /{s}/ refused: {t} {t}\n", .{ file, name, pattern, err, d.reason });
            tally.failed += 1;
        } else tally.passed += 1;
        return false;
    };
    defer re.deinit();
    if (engines == .default) {
        tally.automata = std.hash.Wyhash.hash(tally.automata, pattern);
        tally.automata = std.hash.Wyhash.hash(tally.automata, try nfa_dump.dump(a, &re.nfa));
        if (!re.engines().lazy_dfa) tally.no_lazy_dfa += 1;
        if (re.engines().lazy_dfa and !re.engines().reverse_dfa) tally.no_reverse_dfa += 1;
    } else if (re.engines().lazy_dfa or re.engines().reverse_dfa or re.engines().backtrack or re.engines().onepass or re.engines().prefilter) {
        std.debug.print("{s}/{s}: /{s}/ has a lazy DFA in no store\n", .{ file, name, pattern });
        tally.failed += 1;
        return false;
    }
    if (!flag(t, "compiles", true)) {
        std.debug.print("{s}/{s}: /{s}/ compiled, regex refuses it\n", .{ file, name, pattern });
        tally.failed += 1;
        return false;
    }
    var cache = try re.cache(ra);
    defer cache.deinit();
    const want = try expected(a, field(t, "matches").?.array);
    const options = searchOf(t);
    const limit: usize = if (field(t, "match-limit")) |l| int(l) else std.math.maxInt(usize);

    // Is-match, over the whole haystack as regex asks it, when the test does not bound it.
    if (options.anchored == .no and (options.span == null or std.meta.eql(options.span.?, Span{ .start = 0, .end = haystack.len }))) {
        const got = (try re.isMatch(&cache, haystack, .{}));
        tally.count(cache.last);
        if (got != (want.matches.len > 0)) {
            std.debug.print("{s}/{s}: /{s}/ {t}: is-match {}\n", .{ file, name, pattern, engines, want.matches.len == 0 });
            tally.failed += 1;
            return false;
        }
    }
    // Every match, then every match's groups.
    var it = re.findAll(&cache, haystack, options);
    var k: usize = 0;
    while (k < limit) : (k += 1) {
        const found = (try it.next());
        tally.count(cache.last);
        if (cache.lazy) |l| if (l.candidates > 0) {
            tally.prefiltered += 1;
        };
        const m = found orelse break;
        tally.countStart(cache.last_start);
        if (k >= want.matches.len or !std.meta.eql(want.matches[k][0], @as(?Span, m))) {
            std.debug.print("{s}/{s}: /{s}/ {t}: find {d}: {any}, want {any}\n", .{ file, name, pattern, engines, k, m, if (k < want.matches.len) want.matches[k][0] else null });
            tally.failed += 1;
            return false;
        }
    }
    if (k != @min(limit, want.matches.len)) {
        std.debug.print("{s}/{s}: /{s}/ {t}: find: {d} matches, want {d}\n", .{ file, name, pattern, engines, k, want.matches.len });
        tally.failed += 1;
        return false;
    }
    var caps = re.findAll(&cache, haystack, options);
    k = 0;
    while (k < limit) : (k += 1) {
        const groups = try caps.nextCaptures() orelse break;
        tally.count(cache.last);
        switch (cache.last_slots) {
            .pikevm => tally.slots_pikevm += 1,
            .backtrack => tally.slots_backtrack += 1,
            .backtrack_fell_back => tally.slots_backtrack_fell_back += 1,
            .onepass => tally.slots_onepass += 1,
        }
        const w = want.matches[k];
        const compared = if (want.groups_given) groups else groups[0..1];
        if (w.len != compared.len or (!std.meta.eql(w, compared) and !spansEql(w, compared))) {
            std.debug.print("{s}/{s}: /{s}/ {t}: captures {d}: {any}, want {any}\n", .{ file, name, pattern, engines, k, compared, w });
            tally.failed += 1;
            return false;
        }
    }
    return true;
}

const SetKind = enum { matches, first };

/// A set test's match: `{ id, span }`, `{ id, spans }`, or a bare span of pattern 0.
fn idOf(m: Value) usize {
    return switch (m) {
        .table => if (m.get("id")) |id| int(id) else 0,
        else => 0,
    };
}

fn wholeOf(m: Value) ?Span {
    return switch (m) {
        .table => if (m.get("span")) |span| spanOf(span) else spanOf(m.get("spans").?.array[0]),
        .array => |items| if (items.len > 0 and items[0] == .integer) spanOf(m) else spanOf(items[0]),
        else => unreachable,
    };
}

fn runSet(compiled: *Reused, a: std.mem.Allocator, file: []const u8, name: []const u8, t: Value, list: []const Value, tally: *Tally) !void {
    const search = text(t, "search-kind") orelse "leftmost";
    const match = text(t, "match-kind") orelse "leftmost-first";
    const kind: SetKind = if (std.mem.eql(u8, search, "overlapping") and std.mem.eql(u8, match, "all"))
        .matches
    else if (std.mem.eql(u8, search, "leftmost") and std.mem.eql(u8, match, "leftmost-first"))
        .first
    else {
        tally.skipped_sets += 1;
        return;
    };
    if (list.len == 0 or (text(t, "line-terminator") != null and !std.mem.eql(u8, text(t, "line-terminator").?, "\n"))) {
        tally.skipped_sets += 1;
        return;
    }
    const patterns = try a.alloc([]const u8, list.len);
    for (list, patterns) |v, *p| p.* = v.string;
    tally.run += 1;
    for ([_]Engines{ .default, .pikevm }) |engines| {
        if (!try runSetWith(compiled, a, file, name, t, patterns, kind, engines, tally)) return;
    }
    switch (kind) {
        .matches => tally.sets_matches += 1,
        .first => tally.sets_first += 1,
    }
    tally.passed += 1;
}

fn runSetWith(compiled: *Reused, a: std.mem.Allocator, file: []const u8, name: []const u8, t: Value, patterns: []const []const u8, kind: SetKind, engines: Engines, tally: *Tally) !bool {
    const haystack = try haystackOf(a, t);
    const syntax = syntaxOf(t);
    var limits: @import("Limits.zig") = .{ .repetition = .literal(100_000) };
    if (engines == .pikevm) limits.lazy_dfa = .fromRaw(0);
    var d: Regex.Diagnostics = .{};
    // Each set in the pages the last one's left (`Reused`).
    const ra = compiled.next();
    var set = Set.compile(ra, patterns, .{ .syntax = syntax, .limits = limits, .diagnostics = &d }) catch |err| {
        if (flag(t, "compiles", true)) {
            std.debug.print("{s}/{s}: set refused: {t} {t} at {any}\n", .{ file, name, err, d.reason, d.pattern });
            tally.failed += 1;
        } else tally.passed += 1;
        return false;
    };
    defer set.deinit();
    if (engines == .pikevm and (set.engines().all or set.engines().leftmost)) {
        std.debug.print("{s}/{s}: a set has a lazy DFA in no store\n", .{ file, name });
        tally.failed += 1;
        return false;
    }
    var cache = try set.cache(ra);
    defer cache.deinit();
    const options = searchOf(t);
    const matches = field(t, "matches").?.array;
    switch (kind) {
        .matches => {
            var want = try std.bit_set.Dynamic.initEmpty(a, patterns.len);
            for (matches) |m| want.set(idOf(m));
            var got = try set.patterns(testing.allocator);
            defer got.deinit();
            _ = try set.matches(&cache, haystack, &got, options);
            tally.countSet(cache.last);
            if (!got.bits.eql(want)) {
                std.debug.print("{s}/{s}: {t}: matches {d} patterns, want {d}\n", .{ file, name, engines, got.count(), want.count() });
                tally.failed += 1;
                return false;
            }
        },
        .first => {
            const limit: usize = if (field(t, "match-limit")) |l| int(l) else std.math.maxInt(usize);
            var at: Span = options.span orelse .{ .start = 0, .end = haystack.len };
            var last_end: ?usize = null;
            var k: usize = 0;
            while (k < limit and at.start <= at.end) : (k += 1) {
                var found = try set.first(&cache, haystack, .{ .span = at, .anchored = options.anchored });
                tally.countSet(cache.last);
                if (found) |m| if (m.span.start == m.span.end and last_end == m.span.end) {
                    if (at.start >= at.end) break;
                    at.start += 1;
                    found = try set.first(&cache, haystack, .{ .span = at, .anchored = options.anchored });
                    tally.countSet(cache.last);
                };
                const m = found orelse break;
                const want_span = if (k < matches.len) wholeOf(matches[k]) else null;
                const want_id = if (k < matches.len) idOf(matches[k]) else 0;
                if (want_span == null or !std.meta.eql(want_span.?, m.span) or want_id != set.pattern(m).raw()) {
                    std.debug.print("{s}/{s}: {t}: first {d}: {any} of {d}, want {any} of {d}\n", .{ file, name, engines, k, m.span, set.pattern(m).raw(), want_span, want_id });
                    tally.failed += 1;
                    return false;
                }
                at.start = m.span.end;
                last_end = m.span.end;
            }
            if (k != @min(limit, matches.len)) {
                std.debug.print("{s}/{s}: {t}: first: {d} matches, want {d}\n", .{ file, name, engines, k, matches.len });
                tally.failed += 1;
                return false;
            }
        },
    }
    return true;
}

fn spansEql(a: []const ?Span, b: []const ?Span) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

test "regex's own test suite, through the Rust dialect" {
    var compiled: Reused = .init(testing.allocator);
    defer compiled.deinit();
    var tally: Tally = .{};
    for (regex_suite.files) |file| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const doc = try strand.toml.parseLeaky(Value, a, file.bytes, .{});
        const tests = (doc.get("test") orelse continue).array;
        for (tests) |t| try runOne(&compiled, a, file.name, t, &tally);
    }
    errdefer std.debug.print("{any}\n", .{tally});
    try expect.equal(@as(usize, 0), tally.failed);
    // Counted, so a test quietly passed over shows: every one run agrees.
    try expect.equal(Tally{
        .run = 1124,
        .passed = 1124,
        // Sets: overlapping of the all kind as `matches`, leftmost-first as `first` in turn, each
        // on the lazy DFAs and on the PikeVM alone. The five left: an overlapping leftmost-first
        // search and a leftmost search of the all kind, which a set does not offer, and three
        // sets of no patterns.
        .sets_matches = 34,
        .sets_first = 14,
        .set_path_pikevm = 96,
        .set_path_lazy_dfa = 96,
        .skipped_sets = 5,
        .skipped_search_kind = 50,
        .skipped_match_kind = 4,
        .skipped_line_terminator = 11,
        .automata = 3201477359050160620,
        // Each search on both paths: the PikeVM alone, and the lazy DFA, which quits on a byte
        // past 0x7f where a Unicode `\b` reads code points, the PikeVM answering those.
        .no_lazy_dfa = 0,
        .path_pikevm = 4531,
        .path_lazy_dfa = 4148,
        .path_lazy_dfa_fell_back = 145,
        // A pattern whose every match ends at the end is read back from there alone; a literal,
        // by the prefilter alone; elsewhere the prefilter skips ahead for the lazy DFA.
        .path_reverse_anchored = 85,
        .path_literal = 110,
        .path_reverse_suffix = 16,
        .path_reverse_inner = 27,
        .prefiltered = 112,
        // Each match's start: the reverse lazy DFA's where the lazy DFA found its end, else the
        // PikeVM's (the PikeVM's own run, and the searches the lazy DFA quit).
        .no_reverse_dfa = 0,
        .start_pikevm = 1567,
        .start_reverse_dfa = 1448,
        .start_reverse_dfa_fell_back = 0,
        .start_prefilter = 41,
        // Captures: the backtracker's on the default path, the PikeVM's on its own.
        .slots_pikevm = 1528,
        .slots_backtrack = 609,
        .slots_backtrack_fell_back = 0,
        .slots_onepass = 919,
    }, tally);
}

/// What the searches below answered, so a change that empties them shows.
const Agreed = struct { matched: usize = 0, unmatched: usize = 0 };

/// `isMatch` as `find` answers, over the haystack, `bounds`, and the haystack with a byte off
/// either end and its end alone, at each anchor. False where the pattern is refused.
fn agrees(compiled: *Reused, pattern: []const u8, syntax: Syntax, haystack: []const u8, bounds: ?Span, agreed: *Agreed) !bool {
    const ra = compiled.next();
    var re = Regex.compile(ra, pattern, .{ .syntax = syntax, .limits = .{ .repetition = .literal(100_000) } }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Invalid, error.Unsupported, error.TooLarge => return false,
    };
    defer re.deinit();
    var cache = try re.cache(ra);
    defer cache.deinit();
    const n = haystack.len;
    const spans = [_]?Span{ null, bounds, .{ .start = @min(1, n), .end = n }, .{ .start = 0, .end = n -| 1 }, .{ .start = n, .end = n } };
    const anchors = [_]Regex.SearchOptions{ .{}, .{ .anchored = .start }, .{ .anchored = .both } };
    for (spans) |span| for (anchors) |anchor| {
        var options = anchor;
        options.span = span;
        errdefer std.debug.print("/{s}/ on {any} {any}\n", .{ pattern, haystack, options });
        const matched = try re.isMatch(&cache, haystack, options);
        try expect.equal(try re.find(&cache, haystack, options) != null, matched);
        if (matched) agreed.matched += 1 else agreed.unmatched += 1;
    };
    return true;
}

test "a spanned isMatch agrees with find" {
    var compiled: Reused = .init(testing.allocator);
    defer compiled.deinit();
    var agreed: Agreed = .{};
    for (regex_suite.files) |file| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const doc = try strand.toml.parseLeaky(Value, a, file.bytes, .{});
        const tests = (doc.get("test") orelse continue).array;
        for (tests) |t| {
            const pattern: []const u8 = switch (field(t, "regex").?) {
                .string => |s| s,
                .array => |list| if (list.len == 1) list[0].string else continue,
                else => unreachable,
            };
            _ = try agrees(&compiled, pattern, syntaxOf(t), try haystackOf(a, t), searchOf(t).span, &agreed);
        }
    }
    errdefer std.debug.print("{any}\n", .{agreed});
    try testing.expect(agreed.matched > 1000 and agreed.unmatched > 1000);

    // Lookaround, which regex has none of: is-match of the whole haystack is a scan of its own,
    // which a span or an anchor must not take. The last pattern reads five stored rows.
    var looked: Agreed = .{};
    const patterns = [_][]const u8{ "a(?=b)", "(?<=a)b", "(?!^)b", "(?<!a)b|^c", "(?<=(?=a)a)b$", "a|a(?=b)b", "(?=a)(?=\\w)(?=[a-z])(?!b)(?!c)a" };
    const haystacks = [_][]const u8{ "", "ab", "abc", "bab", "cab", "aab", "xaxb" };
    for (patterns) |pattern| for (haystacks) |haystack| {
        try testing.expect(try agrees(&compiled, pattern, .{ .dialect = .ecmascript }, haystack, .{ .start = 0, .end = haystack.len / 2 }, &looked));
    };
    errdefer std.debug.print("{any}\n", .{looked});
    try testing.expect(looked.matched > 50 and looked.unmatched > 50);
}

/// A match of an overlapping search: its pattern, and where it is.
const Ending = struct {
    id: usize,
    span: Span,

    /// By where they end, then where they start, then their patterns: the order `overlapping` gives.
    fn before(_: void, a: Ending, b: Ending) bool {
        if (a.span.end != b.span.end) return a.span.end < b.span.end;
        if (a.span.start != b.span.start) return a.span.start < b.span.start;
        return a.id < b.id;
    }
};

/// What `overlapping` gives of the suite's `matches`, which lists each start of each end: for each
/// pattern and end, the match that starts first.
fn endings(a: std.mem.Allocator, matches: []const Value) ![]const Ending {
    var out: std.ArrayList(Ending) = .empty;
    for (matches) |m| {
        const got: Ending = .{ .id = idOf(m), .span = wholeOf(m).? };
        for (out.items) |*kept| {
            if (kept.id != got.id or kept.span.end != got.span.end) continue;
            kept.span.start = @min(kept.span.start, got.span.start);
            break;
        } else try out.append(a, got);
    }
    std.mem.sort(Ending, out.items, {}, Ending.before);
    return out.items;
}

test "regex's own earliest searches: each match in turn, by where it is first certain" {
    var ran: usize = 0;
    for (regex_suite.files) |file| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const doc = try strand.toml.parseLeaky(Value, a, file.bytes, .{});
        const tests = (doc.get("test") orelse continue).array;
        for (tests) |t| {
            if (!std.mem.eql(u8, text(t, "search-kind") orelse "", "earliest")) continue;
            errdefer std.debug.print("{s}/{s}\n", .{ file.name, text(t, "name").? });
            // A set has no such search.
            const pattern = switch (field(t, "regex").?) {
                .string => |s| s,
                else => continue,
            };
            ran += 1;
            const haystack = try haystackOf(a, t);
            var re = try Regex.compile(testing.allocator, pattern, .{ .syntax = syntaxOf(t) });
            defer re.deinit();
            var cache = try re.cache(testing.allocator);
            defer cache.deinit();
            var options = searchOf(t);
            var span = options.span orelse Span{ .start = 0, .end = haystack.len };
            for (field(t, "matches").?.array) |m| {
                const want = wholeOf(m).?;
                options.span = span;
                try expect.equal(@as(?usize, want.end), try re.earliestEnd(&cache, haystack, options));
                span.start = want.end;
            }
            options.span = span;
            try expect.equal(null, try re.earliestEnd(&cache, haystack, options));
        }
    }
    try expect.equal(9, ran);
}

test "regex's own overlapping searches: the longest match at each end, of a pattern and of a set" {
    var single: usize = 0;
    var several: usize = 0;
    for (regex_suite.files) |file| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const doc = try strand.toml.parseLeaky(Value, a, file.bytes, .{});
        const tests = (doc.get("test") orelse continue).array;
        for (tests) |t| {
            if (!std.mem.eql(u8, text(t, "search-kind") orelse "", "overlapping") or !std.mem.eql(u8, text(t, "match-kind") orelse "", "all")) continue;
            errdefer std.debug.print("{s}/{s}\n", .{ file.name, text(t, "name").? });
            const want = try endings(a, field(t, "matches").?.array);
            const haystack = try haystackOf(a, t);
            const patterns: []const []const u8 = switch (field(t, "regex").?) {
                .string => |s| try a.dupe([]const u8, &.{s}),
                .array => |list| patterns: {
                    const out = try a.alloc([]const u8, list.len);
                    for (list, out) |v, *p| p.* = v.string;
                    break :patterns out;
                },
                else => unreachable,
            };
            if (patterns.len == 0) continue;
            var set = try Set.compile(testing.allocator, patterns, .{ .syntax = syntaxOf(t) });
            defer set.deinit();
            var cache = try set.cache(testing.allocator);
            defer cache.deinit();
            var it = set.overlapping(&cache, haystack, searchOf(t));
            for (want) |w| {
                const m = (try it.next()).?;
                try expect.equal(w.span, m.span);
                try expect.equal(w.id, set.pattern(m).raw());
            }
            try expect.equal(null, try it.next());
            if (patterns.len > 1) {
                several += 1;
                continue;
            }
            single += 1;
            var re = try Regex.compile(testing.allocator, patterns[0], .{ .syntax = syntaxOf(t) });
            defer re.deinit();
            var one = try re.cache(testing.allocator);
            defer one.deinit();
            var alone = re.overlapping(&one, haystack, searchOf(t));
            for (want) |w| try expect.equal(@as(?Span, w.span), try alone.next());
            try expect.equal(null, try alone.next());
        }
    }
    try expect.equal(34, single);
    try expect.equal(34, several);
}
