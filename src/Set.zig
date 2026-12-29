//! Many patterns compiled together and searched in one pass: which of them match, whether any
//! does, and the leftmost-first match over them all with the pattern it belongs to. Immutable
//! once compiled, searched by any number of threads, each with a `Cache` of its own.
//!
//! Each pattern is parsed and translated alone, so a refusal names the pattern (its index in
//! `Diagnostics.pattern`) and its span, and the patterns are compiled into one automaton with a
//! match state each (nfa/compile.zig `compileSet`). That automaton has no groups but the whole
//! match; `Options.groups` keeps each pattern's own beside it, which `groups` runs over a match
//! alone. `Limits` bound the set as a whole: `nfa` the patterns' classes together, the automaton,
//! and the patterns' own automata together; `cache` what a `Cache` holds; `pattern` each pattern.
//!
//! `matches` takes each pattern's matches on their own (the all kind: no thread is dropped at a
//! match, regex's `RegexSet::matches`); `isMatch`, `first` and `findAll` take the patterns as one
//! alternation in index order, leftmost-first. Two lazy DFAs answer them: one of the all kind,
//! for `matches` and every search anchored at both ends, and one leftmost-first, for where
//! `first`'s match ends, the PikeVM then searching the span cut there for its start and pattern.
//! Where a lazy DFA quits or gives up, or the set has none (`Limits.lazy_dfa` too small for its
//! fewest states), the PikeVM answers the whole span. Every path is linear in the haystack and
//! the set's automaton, and `Cache.last` says which answered.
const Set = @This();
const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const identity = @import("identity.zig");
const Regex = @import("Regex.zig");
const Ast = @import("syntax/Ast.zig");
const parse_mod = @import("syntax/parse.zig");
const translate_mod = @import("hir/translate.zig");
const Hir = @import("Hir.zig");
const Charged = @import("Charged.zig");
const Nfa = @import("Nfa.zig");
const compile_mod = @import("nfa/compile.zig");
const pikevm = @import("pikevm.zig");
const lazy = @import("lazy.zig");
const Automaton = @import("Automaton.zig");
const Iteration = @import("Iteration.zig");
const Stream_mod = @import("Stream.zig");
const Syntax = @import("Syntax.zig");
const Limits = @import("Limits.zig");

pub const Span = Regex.Span;
pub const SearchOptions = Regex.SearchOptions;
const Input = pikevm.Input;
pub const Groups = Regex.Groups;

pub const Options = struct {
    /// How every pattern of the set is read.
    syntax: Syntax = .{},
    limits: Limits = .{},
    /// Where a refused set was refused, and why.
    diagnostics: ?*Regex.Diagnostics = null,
    /// Which of the matches that start leftmost `first` and `findAll` give. The longest one's pattern is
    /// the lowest of those that match all of it.
    matching: Regex.Matching = .leftmost_first,
    /// Whether a match's groups can be asked for (`groups`): each pattern is then kept as an
    /// automaton of its own besides the set's, and a `Cache` holds what running the largest needs.
    /// No search is slower for it.
    groups: bool = false,
};
pub const CompileError = Regex.CompileError;
pub const SearchError = Regex.SearchError;

/// A pattern of the set, by its index in the slice `compile` was given.
pub const Pattern = aegis.handle.Index(Set, u32);

/// A match, the pattern it belongs to, and which set found it.
pub const Match = struct {
    span: Span,
    /// Read through `Set.pattern`, which checks the match is this set's.
    index: Pattern,
    set: u64,
};

gpa: Allocator,
nfa: Nfa,
/// The lazy DFA of the all kind; null where `Limits.lazy_dfa` holds too few states.
all: ?lazy.Dfa,
/// The leftmost-first lazy DFA; null alike.
leftmost: ?lazy.Dfa,
/// Each pattern's own automaton with its groups, by its index; none without `Options.groups`.
captors: []Nfa,
/// How every match in turn is come by, and a pattern's repetitions read.
dialect: Syntax.Dialect,
/// Which of the leftmost matches `first` gives.
matching: Regex.Matching,
/// This set's identity (identity.zig): nothing else compiled in the process shares it.
id: u64,

/// The set of the patterns in `sources`, in their order, read during the call and not kept. A
/// pattern refused stops the compile, with `options.diagnostics` naming it (`pattern`), where in
/// it, and why; a set too large as a whole names no pattern.
pub fn compile(gpa: Allocator, sources: []const []const u8, options: Options) CompileError!Set {
    aegis.assert.invariant(sources.len > 0, "a set holds a pattern");
    aegis.assert.invariant(sources.len <= std.math.maxInt(u32), "a set's patterns are counted in 32 bits");
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const hirs = try a.alloc(Hir, sources.len);
    // What translating one pattern needs and its `Hir` does not, gone before the next one's.
    var sets: std.heap.ArenaAllocator = .init(gpa);
    defer sets.deinit();
    // The patterns' classes, held together until the automaton is built: charged together, since a
    // set of many patterns each within the limit is not within it.
    var kept: Charged = .{ .child = a, .left = options.limits.nfa.raw() };
    for (sources, hirs, 0..) |source, *hir, i| {
        errdefer if (options.diagnostics) |d| {
            if (!kept.over) d.pattern = @intCast(i);
        };
        _ = sets.reset(.retain_capacity);
        const ast = try a.create(Ast);
        ast.* = try parse_mod.parse(a, source, .{ .syntax = options.syntax, .limits = options.limits, .diagnostics = options.diagnostics });
        hir.* = try translate_mod.translateShared(a, sets.allocator(), &kept, ast, options.syntax, options.limits, options.diagnostics);
        // A set searches without lookaround's rows: refused by name.
        if (hir.lookarounds > 0) {
            if (options.diagnostics) |d| d.* = .{ .span = ast.node(ast.root).span, .reason = .unsupported_lookaround_in_set };
            return error.Unsupported;
        }
    }
    var nfa = try compile_mod.compileSet(gpa, hirs, .{
        .limits = options.limits,
        .utf8 = options.syntax.utf8,
        .ecma = options.syntax.dialect == .ecmascript,
    }, options.diagnostics);
    errdefer nfa.deinit(gpa);
    const all = lazy.build(&nfa, options.limits.lazy_dfa.raw(), .forward, .all);
    const leftmost = lazy.build(&nfa, options.limits.lazy_dfa.raw(), .forward, .leftmost_first);
    const captors: []Nfa = if (options.groups) try captorsOf(gpa, hirs, options) else &.{};
    errdefer freeCaptors(gpa, captors);
    if (aegis.units.Bytes(usize).fromRaw(cacheBytesOf(&nfa, all, leftmost, captors) orelse std.math.maxInt(usize)).compare(options.limits.cache) == .gt) {
        if (options.diagnostics) |d| d.* = .{ .reason = .cache_too_large };
        return error.TooLarge;
    }
    return .{ .gpa = gpa, .nfa = nfa, .all = all, .leftmost = leftmost, .captors = captors, .dialect = options.syntax.dialect, .matching = options.matching, .id = identity.take() };
}

/// Each pattern's automaton with its groups, charged to `Limits.nfa` together.
fn captorsOf(gpa: Allocator, hirs: []const Hir, options: Options) CompileError![]Nfa {
    var charged: Charged = .{ .child = gpa, .left = options.limits.nfa.raw() };
    const captors = charged.allocator().alloc(Nfa, hirs.len) catch |err| {
        if (!charged.over) return err;
        if (options.diagnostics) |d| d.* = .{ .reason = .nfa_too_large };
        return error.TooLarge;
    };
    var made: usize = 0;
    errdefer {
        for (captors[0..made]) |*nfa| nfa.deinit(gpa);
        gpa.free(captors);
    }
    for (hirs, captors) |*hir, *nfa| {
        nfa.* = try compile_mod.compileWithin(&charged, hir, .{
            .limits = options.limits,
            .utf8 = options.syntax.utf8,
            .ecma = options.syntax.dialect == .ecmascript,
        }, options.diagnostics);
        made += 1;
    }
    return captors;
}

fn freeCaptors(gpa: Allocator, captors: []Nfa) void {
    for (captors) |*nfa| nfa.deinit(gpa);
    gpa.free(captors);
}

/// What one PikeVM needs to run any of `captors`, and the most groups one has: both zero of none.
fn captorSizes(captors: []const Nfa) struct { pike: pikevm.Sizes, groups: usize } {
    var pike: pikevm.Sizes = .{ .threads = 0, .slots = 0, .stack = 0 };
    var most: usize = 0;
    for (captors) |*nfa| {
        pike = .most(pike, pikevm.sizes(nfa));
        most = @max(most, nfa.groups);
    }
    return .{ .pike = pike, .groups = most };
}

/// What a `Cache` of the set allocates, or null past `usize`: what `Limits.cache` bounds.
fn cacheBytesOf(nfa: *const Nfa, all: ?lazy.Dfa, leftmost: ?lazy.Dfa, captors: []const Nfa) ?usize {
    var total = pikevm.sizes(nfa).bytes() orelse return null;
    if (all) |d| total = std.math.add(usize, total, d.bytes()) catch return null;
    if (leftmost) |d| total = std.math.add(usize, total, d.bytes()) catch return null;
    if (captors.len > 0) {
        const size = captorSizes(captors);
        total = std.math.add(usize, total, size.pike.bytes() orelse return null) catch return null;
        total = std.math.add(usize, total, std.math.mul(usize, size.groups, @sizeOf(?Span)) catch return null) catch return null;
    }
    // `scratch` holds a word for its length before its bits.
    const bits = ((@as(usize, nfa.patterns) + @bitSizeOf(usize) - 1) / @bitSizeOf(usize) + 1) * @sizeOf(usize);
    return std.math.add(usize, total, bits) catch null;
}

/// The engines the set has: the PikeVM always, and each lazy DFA unless its store cannot hold the
/// fewest states a search needs, or the set's line end is a byte its assertions tell apart otherwise
/// (`Regex.Engines`).
pub const Engines = struct { pikevm: bool = true, all: bool, leftmost: bool };

/// The stepping automaton over the set (Automaton.zig): `patterns` says which matched. Null where
/// the set has no lazy DFA of the all kind, or one with quit bytes. `set` stays where it is while
/// the automaton is used.
pub fn automaton(set: *const Set) ?Automaton {
    return Automaton.of(&set.nfa, if (set.all) |*d| d else return null, set.id);
}

pub fn engines(set: *const Set) Engines {
    return .{ .all = set.all != null, .leftmost = set.leftmost != null };
}

pub fn deinit(set: *Set) void {
    set.nfa.deinit(set.gpa);
    freeCaptors(set.gpa, set.captors);
    set.* = undefined;
}

/// How many patterns the set holds.
pub fn len(set: *const Set) u32 {
    return set.nfa.patterns;
}

/// The pattern `m` matched. `m` is this set's, checked in every build.
pub fn pattern(set: *const Set, m: Match) Pattern {
    aegis.assert.invariant(m.set == set.id, "a match is read against the set that found it");
    return m.index;
}

/// The automaton of pattern `index` alone, where the set keeps one.
fn captor(set: *const Set, index: Pattern) *const Nfa {
    aegis.assert.invariant(set.captors.len > 0, "a set gives groups where it was compiled with them");
    aegis.assert.invariant(index.raw() < set.captors.len, "a pattern is one of the set's");
    return &set.captors[index.raw()];
}

/// The capture groups of pattern `index`, the whole match (group 0) among them. The set was compiled
/// with `Options.groups`, checked in every build, as in `captureIndex`, `captureName` and `groups`.
pub fn captureCount(set: *const Set, index: Pattern) u32 {
    return set.captor(index).groups;
}

/// The number of the group of pattern `index` named `name`, as `Regex.captureIndex` says it.
pub fn captureIndex(set: *const Set, index: Pattern, name: []const u8) ?u32 {
    return set.captor(index).groupNamed(name);
}

/// The name of group `group` of pattern `index`, or null where it has none.
pub fn captureName(set: *const Set, index: Pattern, group: u32) ?[]const u8 {
    return set.captor(index).nameOf(group);
}

/// What one task's searches of the set need, allocated once: no search allocates. It serves one
/// iteration at a time: a search begun on it ends every `Matches` begun before.
pub const Cache = struct {
    /// Private: the allocator `cache` took, which `deinit` frees with.
    gpa: Allocator,
    pike: pikevm.Cache,
    all: ?lazy.Cache,
    leftmost: ?lazy.Cache,
    /// A bit per pattern, for a search that asks which matched without a caller's set.
    scratch: std.bit_set.Dynamic,
    /// What runs the pattern that matched for its groups, sized to the largest; null in a set
    /// without them.
    captor: ?pikevm.Cache,
    /// The groups `groups` last wrote, as many as any pattern has.
    groups: []?Span,
    /// The set it was made for.
    set: u64,
    /// Raised by every search: an iteration holds the cache to its own (`Regex.Cache.generation`).
    generation: u64 = 0,
    /// How the last search was answered, for the tests that count each path.
    last: Path = .pikevm,

    pub const Path = enum {
        /// The PikeVM alone: the set has no lazy DFA for the search.
        pikevm,
        /// A lazy DFA, and for `first` the PikeVM over the span cut at the match's end.
        lazy_dfa,
        /// The lazy DFA quit or gave up, and the PikeVM searched the span.
        lazy_dfa_fell_back,
    };

    pub fn deinit(c: *Cache) void {
        const gpa = c.gpa;
        c.pike.deinit(gpa);
        if (c.all) |*l| l.deinit(gpa);
        if (c.leftmost) |*l| l.deinit(gpa);
        c.scratch.deinit(gpa);
        if (c.captor) |*p| p.deinit(gpa);
        gpa.free(c.groups);
        c.* = undefined;
    }

    /// The iteration that began at `generation` is still the cache's last search.
    fn serves(c: *const Cache, generation: u64) void {
        aegis.assert.invariant(c.generation == generation, "a cache serves one iteration at a time");
    }
};

pub fn cache(set: *const Set, gpa: Allocator) Allocator.Error!Cache {
    var pike: pikevm.Cache = try .init(gpa, &set.nfa);
    errdefer pike.deinit(gpa);
    var all: ?lazy.Cache = if (set.all) |*d| try .init(gpa, d) else null;
    errdefer if (all) |*l| l.deinit(gpa);
    var leftmost: ?lazy.Cache = if (set.leftmost) |*d| try .init(gpa, d) else null;
    errdefer if (leftmost) |*l| l.deinit(gpa);
    var scratch: std.bit_set.Dynamic = try .initEmpty(gpa, set.len());
    errdefer scratch.deinit(gpa);
    const size = captorSizes(set.captors);
    var own: ?pikevm.Cache = if (set.captors.len > 0) try .initSized(gpa, size.pike, set.captors[0].states.len) else null;
    errdefer if (own) |*p| p.deinit(gpa);
    const spans = try gpa.alloc(?Span, size.groups);
    return .{ .gpa = gpa, .pike = pike, .all = all, .leftmost = leftmost, .scratch = scratch, .captor = own, .groups = spans, .set = set.id };
}

/// Which patterns matched: a bit per pattern, allocated once by the caller (`Set.patterns`) and
/// filled by `matches`.
pub const Patterns = struct {
    /// Private: the allocator `patterns` took, which `deinit` frees with.
    gpa: Allocator,
    bits: std.bit_set.Dynamic,
    set: u64,

    pub fn deinit(p: *Patterns) void {
        p.bits.deinit(p.gpa);
        p.* = undefined;
    }

    pub fn contains(p: *const Patterns, index: Pattern) bool {
        return p.bits.isSet(index.raw());
    }

    pub fn count(p: *const Patterns) usize {
        return p.bits.count();
    }

    /// The lowest pattern that matched.
    pub fn first(p: *const Patterns) ?Pattern {
        const at = p.bits.findFirstSet() orelse return null;
        return Pattern.from(@intCast(at), p.bits.bit_length) catch aegis.assert.never("a set bit is a pattern of the set");
    }

    /// The highest pattern that matched (gitignore's last match).
    pub fn last(p: *const Patterns) ?Pattern {
        const at = p.bits.findLastSet() orelse return null;
        return Pattern.from(@intCast(at), p.bits.bit_length) catch aegis.assert.never("a set bit is a pattern of the set");
    }

    /// The patterns that matched, lowest first.
    pub fn iterator(p: *const Patterns) Iterator {
        return .{ .inner = p.bits.iterator(.{}), .len = p.bits.bit_length };
    }

    pub const Iterator = struct {
        inner: std.bit_set.Dynamic.Iterator(.{}),
        /// The set's pattern count: every bit the iterator finds lies below it.
        len: usize,

        pub fn next(it: *Iterator) ?Pattern {
            const at = it.inner.next() orelse return null;
            return Pattern.from(@intCast(at), it.len) catch aegis.assert.never("a set bit is a pattern of the set");
        }
    };
};

/// A bit per pattern of the set, for `matches` to fill.
pub fn patterns(set: *const Set, gpa: Allocator) Allocator.Error!Patterns {
    return .{ .gpa = gpa, .bits = try .initEmpty(gpa, set.len()), .set = set.id };
}

/// Whether some pattern matches where `options` look in `haystack`. `error.HaystackTooLong` never
/// occurs: a set holds no lookaround (refused at compile), so it stores no rows.
pub fn isMatch(set: *const Set, c: *Cache, haystack: []const u8, options: SearchOptions) SearchError!bool {
    set.checkCache(c);
    c.generation += 1;
    var earliest: Input = .from(haystack, options);
    earliest.earliest = true;
    c.scratch.unsetAll();
    return set.searchAll(c, earliest, &c.scratch) > 0;
}

/// Every pattern with a match where `options` look in `haystack`, each pattern's matches taken on
/// their own, in `out` (cleared first); whether any did. Anchored at `both`, only a match
/// covering the span counts. `error.HaystackTooLong` never occurs: a set stores no rows.
pub fn matches(set: *const Set, c: *Cache, haystack: []const u8, out: *Patterns, options: SearchOptions) SearchError!bool {
    set.checkCache(c);
    aegis.assert.invariant(out.set == set.id, "a pattern set is filled by the set it was made for");
    out.bits.unsetAll();
    c.generation += 1;
    return set.searchAll(c, .from(haystack, options), &out.bits) > 0;
}

/// The all kind on the lazy DFA, or the PikeVM where it has none, quits or gives up: how many
/// patterns `out` holds after (callers clear it first).
fn searchAll(set: *const Set, c: *Cache, input: Input, out: *std.bit_set.Dynamic) usize {
    if (set.all) |*d| {
        if (lazy.searchAll(&set.nfa, d, &c.all.?, input, out)) |found| {
            c.last = .lazy_dfa;
            return found;
        } else |_| c.last = .lazy_dfa_fell_back;
    } else c.last = .pikevm;
    // The bits set before the fallback are matches, enough for an earliest search; the PikeVM
    // finds every pattern's again otherwise.
    const before = out.count();
    if (input.earliest and before > 0) return before;
    _ = pikevm.searchAll(&set.nfa, &c.pike, input, out);
    return out.count();
}

/// The leftmost match over the set where `options` look in `haystack`, with the pattern it belongs to:
/// the longest where `Options.matching` asks it, and otherwise the leftmost-first, as if the patterns
/// were one alternation in index order. `error.HaystackTooLong` never occurs: a set stores no rows.
pub fn first(set: *const Set, c: *Cache, haystack: []const u8, options: SearchOptions) SearchError!?Match {
    set.checkCache(c);
    const input: Input = .from(haystack, options);
    c.generation += 1;
    return set.firstIn(c, input);
}

fn firstIn(set: *const Set, c: *Cache, input: Input) ?Match {
    if (input.whole) {
        // Every match covers the span, and the alternation prefers the lowest pattern.
        c.scratch.unsetAll();
        if (set.searchAll(c, input, &c.scratch) == 0) return null;
        const lowest: u32 = @intCast(c.scratch.findFirstSet().?);
        const index = Pattern.from(lowest, set.len()) catch aegis.assert.never("a set bit is a pattern of the set");
        return .{ .span = input.span, .index = index, .set = set.id };
    }
    const preferred = set.preferredIn(c, input) orelse return null;
    if (set.matching == .leftmost_first) return preferred;
    // The lowest pattern that matches all of the longest.
    var only = input;
    only.span = .{ .start = preferred.span.start, .end = set.longestEnd(c, input, preferred.span.start) };
    only.whole = true;
    return set.firstIn(c, only);
}

/// Where the longest match in `input` that starts at `start` ends, `start` being where the leftmost
/// one does (`Regex` finds a pattern's so).
fn longestEnd(set: *const Set, c: *Cache, input: Input, start: usize) usize {
    var ahead = input;
    ahead.span.start = start;
    ahead.anchored = true;
    if (set.all) |*d| {
        const swept: ?usize = if (lazy.search(&set.nfa, d, &c.all.?, ahead)) |end|
            end orelse aegis.assert.never("a match starts where one was found")
        else |err| switch (err) {
            // The PikeVM below searches what a DFA quits on or gives up.
            error.Quit, error.GaveUp => null,
        };
        if (swept) |end| return end;
    }
    var slots: [1]?usize = undefined;
    return pikevm.searchLongest(&set.nfa, &c.pike, ahead, &slots) orelse aegis.assert.never("a match starts where one was found");
}

fn preferredIn(set: *const Set, c: *Cache, input: Input) ?Match {
    var cut = input;
    if (set.leftmost) |*d| {
        var from: usize = undefined;
        if (lazy.searchFrom(&set.nfa, d, &c.leftmost.?, input, &from, null, null)) |found| {
            c.last = .lazy_dfa;
            const end = found orelse return null;
            // Cut at the end, the PikeVM's leftmost-first match is the same: no match starts
            // earlier, and the preferred one from its start ends there.
            cut.span = .{ .start = from, .end = end };
        } else |_| c.last = .lazy_dfa_fell_back;
    } else c.last = .pikevm;
    var slots: [2]?usize = undefined;
    _ = pikevm.search(&set.nfa, &c.pike, cut, &slots) orelse {
        aegis.assert.invariant(c.last != .lazy_dfa, "the match the lazy DFA found is found again");
        return null;
    };
    const index = Pattern.from(c.pike.pattern, set.len()) catch aegis.assert.never("the PikeVM's match belongs to a pattern of the set");
    return .{ .span = .{ .start = slots[0].?, .end = slots[1].? }, .index = index, .set = set.id };
}

/// Every match in turn, each the leftmost-first one over the set from where the one before ended,
/// with its pattern: what `first` gives, in the order of their places and apart, by the rules
/// `Regex.findAll` states for its dialect, its anchors and its work. A place where two patterns match
/// gives the match `first` prefers, and the other none: `matches` says which patterns match at all.
///
/// The cache serves one iteration at a time: once another search begins on it, taking the next
/// match is refused, in every build. `groups` is no search: it may be asked inside the loop.
pub fn findAll(set: *const Set, c: *Cache, haystack: []const u8, options: SearchOptions) Matches {
    set.checkCache(c);
    return .{ .set = set, .cache = c, .iteration = .{ .input = .from(haystack, options), .dialect = set.dialect, .utf8 = set.nfa.utf8 } };
}

pub const Matches = struct {
    set: *const Set,
    cache: *Cache,
    iteration: Iteration,
    /// The cache's at the first step.
    generation: ?u64 = null,

    /// The next match. `error.HaystackTooLong` never occurs: a set stores no rows.
    pub fn next(m: *Matches) SearchError!?Match {
        if (m.generation) |g| m.cache.serves(g) else {
            m.cache.generation += 1;
            m.generation = m.cache.generation;
        }
        while (m.iteration.next()) |input| {
            const found = m.set.firstIn(m.cache, input) orelse return null;
            if (m.iteration.take(found.span)) return found;
        }
        return null;
    }
};

/// The matches where `options` look in `haystack`, overlapping: at each position where some match ends,
/// for each pattern the longest of its matches that ends there. They come in the order they end; of one
/// end, in the order they start; of one start, in the order of their patterns. `Regex.overlapping` says
/// what they are for and what they cost: one search's work, however many there are.
///
/// The cache serves one iteration at a time, as `findAll` says; `groups` may be asked inside the loop.
pub fn overlapping(set: *const Set, c: *Cache, haystack: []const u8, options: SearchOptions) Overlapping {
    set.checkCache(c);
    return .{ .set = set, .cache = c, .input = .from(haystack, options) };
}

/// The matches `overlapping` gives, one after another.
pub const Overlapping = struct {
    set: *const Set,
    cache: *Cache,
    input: Input,
    /// The search, once begun, and the cache's generation then.
    search: ?pikevm.Overlapping = null,
    generation: u64 = 0,

    /// The next match. `error.HaystackTooLong` never occurs: a set stores no rows.
    pub fn next(o: *Overlapping) SearchError!?Match {
        if (o.search == null) {
            o.cache.generation += 1;
            o.cache.last = .pikevm;
            o.generation = o.cache.generation;
            o.search = .begin(&o.set.nfa, &o.cache.pike, o.input);
        }
        o.cache.serves(o.generation);
        const found = o.search.?.next() orelse return null;
        const index = Pattern.from(found.pattern, o.set.len()) catch aegis.assert.never("a match state is of a pattern of the set");
        return .{ .span = found.span, .index = index, .set = o.set.id };
    }
};

/// How a set's stream is searched. A match's groups are not kept: with `text`, the pattern compiled alone
/// gives them where no assertion looks past the match.
pub const StreamOptions = struct {
    /// `Regex.StreamOptions.window`.
    window: aegis.units.Bytes(usize) = .literal("64KiB"),
    /// `Regex.StreamOptions.text`.
    text: bool = false,
};
/// `Regex.StreamError`.
pub const StreamError = Stream_mod.Error;

/// Searches a haystack that comes a piece at a time, as `Regex.stream` does: the matches are
/// `findAll`'s on the whole haystack, wherever it is cut. The set stays where it is and outlives the
/// stream.
pub fn stream(set: *const Set, gpa: Allocator, options: StreamOptions) Allocator.Error!Stream {
    return .{ .set = set, .search = try .init(gpa, &set.nfa, set.dialect, set.matching == .leftmost_longest, .{ .window = options.window, .text = options.text }) };
}

/// A haystack in pieces, being searched (`stream`). One thread uses it at a time.
pub const Stream = struct {
    /// Private, as the search is.
    set: *const Set,
    search: Stream_mod,

    /// Frees what `stream` allocated.
    pub fn deinit(s: *Stream) void {
        s.search.deinit();
    }

    /// The haystack's next piece, of any length. It is read by `next`, and must stay as it is until
    /// `next` gives null, which it must before the next piece.
    pub fn feed(s: *Stream, piece: []const u8) error{StreamTooLong}!void {
        return s.search.feed(piece);
    }

    /// There is no more after the pieces fed.
    pub fn finish(s: *Stream) void {
        s.search.finish();
    }

    /// The next match with its pattern, or null where it needs more of the haystack, or there is no more.
    /// Its positions count from the haystack's start, so `groups` does not take it.
    pub fn next(s: *Stream) StreamError!?Match {
        const found = try s.search.next() orelse return null;
        const index = Pattern.from(found.pattern, s.set.len()) catch aegis.assert.never("a match state is of a pattern of the set");
        return .{ .span = found.span, .index = index, .set = s.set.id };
    }

    /// The bytes of the match `next` just gave, with `StreamOptions.text`; until the next call of `next`.
    pub fn text(s: *const Stream) []const u8 {
        return s.search.text();
    }
};

/// The groups of `m`, a match this set found in `haystack`: `captureCount` of its pattern's, the
/// whole match first, null where one took no part. They live in the cache until `groups` is asked
/// again. The pattern runs once more, alone, over the match: the work is its automaton times the
/// match's length, whatever the set holds.
///
/// The set was compiled with `Options.groups`, `m` is this set's, and `haystack` is the one it was
/// found in: each checked in every build.
pub fn groups(set: *const Set, c: *Cache, haystack: []const u8, m: Match) Groups {
    set.checkCache(c);
    const nfa = set.captor(set.pattern(m));
    aegis.assert.invariant(m.span.start <= m.span.end and m.span.end <= haystack.len, "a match's span lies inside the haystack it was found in");
    const pike = &c.captor.?;
    pike.aim(nfa);
    const slots = pike.slots[0..nfa.slots()];
    // Covering the match, the preferred way is the search's own: a preferred one that also ends
    // there would have been its match.
    const input: Input = .{ .haystack = haystack, .span = m.span, .whole = true };
    aegis.assert.invariant(pikevm.search(nfa, pike, input, slots) != null, "a match is read against the haystack it was found in");
    const out = c.groups[0..nfa.groups];
    for (out, 0..) |*span, g| {
        span.* = if (slots[2 * g]) |start| .{ .start = start, .end = slots[2 * g + 1].? } else null;
    }
    return out;
}

fn checkCache(set: *const Set, c: *const Cache) void {
    aegis.assert.invariant(c.set == set.id, "a cache searches the set it was made for");
}
