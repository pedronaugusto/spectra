//! The PikeVM: the NFA simulated one byte at a time over every thread at once, regex-automata's.
//! Threads are kept in order of preference, so the first to reach the match state is the
//! leftmost-first match, and each carries its capture slots. Each state is entered at most once
//! per position, so a search visits at most (states × positions) states whatever the pattern:
//! counted in every build and checked in safe ones.
//!
//! An automaton with ECMAScript's empty checks (`Nfa.loop_checks`) has threads that are a state
//! and a bit, whether the thread read a byte since its innermost `loop_begin`: two threads at one
//! state with different bits have different futures, so each pair is entered once per position
//! (Barrière and Pit-Claudel's two copies of the automaton, PLDI 2024 §4.1), twice the states.
//!
//! A search allocates nothing: what it needs is the `Cache`, sized to the automaton once.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
/// Whether this module builds with runtime safety (Debug, ReleaseSafe), where the search's bounds are checked.
const safety = builtin.optimize.runtimeSafety();
const Allocator = std.mem.Allocator;
const Nfa = @import("Nfa.zig");
const look = @import("nfa/look.zig");
const oracle = @import("oracle.zig");

pub const Span = struct {
    start: usize,
    end: usize,

    pub fn len(s: Span) usize {
        return s.end - s.start;
    }
};

/// Where a caller's search looks, and what it holds a match to.
pub const SearchOptions = struct {
    /// The part searched; assertions still see the whole haystack. Null: all of it. Checked in
    /// every build: it lies inside the haystack.
    span: ?Span = null,
    /// `start`: a match begins where the span does. `both`: it covers the span.
    anchored: enum { no, start, both } = .no,
};

/// What a search reads: a span of the haystack, and whether a match must start where it does.
/// Assertions see the whole haystack.
pub const Input = struct {
    haystack: []const u8,
    span: Span,
    anchored: bool = false,
    /// Stop at the first match found, which is not then the leftmost-first one's end: whether
    /// any match exists is all it answers.
    earliest: bool = false,
    /// Only a match that covers the span counts: anchored at its start, ending at its end.
    whole: bool = false,

    /// Whether a match must start where the span does.
    pub fn startAnchored(input: Input) bool {
        return input.anchored or input.whole;
    }

    pub fn of(haystack: []const u8) Input {
        return .{ .haystack = haystack, .span = .{ .start = 0, .end = haystack.len } };
    }

    /// What a caller's search of `haystack` reads.
    pub fn from(haystack: []const u8, options: SearchOptions) Input {
        const span: Span = options.span orelse .{ .start = 0, .end = haystack.len };
        aegis.assert.invariant(span.start <= span.end and span.end <= haystack.len, "a search's span lies inside the haystack");
        return .{ .haystack = haystack, .span = span, .anchored = options.anchored == .start, .whole = options.anchored == .both };
    }
};

/// A thread: a state, and with empty checks its bit, as one index (`state × lanes + bit`).
const Key = SparseSet.Key;

const SparseSet = @import("SparseSet.zig");

/// The threads at one position: which, and each one's slots.
pub const Active = struct {
    set: SparseSet,
    /// `stride` slots per thread, and one row more of absent slots for a thread just started.
    table: []?usize,

    fn init(gpa: Allocator, threads: usize, slots: usize) Allocator.Error!Active {
        var set: SparseSet = try .init(gpa, threads);
        errdefer set.deinit(gpa);
        return .{ .set = set, .table = try gpa.alloc(?usize, (threads + 1) * slots) };
    }

    fn deinit(a: *Active, gpa: Allocator) void {
        a.set.deinit(gpa);
        gpa.free(a.table);
    }

    fn row(a: *Active, stride: usize, key: Key) []?usize {
        return a.table[key * stride ..][0..stride];
    }

    fn absent(a: *Active, stride: usize) []?usize {
        const rows = a.set.dense.len;
        const r = a.table[rows * stride ..][0..stride];
        @memset(r, null);
        return r;
    }
};

pub const Follow = union(enum) {
    explore: struct { id: Nfa.StateId, read: bool },
    restore: struct { slot: u32, value: ?usize },
};

/// What a `Cache` holds for an automaton, counted: the one figure both the compiler's refusal
/// (`Limits.cache`) and `Cache.init`'s allocations are made from.
pub const Sizes = struct {
    /// Entries of each thread set, and rows of its slot table but the absent row: the states,
    /// twice over with empty checks.
    threads: usize,
    /// Slots per thread.
    slots: usize,
    /// Entries of the closure's stack.
    stack: usize,

    /// What an automaton of either size needs.
    pub fn most(a: Sizes, b: Sizes) Sizes {
        return .{ .threads = @max(a.threads, b.threads), .slots = @max(a.slots, b.slots), .stack = @max(a.stack, b.stack) };
    }

    /// The bytes they come to, or null past `usize`.
    pub fn bytes(s: Sizes) ?usize {
        const set = mul(s.threads, SparseSet.bytes_per) orelse return null;
        const table = mul(mul(add(s.threads, 1) orelse return null, s.slots) orelse return null, @sizeOf(?usize)) orelse return null;
        const active = add(set, table) orelse return null;
        const both = mul(active, 2) orelse return null;
        const stack = mul(s.stack, @sizeOf(Follow)) orelse return null;
        const slots = mul(s.slots, @sizeOf(?usize)) orelse return null;
        return add(add(both, stack) orelse return null, slots);
    }

    fn mul(x: usize, y: usize) ?usize {
        return std.math.mul(usize, x, y) catch null;
    }

    fn add(x: usize, y: usize) ?usize {
        return std.math.add(usize, x, y) catch null;
    }
};

/// What a `Cache` for `nfa` holds. Within one position each thread is entered once, and pushes
/// at most one restore or alternative per state, or its alternatives past the first; a clear
/// pushes a restore per slot it empties. With empty checks every state is two threads.
pub fn sizes(nfa: *const Nfa) Sizes {
    var cleared: usize = 0;
    for (nfa.states) |s| switch (s) {
        .clear => |cl| cleared += cl.end - cl.first,
        else => {},
    };
    const n = lanes(nfa);
    return .{ .threads = nfa.states.len * n, .slots = nfa.slots(), .stack = (nfa.states.len + nfa.alternatives.len + cleared) * n + 1 };
}

/// Threads per state: two with empty checks, a bit each, else one.
pub fn lanes(nfa: *const Nfa) u32 {
    return if (nfa.loop_checks) 2 else 1;
}

/// A thread's key: its state, and with empty checks its bit.
pub fn keyOf(nfa: *const Nfa, id: Nfa.StateId, read: bool) Key {
    return if (nfa.loop_checks) id.raw() * 2 + @intFromBool(read) else id.raw();
}

pub fn stateOf(nfa: *const Nfa, key: Key) Nfa.StateId {
    return nfa.stateAt(if (nfa.loop_checks) key / 2 else key);
}

/// What one automaton's searches need, made once: no search allocates.
pub const Cache = struct {
    curr: Active,
    next: Active,
    stack: []Follow,
    /// Every slot of the automaton, for a search that wants them all.
    slots: []?usize,
    /// The states of the automaton it was made for: a cache of another size is refused here, and one
    /// of another pattern by what owns both (`Regex`, `Set`).
    states: usize,
    /// States entered by the last search, summed over its positions: 64 bits on every target, since a
    /// search takes states times positions of them.
    visited: u64 = 0,
    /// The pattern whose match the last search found: 0 but in a set.
    pattern: u32 = 0,
    /// What a position counts from in the slots: how much of a haystack in pieces lies before the
    /// piece searched (Stream.zig), and 0 for a haystack held whole.
    base: usize = 0,
    /// Lookaround's rows over the haystack being searched, for an automaton with `check` states:
    /// set by the caller once the stored ones are built, read by every `check`. With `streams`,
    /// the plan's streamed lookarounds run beside the search, one position ahead of its step.
    rows: ?Rows = null,

    pub const Rows = struct { plan: *const oracle.Plan, cache: *oracle.Cache, streams: bool };

    /// Allocates what `sizes(nfa)` counts, which `Limits.cache` has bounded at compile.
    pub fn init(gpa: Allocator, nfa: *const Nfa) Allocator.Error!Cache {
        return initSized(gpa, sizes(nfa), nfa.states.len);
    }

    /// `init`, of `size`: for one automaton after another, each no larger, `aim` before each.
    pub fn initSized(gpa: Allocator, size: Sizes, states: usize) Allocator.Error!Cache {
        var curr: Active = try .init(gpa, size.threads, size.slots);
        errdefer curr.deinit(gpa);
        var next: Active = try .init(gpa, size.threads, size.slots);
        errdefer next.deinit(gpa);
        const stack = try gpa.alloc(Follow, size.stack);
        errdefer gpa.free(stack);
        const slots = try gpa.alloc(?usize, size.slots);
        return .{ .curr = curr, .next = next, .stack = stack, .slots = slots, .states = states };
    }

    /// Makes `nfa` the automaton it searches, one that fits what it was sized for.
    pub fn aim(c: *Cache, nfa: *const Nfa) void {
        const size = sizes(nfa);
        aegis.assert.invariant(size.threads <= c.curr.set.dense.len and size.slots <= c.slots.len and size.stack <= c.stack.len, "a cache holds each automaton it is sized for");
        c.states = nfa.states.len;
    }

    pub fn deinit(c: *Cache, gpa: Allocator) void {
        c.curr.deinit(gpa);
        c.next.deinit(gpa);
        gpa.free(c.stack);
        gpa.free(c.slots);
        c.* = undefined;
    }
};

/// The leftmost-first match in `input`: where it ends, with as many slots as `slots` holds
/// written (group `g`'s start and end at `2g` and `2g+1`, null where it took no part). In UTF-8,
/// an empty match that would split a code point is passed over for the next one, in the same scan:
/// its thread ends there, and the others go on.
pub fn search(nfa: *const Nfa, cache: *Cache, input: Input, slots: []?usize) ?usize {
    aegis.assert.invariant(cache.states == nfa.states.len, "a cache searches the automaton it was made for");
    aegis.assert.invariant(slots.len <= nfa.slots(), "a search writes the slots the automaton has");
    aegis.assert.invariant(input.span.start <= input.span.end and input.span.end <= input.haystack.len, "a span lies in its haystack");
    cache.visited = 0;
    const stride = slots.len;
    const start = nfa.start_anchored;
    const anchored = input.startAnchored() or nfa.start_anchored == nfa.start_unanchored;
    var curr = &cache.curr;
    var next = &cache.next;
    curr.set.len = 0;
    next.set.len = 0;
    var found: ?usize = null;
    var at = input.span.start;
    if (cache.rows) |r| if (r.streams) r.cache.begin(r.plan, at);
    while (at <= input.span.end) : (at += 1) {
        if (curr.set.len == 0) {
            if (found != null) break;
            if (anchored and at > input.span.start) break;
        }
        // The streams closed here and at the next position, which the step's closure reads.
        if (cache.rows) |r| if (r.streams) r.cache.advance(r.plan, input.haystack, @min(at + 1, input.haystack.len));
        // A thread started here comes after every thread started before: leftmost first.
        if (found == null and (!anchored or at == input.span.start)) {
            closure(nfa, cache, curr, next.absent(stride), input.haystack, at, start, true);
        }
        if (nexts(nfa, cache, curr, next, input, at, slots)) found = at;
        if (input.earliest and found != null) break;
        std.mem.swap(*Active, &curr, &next);
        next.set.len = 0;
    }
    if (safety) {
        const positions = input.span.end - input.span.start + 1;
        aegis.assert.invariant(cache.visited <= @as(u64, 2) * nfa.states.len * lanes(nfa) * positions, "a search enters each thread at most once per position and step");
    }
    return found;
}

/// Whether a match may end at `at` (`oracle.isBoundary`).
pub const isBoundary = oracle.isBoundary;

/// Reading backward from `input.span.end`, anchored there, down to no further than its start:
/// the preferred match, in ECMA-262's backward direction (a lookbehind's body, compiled
/// `backward`), with as many slots as `slots` holds written; where it ends, which is its left
/// end. Each thread is entered at most once per position, as forward.
pub fn searchBackward(nfa: *const Nfa, cache: *Cache, input: Input, slots: []?usize) ?usize {
    aegis.assert.invariant(cache.states == nfa.states.len, "a cache searches the automaton it was made for");
    aegis.assert.invariant(slots.len <= nfa.slots(), "a search writes the slots the automaton has");
    aegis.assert.invariant(input.span.start <= input.span.end and input.span.end <= input.haystack.len, "a span lies in its haystack");
    cache.visited = 0;
    const stride = slots.len;
    var curr = &cache.curr;
    var next = &cache.next;
    curr.set.len = 0;
    next.set.len = 0;
    var found: ?usize = null;
    var at = input.span.end;
    closure(nfa, cache, curr, next.absent(stride), input.haystack, at, nfa.start_anchored, true);
    while (true) {
        if (curr.set.len == 0) break;
        for (curr.set.items()) |key| {
            cache.visited += 1;
            const id = stateOf(nfa, key);
            const target: ?Nfa.StateId = switch (nfa.state(id)) {
                .byte_range => |t| if (at > input.span.start and t.contains(input.haystack[at - 1])) t.next else null,
                .sparse => |slice| blk: {
                    if (at <= input.span.start) break :blk null;
                    const byte = input.haystack[at - 1];
                    for (nfa.transitionsOf(slice)) |t| {
                        if (byte < t.lo) break :blk null;
                        if (byte <= t.hi) break :blk t.next;
                    }
                    break :blk null;
                },
                .match => {
                    @memcpy(slots, curr.row(stride, key));
                    // The first thread at the match wins, and those after it are dropped.
                    found = at;
                    break;
                },
                else => null,
            };
            if (target) |t| closure(nfa, cache, next, curr.row(stride, key), input.haystack, at - 1, t, true);
        }
        if (at == input.span.start) break;
        at -= 1;
        std.mem.swap(*Active, &curr, &next);
        next.set.len = 0;
    }
    if (safety) {
        const positions = input.span.end - input.span.start + 1;
        aegis.assert.invariant(cache.visited <= @as(u64, 2) * nfa.states.len * lanes(nfa) * positions, "a search enters each thread at most once per position and step");
    }
    return found;
}

/// Steps every thread over the byte at `at`, in order, into `next`: the first to reach the
/// match state wins, and every thread after it is dropped.
fn nexts(nfa: *const Nfa, cache: *Cache, curr: *Active, next: *Active, input: Input, at: usize, slots: []?usize) bool {
    const stride = slots.len;
    for (curr.set.items()) |key| {
        cache.visited += 1;
        const id = stateOf(nfa, key);
        const target: ?Nfa.StateId = switch (nfa.state(id)) {
            .byte_range => |t| if (at < input.span.end and t.contains(input.haystack[at])) t.next else null,
            .sparse => |slice| blk: {
                if (at >= input.span.end) break :blk null;
                const byte = input.haystack[at];
                for (nfa.transitionsOf(slice)) |t| {
                    if (byte < t.lo) break :blk null;
                    if (byte <= t.hi) break :blk t.next;
                }
                break :blk null;
            },
            .match => |pattern| {
                // Short of the span's end, a whole match is no match, and the threads after
                // this one go on.
                if (input.whole and at != input.span.end) continue;
                // An empty match inside a code point is none either. It starts there, where no
                // match of UTF-8 but an empty one can, so passing it over loses no other.
                if (nfa.utf8 and nfa.empty_ok and !isBoundary(input.haystack, at)) continue;
                @memcpy(slots, curr.row(stride, key));
                cache.pattern = pattern;
                return true;
            },
            else => null,
        };
        // A thread that read a byte has read one since its innermost `loop_begin`.
        if (target) |t| closure(nfa, cache, next, curr.row(stride, key), input.haystack, at + 1, t, true);
    }
    return false;
}

/// Every pattern with a match in `input`, each pattern's matches on their own (the all kind:
/// no thread is dropped at a match), as bits of `out` set: how many patterns were new. The scan
/// goes to the span's end, or until every pattern has matched. Each thread is entered at most
/// once per position, as in `search`. In UTF-8, where a match may be empty, one that ends
/// inside a code point's encoding is not counted, as `search` passes it over.
pub fn searchAll(nfa: *const Nfa, cache: *Cache, input: Input, out: *std.bit_set.Dynamic) usize {
    aegis.assert.invariant(cache.states == nfa.states.len, "a cache searches the automaton it was made for");
    aegis.assert.invariant(out.bit_length == nfa.patterns, "a pattern set holds a bit per pattern");
    aegis.assert.invariant(input.span.start <= input.span.end and input.span.end <= input.haystack.len, "a span lies in its haystack");
    cache.visited = 0;
    const anchored = input.startAnchored() or nfa.start_anchored == nfa.start_unanchored;
    var curr = &cache.curr;
    var next = &cache.next;
    curr.set.len = 0;
    next.set.len = 0;
    var found: usize = 0;
    var have = out.count();
    var at = input.span.start;
    while (at <= input.span.end and have < nfa.patterns) : (at += 1) {
        if (curr.set.len == 0 and anchored and at > input.span.start) break;
        if (!anchored or at == input.span.start) closure(nfa, cache, curr, next.absent(0), input.haystack, at, nfa.start_anchored, true);
        for (curr.set.items()) |key| {
            cache.visited += 1;
            const id = stateOf(nfa, key);
            const target: ?Nfa.StateId = switch (nfa.state(id)) {
                .byte_range => |t| if (at < input.span.end and t.contains(input.haystack[at])) t.next else null,
                .sparse => |slice| blk: {
                    if (at >= input.span.end) break :blk null;
                    const byte = input.haystack[at];
                    for (nfa.transitionsOf(slice)) |t| {
                        if (byte < t.lo) break :blk null;
                        if (byte <= t.hi) break :blk t.next;
                    }
                    break :blk null;
                },
                .match => |pattern| blk: {
                    if (input.whole and at != input.span.end) break :blk null;
                    // regex-automata's rule, as `search` keeps it: where a match may be empty,
                    // one ending inside a code point's encoding is not counted.
                    if (nfa.utf8 and nfa.empty_ok and !isBoundary(input.haystack, at)) break :blk null;
                    if (!out.isSet(pattern)) {
                        out.set(pattern);
                        found += 1;
                        have += 1;
                    }
                    break :blk null;
                },
                else => null,
            };
            if (target) |t| closure(nfa, cache, next, next.absent(0), input.haystack, at + 1, t, true);
        }
        std.mem.swap(*Active, &curr, &next);
        next.set.len = 0;
    }
    if (safety) {
        const positions = input.span.end - input.span.start + 1;
        aegis.assert.invariant(cache.visited <= @as(u64, 2) * nfa.states.len * lanes(nfa) * positions, "a search enters each thread at most once per position and step");
    }
    return found;
}

/// Where the thread at `id` goes on the byte at `at`, or null where it reads none before `end`.
fn stepped(nfa: *const Nfa, id: Nfa.StateId, haystack: []const u8, at: usize, end: usize) ?Nfa.StateId {
    if (at >= end) return null;
    const byte = haystack[at];
    switch (nfa.state(id)) {
        .byte_range => |t| return if (t.contains(byte)) t.next else null,
        .sparse => |slice| {
            for (nfa.transitionsOf(slice)) |t| {
                if (byte < t.lo) return null;
                if (byte <= t.hi) return t.next;
            }
            return null;
        },
        else => return null,
    }
}

/// A search taken one position at a time, its threads in the cache between two: how a haystack in
/// pieces is searched (Stream.zig), and how the longest of the leftmost matches is found. Each step
/// enters each thread at most once, as a position of `search` does.
///
/// Threads stay in the order they started, and of one start in the order of preference. So the
/// first to enter a state started earliest, and what it can still match does not depend on where it
/// started: dropping the later ones loses no leftmost match.
pub const Steps = struct {
    nfa: *const Nfa,
    cache: *Cache,
    /// As many of the match's slots as this holds, one or more, once `found`.
    slots: []?usize,
    /// Of the matches that start leftmost, the longest instead of the preferred one: a match drops
    /// only the threads that started after it.
    longest: bool,
    anchored: bool,
    /// Where the search starts, and where the match so far ends, counted as the slots are.
    start: usize,
    found: ?usize = null,
    /// Where the earliest of the threads that read the last byte stepped started.
    oldest: ?usize = null,

    /// Takes `cache` for a search from `start` on, whose first position to step is that.
    pub fn begin(nfa: *const Nfa, cache: *Cache, slots: []?usize, start: usize, anchored: bool, longest: bool) Steps {
        aegis.assert.invariant(cache.states == nfa.states.len, "a cache searches the automaton it was made for");
        aegis.assert.invariant(slots.len > 0 and slots.len <= nfa.slots(), "a stepped search writes slots the automaton has");
        cache.curr.set.len = 0;
        cache.next.set.len = 0;
        if (cache.rows) |r| if (r.streams) r.cache.begin(r.plan, start);
        return .{ .nfa = nfa, .cache = cache, .slots = slots, .longest = longest, .anchored = anchored or nfa.start_anchored == nfa.start_unanchored, .start = start };
    }

    /// Whether stepping `at`, the next position as the slots count it, could change nothing.
    pub fn done(s: *const Steps, at: usize) bool {
        if (s.cache.curr.set.len > 0) return false;
        return s.found != null or (s.anchored and at > s.start);
    }

    /// Steps the position `at` of `haystack`, whose first byte is the cache's `base`; no byte from
    /// `end` on is read by a thread, and assertions see all of `haystack`.
    pub fn step(s: *Steps, haystack: []const u8, at: usize, end: usize) void {
        const nfa = s.nfa;
        const c = s.cache;
        const stride = s.slots.len;
        if (c.rows) |r| if (r.streams) r.cache.advance(r.plan, haystack, @min(at + 1, haystack.len));
        if (s.found == null and (!s.anchored or c.base + at == s.start)) {
            closure(nfa, c, &c.curr, c.next.absent(stride), haystack, at, nfa.start_anchored, true);
        }
        s.oldest = null;
        // Where the match taken at this position starts.
        var taken: ?usize = null;
        for (c.curr.set.items()) |key| {
            c.visited += 1;
            const id = stateOf(nfa, key);
            const state = nfa.state(id);
            // Only these keep their slots; the rest were passed through.
            if (state != .byte_range and state != .sparse and state != .match) continue;
            const row = c.curr.row(stride, key);
            const started = row[0] orelse aegis.assert.never("every thread is inside the whole match's group");
            if (taken) |start| if (started > start) break;
            if (state == .match) {
                // The first here is the preferred one of its length.
                if (taken != null) continue;
                // An empty match inside a code point is none, as in `search`.
                if (nfa.utf8 and nfa.empty_ok and !isBoundary(haystack, at)) continue;
                @memcpy(s.slots, row);
                c.pattern = state.match;
                s.found = c.base + at;
                if (!s.longest) break;
                taken = started;
            } else if (stepped(nfa, id, haystack, at, end)) |to| {
                if (s.oldest == null) s.oldest = started;
                closure(nfa, c, &c.next, row, haystack, at + 1, to, true);
            }
        }
        std.mem.swap(Active, &c.curr, &c.next);
        c.next.set.len = 0;
    }
};

/// The longest match of those in `input` that start leftmost: where it ends, with as many slots as
/// `slots` holds, one or more, written as the preferred way to match it wrote them. The work is
/// bounded as `search`'s is.
pub fn searchLongest(nfa: *const Nfa, cache: *Cache, input: Input, slots: []?usize) ?usize {
    aegis.assert.invariant(input.span.start <= input.span.end and input.span.end <= input.haystack.len, "a span lies in its haystack");
    aegis.assert.invariant(!input.whole and !input.earliest, "a match that covers the span is the longest already");
    cache.visited = 0;
    var steps: Steps = .begin(nfa, cache, slots, input.span.start, input.anchored, true);
    var at = input.span.start;
    while (at <= input.span.end and !steps.done(at)) : (at += 1) steps.step(input.haystack, at, input.span.end);
    if (safety) {
        const positions = input.span.end - input.span.start + 1;
        aegis.assert.invariant(cache.visited <= @as(u64, 2) * nfa.states.len * lanes(nfa) * positions, "a search enters each thread at most once per position and step");
    }
    return steps.found;
}

/// The matches in `input`, overlapping: at each position where some match ends, for each pattern
/// once, the one that ends there and starts earliest. They come by where they end, then by where
/// they start, then by their patterns. The threads between two matches stay in the cache, so nothing
/// else may search on it. Over all of them together, each thread is entered at most once per position
/// and step, as in `search`.
///
/// No thread is dropped at a match, and they stay in the order they started (`Steps`): the first to
/// enter a pattern's match state started earliest. In a set's automaton the patterns' states are
/// apart, and of one start the lower pattern's threads come first.
pub const Overlapping = struct {
    nfa: *const Nfa,
    cache: *Cache,
    input: Input,
    anchored: bool,
    /// The position being read.
    at: usize,
    /// How many of its threads are stepped, or null before its first.
    read: ?u32 = null,

    /// A match, and the number of its pattern.
    pub const Found = struct { span: Span, pattern: u32 };

    /// Takes `cache` for the matches in `input`.
    pub fn begin(nfa: *const Nfa, cache: *Cache, input: Input) Overlapping {
        aegis.assert.invariant(cache.states == nfa.states.len, "a cache searches the automaton it was made for");
        aegis.assert.invariant(input.span.start <= input.span.end and input.span.end <= input.haystack.len, "a span lies in its haystack");
        cache.visited = 0;
        cache.curr.set.len = 0;
        cache.next.set.len = 0;
        return .{ .nfa = nfa, .cache = cache, .input = input, .anchored = input.startAnchored() or nfa.start_anchored == nfa.start_unanchored, .at = input.span.start };
    }

    /// The next match, or null once there is none.
    pub fn next(o: *Overlapping) ?Found {
        const nfa = o.nfa;
        const c = o.cache;
        const haystack = o.input.haystack;
        const span = o.input.span;
        while (o.at <= span.end) {
            const i: u32 = o.read orelse opened: {
                if (c.curr.set.len == 0 and o.anchored and o.at > span.start) return null;
                if (!o.anchored or o.at == span.start) closure(nfa, c, &c.curr, c.next.absent(1), haystack, o.at, nfa.start_anchored, true);
                break :opened 0;
            };
            if (i == c.curr.set.len) {
                std.mem.swap(Active, &c.curr, &c.next);
                c.next.set.len = 0;
                o.at += 1;
                o.read = null;
                continue;
            }
            o.read = i + 1;
            c.visited += 1;
            const key = c.curr.set.items()[i];
            const id = stateOf(nfa, key);
            const state = nfa.state(id);
            if (state == .match) {
                if (o.counts(key, i)) return .{ .span = .{ .start = c.curr.row(1, key)[0].?, .end = o.at }, .pattern = state.match };
            } else if (stepped(nfa, id, haystack, o.at, span.end)) |to| {
                closure(nfa, c, &c.next, c.curr.row(1, key), haystack, o.at + 1, to, true);
            }
        }
        if (safety) aegis.assert.invariant(c.visited <= @as(u64, 2) * nfa.states.len * lanes(nfa) * (span.end - span.start + 1), "a search enters each thread at most once per position and step");
        return null;
    }

    /// Whether the thread `key` at a match state, number `i` at this position, is a match to give.
    fn counts(o: *const Overlapping, key: Key, i: u32) bool {
        if (o.input.whole and o.at != o.input.span.end) return false;
        // An empty match inside a code point is none, as in `search`.
        if (o.nfa.utf8 and o.nfa.empty_ok and !isBoundary(o.input.haystack, o.at)) return false;
        // With empty checks a match state is two threads: the first has given its match.
        return !(o.nfa.loop_checks and o.cache.curr.set.precedes(key ^ 1, i));
    }
};

/// Adds to `into` every thread reachable from `from` by epsilon at `at`, in preference order,
/// each with `slots` as the path to it wrote them. `slots` is put back as it was. `read` is the
/// thread's bit: whether it read a byte since its innermost `loop_begin`.
fn closure(nfa: *const Nfa, cache: *Cache, into: *Active, slots: []?usize, haystack: []const u8, at: usize, from: Nfa.StateId, from_read: bool) void {
    const stride = slots.len;
    var depth: usize = 0;
    cache.stack[depth] = .{ .explore = .{ .id = from, .read = from_read } };
    depth += 1;
    while (depth > 0) {
        depth -= 1;
        switch (cache.stack[depth]) {
            .restore => |r| slots[r.slot] = r.value,
            .explore => |first| {
                var id = first.id;
                var read = first.read;
                while (into.set.insert(keyOf(nfa, id, read))) {
                    cache.visited += 1;
                    switch (nfa.state(id)) {
                        .byte_range, .sparse, .match, .fail => {
                            @memcpy(into.row(stride, keyOf(nfa, id, read)), slots);
                            break;
                        },
                        .look => |l| {
                            if (!look.holds(l.look, haystack, at, nfa.line_terminator)) break;
                            id = l.next;
                        },
                        .binary => |b| {
                            push(cache, &depth, .{ .explore = .{ .id = b.second, .read = read } });
                            id = b.first;
                        },
                        .alternation => |slice| {
                            const alts = nfa.alternativesOf(slice);
                            var k = alts.len;
                            while (k > 1) {
                                k -= 1;
                                push(cache, &depth, .{ .explore = .{ .id = alts[k], .read = read } });
                            }
                            id = alts[0];
                        },
                        .capture => |cap| {
                            if (cap.slot < stride) {
                                push(cache, &depth, .{ .restore = .{ .slot = cap.slot, .value = slots[cap.slot] } });
                                slots[cap.slot] = cache.base + at;
                            }
                            id = cap.next;
                        },
                        .clear => |cl| {
                            var slot = cl.first;
                            while (slot < @min(cl.end, stride)) : (slot += 1) {
                                if (slots[slot] == null) continue;
                                push(cache, &depth, .{ .restore = .{ .slot = slot, .value = slots[slot] } });
                                slots[slot] = null;
                            }
                            id = cl.next;
                        },
                        .loop_begin => |next| {
                            read = false;
                            id = next;
                        },
                        // An iteration past the minimum that read nothing fails.
                        .loop_end => |next| {
                            if (!read) break;
                            id = next;
                        },
                        // A lookaround's truth is its position's: every path here sees the same, so
                        // the futures merged at a state are still one.
                        .check => |k| {
                            const rows = cache.rows orelse aegis.assert.never("a search of an automaton with lookaround is given its rows");
                            if (rows.cache.truthAt(rows.plan, k.row, at) == k.negated) break;
                            // The last place the path took it, for its groups to be rebuilt.
                            if (k.slot < stride) {
                                push(cache, &depth, .{ .restore = .{ .slot = k.slot, .value = slots[k.slot] } });
                                slots[k.slot] = cache.base + at;
                            }
                            id = k.next;
                        },
                    }
                }
            },
        }
    }
}

fn push(cache: *Cache, depth: *usize, follow: Follow) void {
    aegis.assert.invariant(depth.* < cache.stack.len, "a closure pushes at most once per state and alternative");
    cache.stack[depth.*] = follow;
    depth.* += 1;
}
