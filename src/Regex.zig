//! A compiled pattern: is-match, find, captures and every match in turn. Immutable once
//! compiled, so any number of threads search it, each with a `Cache` of its own.
//!
//! Engines (`strategy.zig` chooses how they are put together): the lazy DFA finds whether there
//! is a match and where the leftmost-first one ends; the reverse lazy DFA, read back from that
//! end, where it starts; the one-pass DFA where the pattern is one-pass, else the bounded
//! backtracker, or the PikeVM where the match is longer than the backtracker's bits hold,
//! anchored over the match, its captures. Where the reverse
//! lazy DFA quits or gives up, the PikeVM searches the span cut at the end; where the lazy DFA
//! does, the whole span from its start; a pattern with no lazy DFA (`engines`) is the PikeVM's
//! alone. A pattern whose every match ends at the haystack's end is read back from there and
//! never forward. Each engine is linear in the haystack and the automaton, and is tested
//! against the others.
const Regex = @This();
const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const identity = @import("identity.zig");
const Syntax = @import("Syntax.zig");
const Limits = @import("Limits.zig");
const Charged = @import("Charged.zig");
const Ast = @import("syntax/Ast.zig");
const parse_mod = @import("syntax/parse.zig");
const diagnostic_zig = @import("syntax/diagnostic.zig");
const translate_mod = @import("hir/translate.zig");
const Hir = @import("Hir.zig");
const Nfa = @import("Nfa.zig");
const compile_mod = @import("nfa/compile.zig");
const pikevm = @import("pikevm.zig");
const lazy = @import("lazy.zig");
const strategy_mod = @import("strategy.zig");
const backtrack = @import("backtrack.zig");
const onepass_mod = @import("onepass.zig");
const prefilter_mod = @import("prefilter.zig");
const literals_mod = @import("hir/literals.zig");
const suffix_mod = @import("hir/suffix.zig");
const inner_mod = @import("hir/inner.zig");
const Automaton = @import("Automaton.zig");
const oracle = @import("oracle.zig");
const Iteration = @import("Iteration.zig");
const Stream_mod = @import("Stream.zig");

pub const Span = pikevm.Span;
pub const SearchOptions = pikevm.SearchOptions;
const Input = pikevm.Input;
/// A match's groups by number, the whole match first; null where one took no part. They live in
/// the cache, until its next search or its `deinit`.
pub const Groups = []const ?Span;
pub const Diagnostics = diagnostic_zig.Diagnostics;

gpa: Allocator,
nfa: Nfa,
/// The lazy DFA's alphabet and cache sizes; null when `Limits.lazy_dfa` holds too few states.
dfa: ?lazy.Dfa,
/// The automaton of the matches read backwards and its lazy DFA; null without a forward lazy
/// DFA, or where either is past its limit.
reverse: ?Reverse,
/// How searches put the engines together, chosen from the automaton and the engines it has.
strategy: strategy_mod.Strategy,
/// The bounded backtracker's bits and stack; null where `Limits.backtrack` holds no position.
backtracker: ?backtrack.Sizes,
/// The one-pass DFA; null where the pattern is not one-pass or its table passes
/// `Limits.onepass`.
onepass: ?onepass_mod.Dfa,
/// Where a match may start, from the literals every match starts with; null where none helps
/// or `Options.prefilter` is off.
prefilter: ?prefilter_mod.Prefilter,
/// The literal every match ends with and its prefilter, where `Strategy.reverse_suffix` leads.
suffix: ?Suffix,

/// The literals X's matches start with, where `Strategy.reverse_inner` leads: their prefilter,
/// and P's reverse automaton and lazy DFA.
inner: ?Inner,
/// The forward lazy DFA of the all kind, for the stepping automaton: worked out at compile, its
/// states in an `Automaton.Cache` of the walker's; null where `Limits.lazy_dfa` is too small.
stepper: ?lazy.Dfa = null,
/// Lookaround's oracle, where the pattern holds a lookaround: null otherwise.
look: ?Look = null,
/// Which of the leftmost matches a search gives.
matching: Matching = .leftmost_first,
/// The pattern's dialect, which says how a replacement template names groups and how `split`
/// splits.
dialect: Syntax.Dialect = .rust,
/// This pattern's identity (identity.zig): nothing else compiled in the process shares it, the same
/// pattern compiled again among them.
id: u64,

/// What a pattern with lookaround searches with. `find`, `captures` and `findAll` run the PikeVM
/// over the main automaton's `check` states, answered by rows stored before it reads a byte
/// (`search`: every lookaround the main expression queries stored). `isMatch` runs one scan of
/// the strings-only main automaton (`match_nfa`) read the way that streams the lookarounds it
/// queries directly (`match`), so it stores only the ones nested the other way. The lazy DFAs,
/// the backtracker, the one-pass DFA and the literal strategies do not run such patterns.
pub const Look = struct {
    /// Every row stored: `findAll`'s, whose searches restart along the haystack, and the rebuild
    /// runs'. It owns the row automata; the plans below are views of it.
    search: oracle.Plan,
    /// `find` and `captures`: the main expression's lookbehinds streamed beside the PikeVM, the
    /// rest stored.
    stream: oracle.Plan,
    match: oracle.Plan,
    match_nfa: Nfa,
    match_scan: oracle.Scan,
    /// `Limits.oracle`: what bounds each store, where its plan stores rows (`oracle.capacityOf`).
    limit: usize,
    /// For each positive lookaround holding groups, by number, the automaton of its body with
    /// its groups, read its way (`backward` for a lookbehind): what rebuilds its groups from the
    /// position the main match last took it at. Null for the others.
    bodies: []?Body,
    /// The main automaton with each plan's streamed lanes, as the lazy DFA reads it, and that DFA:
    /// where a match ends, for `find`/`captures` (`stream`) and `findAll` (`search`). Null where
    /// more than four stored rows are read (`Cache.Path.pikevm_columns`) or the store is too small.
    stream_combined: lazy.Combined,
    stream_dfa: ?lazy.Dfa,
    search_combined: lazy.Combined,
    search_dfa: ?lazy.Dfa,
    /// Each lookaround's row scan as a lazy DFA, by number: its automaton reading the rows of the
    /// lookarounds inside it as columns (they are stored wherever this DFA serves), on a share of
    /// `Limits.lazy_dfa`. Its DFA null where it reads more than four, or its share is too small.
    row_dfas: []?Scanner,
    /// `isMatch`'s scan of the main expression as a lazy DFA, its streamed lanes folded in.
    match_dfa: ?Scanner,

    pub const Scanner = struct { combined: lazy.Combined, dfa: ?lazy.Dfa };

    pub const Body = struct { nfa: Nfa, scan: oracle.Scan, slot: u32, groups: [2]u32 };

    fn deinit(l: *Look, gpa: Allocator) void {
        l.stream_combined.deinit(gpa);
        l.search_combined.deinit(gpa);
        for (l.row_dfas) |*r| if (r.*) |*sc| sc.combined.deinit(gpa);
        gpa.free(l.row_dfas);
        if (l.match_dfa) |*m| m.combined.deinit(gpa);
        l.stream.deinit(gpa);
        l.match.deinit(gpa);
        l.search.deinit(gpa);
        l.match_nfa.deinit(gpa);
        for (l.bodies) |*b| if (b.*) |*body| body.nfa.deinit(gpa);
        gpa.free(l.bodies);
    }

    fn memory(l: *const Look) usize {
        var held = l.stream_combined.memory() + l.search_combined.memory() + l.stream.memory() + l.match.memory() + l.search.memory() + l.match_nfa.memory();
        held += l.row_dfas.len * @sizeOf(?Scanner) + l.bodies.len * @sizeOf(?Body);
        for (l.row_dfas) |*r| if (r.*) |*sc| {
            held += sc.combined.memory();
        };
        if (l.match_dfa) |*m| held += m.combined.memory();
        for (l.bodies) |*b| if (b.*) |*body| {
            held += body.nfa.memory();
        };
        return held;
    }

    fn searchCapacity(l: *const Look) usize {
        return oracle.capacityOf(&l.search, l.limit);
    }

    fn streamCapacity(l: *const Look) usize {
        return oracle.capacityOf(&l.stream, l.limit);
    }

    fn matchCapacity(l: *const Look) usize {
        return oracle.capacityOf(&l.match, l.limit);
    }
};

pub const Suffix = struct { prefilter: prefilter_mod.Prefilter, len: usize };

pub const Inner = struct {
    prefilter: prefilter_mod.Prefilter,
    nfa: Nfa,
    dfa: lazy.Dfa,

    fn deinit(i: *Inner, gpa: Allocator) void {
        i.prefilter.deinit(gpa);
        i.nfa.deinit(gpa);
    }
};

pub const Reverse = struct { nfa: Nfa, dfa: lazy.Dfa };

pub const Options = struct {
    syntax: Syntax = .{},
    limits: Limits = .{},
    /// Where a refused pattern was refused, and why.
    diagnostics: ?*Diagnostics = null,
    matching: Matching = .leftmost_first,
    /// Whether searches skip ahead with a prefilter where the pattern's literals give one: off
    /// only to compare the paths.
    prefilter: bool = true,
};

/// Which match a search gives, of those that start where the leftmost does.
pub const Matching = enum {
    /// The one the pattern prefers: its first alternative that leads to a match, its greedy
    /// repetitions as long and its lazy ones as short as they can be. What Rust's `regex` and
    /// backtracking engines report.
    leftmost_first,
    /// The longest: `a|ab` on "ab" gives "ab". Its groups are the preferred way to match all of it,
    /// which is not POSIX's rule for them. A search reads on from where the preferred match starts,
    /// at most the haystack once more; a `Cache` holds one more lazy DFA's states (`Limits.lazy_dfa`).
    leftmost_longest,
};

pub const CompileError = error{ OutOfMemory, Invalid, Unsupported, TooLarge };

/// Compiles `pattern`, which is read during the call and not kept.
pub fn compile(gpa: Allocator, pattern: []const u8, options: Options) CompileError!Regex {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const ast = try a.create(Ast);
    ast.* = try parse_mod.parse(a, pattern, .{ .syntax = options.syntax, .limits = options.limits, .diagnostics = options.diagnostics });
    const hir = try translate_mod.translate(a, ast, options.syntax, options.limits, options.diagnostics);
    const whole = ast.node(ast.root).span;
    if (hir.lookarounds > 0) return compileLookaround(gpa, &hir, options, whole);
    const nfa = try compile_mod.compile(gpa, &hir, .{
        .limits = options.limits,
        .utf8 = options.syntax.utf8,
        .span = whole,
        .ecma = options.syntax.dialect == .ecmascript,
    }, options.diagnostics);
    errdefer {
        var held = nfa;
        held.deinit(gpa);
    }
    const dfa = lazy.build(&nfa, options.limits.lazy_dfa.raw(), .forward, .leftmost_first);
    var reverse: ?Reverse = if (dfa == null) null else try compileReverse(gpa, &hir, options, whole);
    errdefer if (reverse) |*r| r.nfa.deinit(gpa);
    var one = try onepass_mod.build(gpa, &nfa, options.limits.onepass.raw());
    errdefer if (one) |*d| d.deinit(gpa);
    const sizes = backtrack.sizes(&nfa, options.limits.backtrack.raw());
    const backtracker: ?backtrack.Sizes = if (sizes.longest() != null) sizes else null;
    // Every literal this compile extracts, together: past the limit it goes without the rest.
    var extraction: Charged = .{ .child = a, .left = options.limits.nfa.raw() };
    const prefixes = try (literals_mod.Extractor{}).extractWithin(&extraction, &hir);
    var prefilter = if (options.prefilter) try prefilter_mod.choose(gpa, &prefixes, options.limits.prefilter.raw()) else null;
    errdefer if (prefilter) |*p| p.deinit(gpa);
    var suffix: ?Suffix = if (options.prefilter and prefilter == null and dfa != null and reverse != null) try suffixOf(gpa, a, &extraction, &hir, options.limits.prefilter.raw()) else null;
    errdefer if (suffix) |*s| s.prefilter.deinit(gpa);
    var strategy = strategy_mod.choose(&nfa, dfa != null, reverse != null, prefilter != null and prefilter.?.exactLen() != null and literalAlone(&nfa, &prefixes), suffix != null);
    if (strategy != .reverse_suffix) if (suffix) |*s| {
        s.prefilter.deinit(gpa);
        suffix = null;
    };
    // Reverse inner where nothing better leads: no prefilter, no suffix, anchored at neither end.
    const anchored = nfa.start_anchored == nfa.start_unanchored;
    var inner: ?Inner = if (options.prefilter and strategy == .core and prefilter == null and !anchored) try innerOf(gpa, a, &extraction, &hir, options, whole) else null;
    errdefer if (inner) |*i| i.deinit(gpa);
    if (inner != null) strategy = .reverse_inner;
    // What each search's cache would hold, refused before any is made.
    const stepper = lazy.build(&nfa, options.limits.lazy_dfa.raw(), .forward, .all);
    const longest: ?*const lazy.Dfa = if (options.matching == .leftmost_longest) (if (stepper) |*d| d else null) else null;
    if (aegis.units.Bytes(usize).fromRaw(cacheBytesOf(&nfa, if (dfa) |*d| d else null, if (reverse) |*r| &r.dfa else null, backtracker, if (inner) |*i| &i.dfa else null, longest) orelse std.math.maxInt(usize)).compare(options.limits.cache) == .gt) {
        if (options.diagnostics) |d| d.* = .{ .span = whole, .reason = .cache_too_large };
        return error.TooLarge;
    }
    return .{ .gpa = gpa, .nfa = nfa, .dfa = dfa, .reverse = reverse, .strategy = strategy, .backtracker = backtracker, .onepass = one, .prefilter = prefilter, .suffix = suffix, .inner = inner, .stepper = stepper, .matching = options.matching, .dialect = options.syntax.dialect, .id = identity.take() };
}

/// A pattern with lookaround: the main automaton with `check` states, on the PikeVM alone, the
/// oracle's plans, and each positive lookaround's body with its groups (`Look`). Every automaton
/// it keeps, and their tables, are charged to `Limits.nfa` together: a pattern makes several for
/// each lookaround.
fn compileLookaround(gpa: Allocator, hir: *const Hir, options: Options, whole: Ast.Span) CompileError!Regex {
    var charged: Charged = .{ .child = gpa, .left = options.limits.nfa.raw() };
    return lookaroundWithin(&charged, hir, options, whole) catch |err| {
        if (err != error.OutOfMemory or !charged.over) return err;
        if (options.diagnostics) |d| d.* = .{ .span = whole, .reason = .nfa_too_large };
        return error.TooLarge;
    };
}

/// `compileLookaround`, out of memory with `charged.over` where a table passes the charge. What it
/// allocates is of `charged.child`'s memory, which frees it.
fn lookaroundWithin(charged: *Charged, hir: *const Hir, options: Options, whole: Ast.Span) CompileError!Regex {
    const gpa = charged.child;
    const a = charged.allocator();
    const ecma = options.syntax.dialect == .ecmascript;
    var nfa = try compile_mod.compileWithin(charged, hir, .{ .limits = options.limits, .utf8 = options.syntax.utf8, .span = whole, .ecma = ecma, .lookaround = true }, options.diagnostics);
    errdefer nfa.deinit(gpa);
    const plan_options: oracle.PlanOptions = .{ .limits = options.limits, .utf8 = options.syntax.utf8, .span = whole };
    var search_options = plan_options;
    search_options.layout = .{ .store_nested = true };
    var search = try oracle.planWithin(charged, hir, search_options, options.diagnostics);
    errdefer search.deinit(gpa);
    var streamed = try search.view(a, .{ .main = .forward, .store_nested = true });
    errdefer streamed.deinit(gpa);
    const bodies = try bodiesOf(charged, hir, options, whole);
    errdefer {
        for (bodies) |*b| if (b.*) |*body| body.nfa.deinit(gpa);
        gpa.free(bodies);
    }
    // `isMatch` reads the way most of the lookarounds the main expression queries read, so they
    // stream: all lookaheads, as zod's patterns are, read backward and store nothing.
    var ahead: usize = 0;
    var behind: usize = 0;
    for (search.rows) |r| if (r.parent == null) switch (r.scan) {
        .backward => ahead += 1,
        .forward => behind += 1,
    };
    const scan: oracle.Scan = if (ahead > behind) .backward else .forward;
    var match = try search.view(a, .{ .main = scan });
    errdefer match.deinit(gpa);
    var match_nfa = try compile_mod.compileWithin(charged, hir, .{ .limits = options.limits, .utf8 = options.syntax.utf8, .span = whole, .strings = true, .lookaround = true, .reverse = scan == .backward, .reverse_unanchored = scan == .backward }, options.diagnostics);
    errdefer match_nfa.deinit(gpa);
    var stream_combined = try lazy.combine(a, &nfa, &streamed, null, .forward);
    errdefer stream_combined.deinit(gpa);
    var search_combined = try lazy.combine(a, &nfa, &search, null, .forward);
    errdefer search_combined.deinit(gpa);
    const lazy_bytes = options.limits.lazy_dfa;
    const stream_dfa = if (stream_combined.too_many_columns) null else lazy.buildLook(&stream_combined.nfa, lazy_bytes.raw(), .forward, .leftmost_first, stream_combined.info());
    const search_dfa = if (search_combined.too_many_columns) null else lazy.buildLook(&search_combined.nfa, lazy_bytes.raw(), .forward, .leftmost_first, search_combined.info());
    // Each row's scan on a share of the store; `isMatch`'s on a store of its own.
    const row_dfas = try a.alloc(?Look.Scanner, search.rows.len);
    @memset(row_dfas, null);
    errdefer {
        for (row_dfas) |*r| if (r.*) |*sc| sc.combined.deinit(gpa);
        gpa.free(row_dfas);
    }
    const share = lazy_bytes.divTrunc(search.rows.len + 1) catch aegis.assert.never("one more than the rows is no zero");
    for (search.rows, row_dfas, 0..) |r, *out, i| {
        var combined = try lazy.combine(a, &r.nfa, &search, @intCast(i), r.scan);
        errdefer combined.deinit(gpa);
        out.* = .{ .combined = combined, .dfa = scannerDfa(&combined, share.raw(), r.scan) };
    }
    var match_combined = try lazy.combine(a, &match_nfa, &match, null, scan);
    errdefer match_combined.deinit(gpa);
    const match_dfa: Look.Scanner = .{ .combined = match_combined, .dfa = scannerDfa(&match_combined, lazy_bytes.raw(), scan) };
    const look: Look = .{
        .search = search,
        .stream = streamed,
        .match = match,
        .match_nfa = match_nfa,
        .match_scan = scan,
        .limit = options.limits.oracle.raw(),
        .bodies = bodies,
        .stream_combined = stream_combined,
        .stream_dfa = stream_dfa,
        .search_combined = search_combined,
        .search_dfa = search_dfa,
        .row_dfas = row_dfas,
        .match_dfa = match_dfa,
    };
    var re: Regex = .{ .gpa = gpa, .nfa = nfa, .dfa = null, .reverse = null, .strategy = .pikevm, .backtracker = null, .onepass = null, .prefilter = null, .suffix = null, .inner = null, .look = look, .matching = options.matching, .dialect = options.syntax.dialect, .id = identity.take() };
    if (aegis.units.Bytes(usize).fromRaw(re.cacheBytesChecked() orelse std.math.maxInt(usize)).compare(options.limits.cache) == .gt) {
        if (options.diagnostics) |d| d.* = .{ .span = whole, .reason = .cache_too_large };
        return error.TooLarge;
    }
    return re;
}

/// A scan of every accept as a lazy DFA: forward of the all kind, or reversed.
fn scannerDfa(combined: *const lazy.Combined, capacity: usize, scan: oracle.Scan) ?lazy.Dfa {
    if (combined.too_many_columns) return null;
    return switch (scan) {
        .forward => lazy.buildLook(&combined.nfa, capacity, .forward, .all, combined.info()),
        .backward => lazy.buildLook(&combined.nfa, capacity, .reverse, .leftmost_first, combined.info()),
    };
}

/// Each positive lookaround holding groups, by number: its body's automaton with its groups,
/// read its way, and the slots its groups take (`Look.Body`).
fn bodiesOf(charged: *Charged, hir: *const Hir, options: Options, whole: Ast.Span) CompileError![]?Look.Body {
    const gpa = charged.child;
    const bodies = try charged.allocator().alloc(?Look.Body, hir.lookarounds);
    @memset(bodies, null);
    errdefer {
        for (bodies) |*b| if (b.*) |*body| body.nfa.deinit(gpa);
        gpa.free(bodies);
    }
    for (hir.nodes) |node| switch (node) {
        .lookaround => |la| {
            if (la.negated) continue;
            const range = hir.property(la.sub).groups orelse continue;
            var body = hir.*;
            body.root = la.sub;
            const scan: oracle.Scan = if (la.kind == .ahead) .forward else .backward;
            const nfa = try compile_mod.compileWithin(charged, &body, .{
                .limits = options.limits,
                .utf8 = options.syntax.utf8,
                .span = whole,
                .ecma = options.syntax.dialect == .ecmascript,
                .lookaround = true,
                .body = true,
                .backward = scan == .backward,
            }, options.diagnostics);
            bodies[la.index] = .{ .nfa = nfa, .scan = scan, .slot = range[0] * 2, .groups = range };
        },
        else => {},
    };
    return bodies;
}

/// The split of `hir`'s top concatenation P·X at the first child after the first whose
/// matches start with literals a prefilter finds, with P's reverse automaton and its lazy DFA,
/// where hir/inner.zig proves the split may lead; null otherwise.
fn innerOf(gpa: Allocator, arena: Allocator, extraction: *Charged, hir: *const Hir, options: Options, whole: Ast.Span) Allocator.Error!?Inner {
    const kids = inner_mod.topConcat(hir) orelse return null;
    for (1..kids.len) |at| {
        const view = inner_mod.rootedAt(hir, kids[at]);
        var seq = try (literals_mod.Extractor{}).extractWithin(extraction, &view);
        const lits = seq.literals() orelse continue;
        // Prefixes of X's first part only: the literals start a match of X, not end one.
        if (seq.list) |*list| for (list.items) |*lit| {
            lit.exact = false;
        };
        var p = try prefilter_mod.choose(gpa, &seq, options.limits.prefilter.raw()) orelse continue;
        errdefer p.deinit(gpa);
        if (!try inner_mod.leads(arena, hir, kids, at, lits)) {
            p.deinit(gpa);
            return null;
        }
        const prefix = try inner_mod.prefix(arena, hir, kids, at);
        var nfa = compile_mod.compile(gpa, &prefix, .{
            .limits = options.limits,
            .utf8 = options.syntax.utf8,
            .span = whole,
            .ecma = options.syntax.dialect == .ecmascript,
            .reverse = true,
        }, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => {
                p.deinit(gpa);
                return null;
            },
            error.Unsupported => aegis.assert.never("what compiles forward compiles reversed"),
        };
        const dfa = lazy.build(&nfa, options.limits.lazy_dfa.raw(), .reverse, .leftmost_first) orelse {
            nfa.deinit(gpa);
            p.deinit(gpa);
            return null;
        };
        return .{ .prefilter = p, .nfa = nfa, .dfa = dfa };
    }
    return null;
}

/// The literal every match of `hir` ends with, its longest such, with its prefilter, where
/// hir/suffix.zig proves it may lead the search; null otherwise.
fn suffixOf(gpa: Allocator, arena: Allocator, extraction: *Charged, hir: *const Hir, limit: usize) Allocator.Error!?Suffix {
    const seq = try (literals_mod.Extractor{ .kind = .suffix }).extractWithin(extraction, hir);
    const lits = seq.literals() orelse return null;
    if (lits.len == 0) return null;
    var common = lits[0].bytes;
    for (lits[1..]) |lit| {
        var n: usize = 0;
        while (n < common.len and n < lit.bytes.len and common[common.len - 1 - n] == lit.bytes[lit.bytes.len - 1 - n]) n += 1;
        common = common[common.len - n ..];
    }
    if (common.len == 0 or common.len > prefilter_mod.max_literal) return null;
    if (!try suffix_mod.leads(arena, hir, common)) return null;
    const one = try literals_mod.Seq.singleton(arena, .{ .bytes = common, .exact = false });
    const p = try prefilter_mod.choose(gpa, &one, limit) orelse return null;
    return .{ .prefilter = p, .len = common.len };
}

/// Whether the prefilter chosen from `prefixes` finds each match whole: the pattern asserts
/// nothing, and its matches are one exact literal the prefilter keeps, or exact single bytes.
fn literalAlone(nfa: *const Nfa, prefixes: *const literals_mod.Seq) bool {
    if (nfa.looks.count() != 0) return false;
    const lits = prefixes.literals() orelse return false;
    for (lits) |lit| if (!lit.exact) return false;
    if (lits.len == 1) return lits[0].bytes.len <= prefilter_mod.max_literal;
    for (lits) |lit| if (lit.bytes.len != 1) return false;
    return true;
}

/// The reverse automaton and its lazy DFA, or null where the automaton passes `Limits.nfa` (a
/// UTF-8 class reversed is larger than forward) or the store cannot hold its fewest states: the
/// PikeVM then finds where a match starts.
fn compileReverse(gpa: Allocator, hir: *const Hir, options: Options, whole: Ast.Span) Allocator.Error!?Reverse {
    var nfa = compile_mod.compile(gpa, hir, .{
        .limits = options.limits,
        .utf8 = options.syntax.utf8,
        .span = whole,
        .ecma = options.syntax.dialect == .ecmascript,
        .reverse = true,
    }, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return null,
        error.Unsupported => aegis.assert.never("what compiles forward compiles reversed"),
    };
    const dfa = lazy.build(&nfa, options.limits.lazy_dfa.raw(), .reverse, .leftmost_first) orelse {
        nfa.deinit(gpa);
        return null;
    };
    return .{ .nfa = nfa, .dfa = dfa };
}

fn cacheBytesOf(nfa: *const Nfa, dfa: ?*const lazy.Dfa, reverse: ?*const lazy.Dfa, backtracker: ?backtrack.Sizes, inner: ?*const lazy.Dfa, longest: ?*const lazy.Dfa) ?usize {
    const pike = pikevm.sizes(nfa).bytes() orelse return null;
    const lazy_bytes = if (dfa) |d| d.bytes() else 0;
    const reverse_bytes = (if (reverse) |d| d.bytes() else 0) + (if (inner) |d| d.bytes() else 0);
    const back_bytes = if (backtracker) |b| b.bytes() else 0;
    const group_bytes = std.math.mul(usize, nfa.groups, @sizeOf(?Span)) catch return null;
    const longest_bytes = if (longest) |d| d.bytes() else 0;
    const dfas = std.math.add(usize, lazy_bytes, std.math.add(usize, reverse_bytes, longest_bytes) catch return null) catch return null;
    const engines_bytes = std.math.add(usize, pike, std.math.add(usize, dfas, back_bytes) catch return null) catch return null;
    return std.math.add(usize, engines_bytes, group_bytes) catch null;
}

/// The bytes this compiled pattern holds beyond itself, a `Cache` of it apart (`cacheBytes`): the
/// same for a pattern and its options whatever allocator it was compiled with.
pub fn patternBytes(re: *const Regex) usize {
    var held = re.nfa.memory();
    if (re.reverse) |*r| held += r.nfa.memory();
    if (re.onepass) |*d| held += d.bytes();
    if (re.prefilter) |*p| held += p.memory();
    if (re.suffix) |*s| held += s.prefilter.memory();
    if (re.inner) |*i| held += i.prefilter.memory() + i.nfa.memory();
    if (re.look) |*l| held += l.memory();
    return held;
}

/// The lazy DFA that finds where the longest match from a start ends: the stepping automaton's, where
/// the pattern gives its longest matches.
fn longestDfa(re: *const Regex) ?*const lazy.Dfa {
    if (re.matching != .leftmost_longest) return null;
    return if (re.stepper) |*d| d else null;
}

/// The bytes a `Cache` of this pattern allocates, every engine's and its groups': what
/// `Limits.cache` bounded.
pub fn cacheBytes(re: *const Regex) usize {
    return re.cacheBytesChecked().?;
}

fn cacheBytesChecked(re: *const Regex) ?usize {
    const engines_bytes = cacheBytesOf(&re.nfa, if (re.dfa) |*d| d else null, if (re.reverse) |*r| &r.dfa else null, re.backtracker, if (re.inner) |*i| &i.dfa else null, re.longestDfa()) orelse return null;
    const l = if (re.look) |*l| l else return engines_bytes;
    var stores = oracle.Cache.bytes(&l.search, null, l.searchCapacity()) + oracle.Cache.bytes(&l.stream, null, l.streamCapacity()) + oracle.Cache.bytes(&l.match, &l.match_nfa, l.matchCapacity());
    // The tables of the bodies' stores and of the row scans', each entry's own store below.
    stores += l.bodies.len * @sizeOf(?Cache.Body) + l.row_dfas.len * @sizeOf(?lazy.Cache);
    for (l.bodies) |b| if (b) |body| {
        stores = std.math.add(usize, stores, pikevm.sizes(&body.nfa).bytes() orelse return null) catch return null;
    };
    if (l.stream_dfa) |*d| stores = std.math.add(usize, stores, d.bytes()) catch return null;
    if (l.search_dfa) |*d| stores = std.math.add(usize, stores, d.bytes()) catch return null;
    for (l.row_dfas) |r| if (r) |sc| if (sc.dfa) |*d| {
        stores = std.math.add(usize, stores, d.bytes()) catch return null;
    };
    if (l.match_dfa) |sc| if (sc.dfa) |*d| {
        stores = std.math.add(usize, stores, d.bytes()) catch return null;
    };
    return std.math.add(usize, engines_bytes, stores) catch null;
}

/// The longest haystack `search` takes on this pattern, or null where it takes any: where the
/// pattern holds a lookaround that search stores rows for, what `Limits.oracle` holds, a haystack
/// of that length among them.
/// `is_match` is `isMatch` with the default options; given a span or an anchor it stores what
/// `find` does, so its limit is `find`'s.
pub fn longestHaystack(re: *const Regex, search: Search) ?usize {
    const l = if (re.look) |*l| l else return null;
    return switch (search) {
        .is_match => oracle.longestFor(&l.match, l.limit),
        .find, .captures => oracle.longestFor(&l.stream, l.limit),
        .find_all => oracle.longestFor(&l.search, l.limit),
    };
}

/// The engines the compiled pattern has. The PikeVM always; the lazy DFA unless its store
/// (`Limits.lazy_dfa`) cannot hold the fewest states a search needs, or `Syntax.line_terminator` is a
/// byte its assertions tell apart otherwise (a word byte beside `\b`); the reverse lazy DFA with
/// it, unless its automaton passes `Limits.nfa` or its store is as short; the bounded
/// backtracker unless `Limits.backtrack` holds no position; the one-pass DFA where the pattern
/// is one-pass and its table fits `Limits.onepass`; a prefilter where the pattern's literals
/// give one.
pub const Engines = struct {
    pikevm: bool = true,
    lazy_dfa: bool,
    reverse_dfa: bool,
    backtrack: bool,
    onepass: bool,
    prefilter: bool,
};

/// The stepping automaton over the pattern (Automaton.zig); null where it has no lazy DFA, or one
/// with quit bytes (a Unicode word boundary). `re` stays where it is while the automaton is used.
pub fn automaton(re: *const Regex) ?Automaton {
    return Automaton.of(&re.nfa, if (re.stepper) |*d| d else return null, re.id);
}

pub fn engines(re: *const Regex) Engines {
    return .{ .lazy_dfa = re.dfa != null, .reverse_dfa = re.reverse != null, .backtrack = re.backtracker != null, .onepass = re.onepass != null, .prefilter = re.prefilter != null };
}

pub fn deinit(re: *Regex) void {
    re.nfa.deinit(re.gpa);
    if (re.reverse) |*r| r.nfa.deinit(re.gpa);
    if (re.onepass) |*d| d.deinit(re.gpa);
    if (re.prefilter) |*p| p.deinit(re.gpa);
    if (re.suffix) |*s| s.prefilter.deinit(re.gpa);
    if (re.inner) |*i| i.deinit(re.gpa);
    if (re.look) |*l| l.deinit(re.gpa);
    re.* = undefined;
}

/// What one task's searches of this pattern need, allocated once. It serves the `Regex` it was
/// made for, checked in every build, and one iteration at a time: a search begun on it ends every
/// `Matches` and `Splits` begun before.
pub const Cache = struct {
    /// Private: the allocator `cache` took, which `deinit` frees with.
    gpa: Allocator,
    /// The pattern it was made for, by its identity.
    regex: u64,
    pike: pikevm.Cache,
    /// The last match's groups, where a search asked for them.
    groups: []?Span,
    /// Raised by every search: an iteration takes its own at its first step and holds the cache
    /// to it at each one after, since another search replaces the rows and the groups it reads.
    generation: u64 = 0,
    lazy: ?lazy.Cache,
    reverse: ?lazy.Cache,
    back: ?backtrack.Cache,
    /// P's reverse lazy DFA's store, for `Strategy.reverse_inner`.
    inner: ?lazy.Cache,
    /// `longestDfa`'s store.
    longest: ?lazy.Cache = null,
    /// Lookaround's stores: the rows `find`, `captures` and `findAll` read, and `isMatch`'s.
    look_search: ?oracle.Cache = null,
    look_stream: ?oracle.Cache = null,
    look_match: ?oracle.Cache = null,
    /// For each lookaround body whose groups are rebuilt, by number, what rebuilds them.
    look_bodies: []?Body = &.{},
    /// The lazy DFAs' stores for a pattern with lookaround: one search's, and every match's.
    look_stream_lazy: ?lazy.Cache = null,
    look_search_lazy: ?lazy.Cache = null,
    /// Which plan the rows were last built for: one search, or every match in turn.
    look_searches: enum { one, all } = .one,
    /// The row scans' and `isMatch`'s lazy DFA stores, where they have DFAs.
    look_row_lazy: []?lazy.Cache = &.{},
    look_match_lazy: ?lazy.Cache = null,
    /// How the last rows were built: each stored row's scan on its lazy DFA, on the NFA after the
    /// DFA quit or gave up, or on the NFA where it has none.
    rows_lazy_dfa: usize = 0,
    rows_fell_back: usize = 0,
    rows_nfa: usize = 0,
    /// How the last search was answered, for the tests that count each engine's work.
    last: Path = .pikevm,
    /// Whether the last search's strategy (a reverse suffix, a reverse inner or a reverse
    /// anchored search) quit or gave up, and the search went on as `core`.
    strategy_fell_back: bool = false,
    last_start: Start = .pikevm,
    /// The bytes the last search under `Strategy.literal` gave the prefilter to read: the span,
    /// or anchored the literal's length.
    literal_window: usize = 0,
    /// Which engine wrote the last `find`'s or `captures`' slots, where one was asked.
    last_slots: Slots = .pikevm,

    pub const Body = struct {
        pike: pikevm.Cache,
        /// Whether a replacement's template names a group of the body's (`wantBodies`): the others
        /// are not rebuilt for it.
        wanted: bool = false,
    };

    pub const Path = enum {
        /// The PikeVM alone: no lazy DFA.
        pikevm,
        /// The lazy DFA, and the PikeVM over the span cut at the match's end where a start or
        /// captures were asked.
        lazy_dfa,
        /// The lazy DFA quit or gave up, and the PikeVM searched the span from its start.
        lazy_dfa_fell_back,
        /// `Strategy.reverse_anchored`: the reverse lazy DFA from the end, and nothing forward
        /// (and the PikeVM over the match where captures were asked). Where it quits or gives
        /// up, the search goes on as `core`, and says so in its own path.
        reverse_anchored,
        /// `Strategy.literal`: the prefilter alone.
        literal,
        /// `Strategy.reverse_suffix`: the suffix's prefilter, the reverse lazy DFA from an
        /// occurrence, and the lazy DFA anchored at the start it found.
        reverse_suffix,
        /// `Strategy.reverse_inner`: the inner literals' prefilter, P's reverse lazy DFA from
        /// an occurrence, and the lazy DFA anchored at the start it found.
        reverse_inner,
        /// `SearchOptions.anchored` of `both`: the PikeVM over the span, a match counted only at
        /// its end.
        whole,
        /// A pattern with lookaround: the PikeVM over the main automaton, its `check` states
        /// answered by the rows stored before it read a byte.
        lookaround_pikevm,
        /// A pattern with lookaround, `isMatch`: one scan of the main expression with the
        /// lookarounds it queries streamed beside it.
        lookaround_scan,
        /// A pattern with lookaround: the lazy DFA, its streams folded into its states and its
        /// stored rows read as columns, then the PikeVM over the span cut at the match's end.
        lookaround_lazy_dfa,
        /// That lazy DFA quit or gave up, and the PikeVM searched the span.
        lookaround_lazy_dfa_fell_back,
        /// A pattern with lookaround reading more than four stored rows: the PikeVM alone.
        pikevm_columns,
        /// A pattern with lookaround, `isMatch`: that scan on its lazy DFA, its lanes folded in.
        lookaround_scan_lazy_dfa,
        /// That lazy DFA quit or gave up, and the NFA's lanes scanned.
        lookaround_scan_fell_back,
    };

    /// How the last `find` or `captures` found where its match starts.
    pub const Start = enum {
        /// The PikeVM, over the span cut at the match's end.
        pikevm,
        /// The reverse lazy DFA, read back from the match's end.
        reverse_dfa,
        /// The reverse lazy DFA quit or gave up, and the PikeVM found it.
        reverse_dfa_fell_back,
        /// The prefilter, which found the match whole.
        prefilter,
    };

    pub const Slots = enum {
        /// The PikeVM: no backtracker, or a span longer than its bits hold.
        pikevm,
        /// The bounded backtracker.
        backtrack,
        /// The backtracker's stack filled, and the PikeVM searched.
        backtrack_fell_back,
        /// The one-pass DFA, over the match the lazy DFAs found.
        onepass,
    };

    pub fn deinit(c: *Cache) void {
        const gpa = c.gpa;
        c.pike.deinit(gpa);
        gpa.free(c.groups);
        if (c.lazy) |*l| l.deinit(gpa);
        if (c.reverse) |*r| r.deinit(gpa);
        if (c.back) |*b| b.deinit(gpa);
        if (c.inner) |*i| i.deinit(gpa);
        if (c.longest) |*l| l.deinit(gpa);
        if (c.look_search) |*l| l.deinit(gpa);
        if (c.look_stream) |*l| l.deinit(gpa);
        if (c.look_match) |*l| l.deinit(gpa);
        for (c.look_bodies) |*b| if (b.*) |*body| body.pike.deinit(gpa);
        if (c.look_bodies.len > 0) gpa.free(c.look_bodies);
        if (c.look_stream_lazy) |*l| l.deinit(gpa);
        if (c.look_search_lazy) |*l| l.deinit(gpa);
        for (c.look_row_lazy) |*r| if (r.*) |*lc| lc.deinit(gpa);
        if (c.look_row_lazy.len > 0) gpa.free(c.look_row_lazy);
        if (c.look_match_lazy) |*l| l.deinit(gpa);
    }

    /// The iteration that began at `generation` is still the cache's last search.
    fn serves(c: *const Cache, generation: u64) void {
        aegis.assert.invariant(c.generation == generation, "a cache serves one iteration at a time");
    }
};

pub fn cache(re: *const Regex, gpa: Allocator) Allocator.Error!Cache {
    var pike: pikevm.Cache = try .init(gpa, &re.nfa);
    errdefer pike.deinit(gpa);
    const groups = try gpa.alloc(?Span, re.nfa.groups);
    errdefer gpa.free(groups);
    @memset(groups, null);
    var forward: ?lazy.Cache = if (re.dfa) |*d| try lazy.Cache.init(gpa, d) else null;
    errdefer if (forward) |*f| f.deinit(gpa);
    var reverse: ?lazy.Cache = if (re.reverse) |*r| try lazy.Cache.init(gpa, &r.dfa) else null;
    errdefer if (reverse) |*r| r.deinit(gpa);
    var back: ?backtrack.Cache = if (re.backtracker) |b| try backtrack.Cache.init(gpa, b) else null;
    errdefer if (back) |*b| b.deinit(gpa);
    var inner: ?lazy.Cache = if (re.inner) |*i| try lazy.Cache.init(gpa, &i.dfa) else null;
    errdefer if (inner) |*i| i.deinit(gpa);
    var longest: ?lazy.Cache = if (re.longestDfa()) |d| try lazy.Cache.init(gpa, d) else null;
    errdefer if (longest) |*l| l.deinit(gpa);
    var look_search: ?oracle.Cache = if (re.look) |*l| try .init(gpa, &l.search, null, l.searchCapacity()) else null;
    errdefer if (look_search) |*l| l.deinit(gpa);
    var look_stream: ?oracle.Cache = if (re.look) |*l| try .init(gpa, &l.stream, null, l.streamCapacity()) else null;
    errdefer if (look_stream) |*l| l.deinit(gpa);
    var look_match: ?oracle.Cache = if (re.look) |*l| try .init(gpa, &l.match, &l.match_nfa, l.matchCapacity()) else null;
    errdefer if (look_match) |*l| l.deinit(gpa);
    var look_bodies: []?Cache.Body = &.{};
    if (re.look) |*l| {
        look_bodies = try gpa.alloc(?Cache.Body, l.bodies.len);
        @memset(look_bodies, null);
        errdefer {
            for (look_bodies) |*b| if (b.*) |*body| body.pike.deinit(gpa);
            gpa.free(look_bodies);
        }
        for (l.bodies, look_bodies) |b, *out| if (b) |body| {
            // Made first: an optional written in place is set before what fills it can fail.
            const store: pikevm.Cache = try .init(gpa, &body.nfa);
            out.* = .{ .pike = store };
        };
    }
    errdefer {
        for (look_bodies) |*b| if (b.*) |*body| body.pike.deinit(gpa);
        if (look_bodies.len > 0) gpa.free(look_bodies);
    }
    var look_stream_lazy: ?lazy.Cache = if (re.look) |*l| (if (l.stream_dfa) |*d| try lazy.Cache.init(gpa, d) else null) else null;
    errdefer if (look_stream_lazy) |*l| l.deinit(gpa);
    var look_search_lazy: ?lazy.Cache = if (re.look) |*l| (if (l.search_dfa) |*d| try lazy.Cache.init(gpa, d) else null) else null;
    errdefer if (look_search_lazy) |*l| l.deinit(gpa);
    var look_row_lazy: []?lazy.Cache = &.{};
    if (re.look) |*l| {
        look_row_lazy = try gpa.alloc(?lazy.Cache, l.row_dfas.len);
        @memset(look_row_lazy, null);
        errdefer {
            for (look_row_lazy) |*r| if (r.*) |*lc| lc.deinit(gpa);
            gpa.free(look_row_lazy);
        }
        for (l.row_dfas, look_row_lazy) |r, *out| if (r) |sc| if (sc.dfa) |*d| {
            out.* = try lazy.Cache.init(gpa, d);
        };
    }
    errdefer {
        for (look_row_lazy) |*r| if (r.*) |*lc| lc.deinit(gpa);
        if (look_row_lazy.len > 0) gpa.free(look_row_lazy);
    }
    const look_match_lazy: ?lazy.Cache = if (re.look) |*l| (if (l.match_dfa) |*sc| (if (sc.dfa) |*d| try lazy.Cache.init(gpa, d) else null) else null) else null;
    return .{
        .gpa = gpa,
        .regex = re.id,
        .pike = pike,
        .groups = groups,
        .lazy = forward,
        .reverse = reverse,
        .back = back,
        .inner = inner,
        .longest = longest,
        .look_search = look_search,
        .look_stream = look_stream,
        .look_match = look_match,
        .look_bodies = look_bodies,
        .look_stream_lazy = look_stream_lazy,
        .look_search_lazy = look_search_lazy,
        .look_row_lazy = look_row_lazy,
        .look_match_lazy = look_match_lazy,
    };
}

fn checkCache(re: *const Regex, c: *const Cache) void {
    aegis.assert.invariant(c.regex == re.id, "a cache searches the pattern it was made for");
}

/// What the PikeVM searches: the input cut at the match's end where the lazy DFA found one, null
/// where it found none, and the input whole where there is no lazy DFA or it quit or gave up.
/// Cut there, the PikeVM's leftmost-first match is the same: no match starts earlier, and the
/// preferred one from its start ends at the cut; assertions still see the whole haystack. The
/// cut starts where the lazy DFA's last search began: past the span's start where an empty
/// match there split a code point.
fn narrowed(re: *const Regex, c: *Cache, input: Input) ?Input {
    const d = if (re.dfa) |*d| d else {
        c.last = .pikevm;
        return input;
    };
    var from: usize = undefined;
    const found = lazy.searchFrom(&re.nfa, d, &c.lazy.?, input, &from, if (re.prefilter) |*p| p else null, null) catch {
        c.last = .lazy_dfa_fell_back;
        return input;
    };
    c.last = .lazy_dfa;
    const end = found orelse return null;
    var cut = input;
    cut.span = .{ .start = from, .end = end };
    return cut;
}

/// Capture groups, the whole match (group 0) among them.
pub fn captureCount(re: *const Regex) u32 {
    return re.nfa.groups;
}

/// The number of the group named `name`: the first of them where ECMAScript gives several
/// alternatives one of that name each (`(?<y>a)|(?<y>b)`), of which a match sets at most one.
pub fn captureIndex(re: *const Regex, name: []const u8) ?u32 {
    return re.nfa.groupNamed(name);
}

/// The name of group `group`, or null where it has none: every group's in turn from 0, the whole
/// match, to `captureCount()` gives the pattern's names. It lives as long as the `Regex`. A number
/// past the groups has no name.
pub fn captureName(re: *const Regex, group: u32) ?[]const u8 {
    return re.nfa.nameOf(group);
}

/// Where the leftmost-first match in `input` is: nowhere, the span itself where the lazy DFAs
/// found both ends, or a span the PikeVM must search for it.
const Located = union(enum) {
    none,
    span: Span,
    search: Input,
};

fn locate(re: *const Regex, c: *Cache, input: Input) Located {
    c.pike.visited = 0;
    if (c.lazy) |*l| l.visited = 0;
    if (c.reverse) |*r| r.visited = 0;
    if (c.longest) |*l| l.visited = 0;
    if (c.back) |*b| b.explored = 0;
    c.last_start = .pikevm;
    c.strategy_fell_back = false;
    if (re.look) |*l| return re.locateLook(l, c, input);
    if (input.whole) {
        c.last = .whole;
        return .{ .search = input };
    }
    if (re.strategy == .literal) {
        const p = &re.prefilter.?;
        c.last = .literal;
        c.last_start = .prefilter;
        const len = p.exactLen().?;
        // Anchored, only the literal's own length is read: found in it, the literal is at its start.
        const end = if (input.anchored) input.span.start + @min(len, input.span.end - input.span.start) else input.span.end;
        c.literal_window = end - input.span.start;
        const at = p.find(input.haystack, input.span.start, end) orelse return .none;
        return .{ .span = .{ .start = at, .end = at + len } };
    }
    if (re.strategy == .reverse_suffix and !input.anchored) {
        if (re.reverseSuffix(c, input)) |found| {
            c.last = .reverse_suffix;
            c.last_start = .reverse_dfa;
            return if (found) |span| .{ .span = span } else .none;
        } else |_| {
            c.strategy_fell_back = true;
        }
    }
    if (re.strategy == .reverse_inner and !input.anchored) {
        if (re.reverseInner(c, input)) |found| {
            c.last = .reverse_inner;
            c.last_start = .reverse_dfa;
            return if (found) |span| .{ .span = span } else .none;
        } else |_| {
            c.strategy_fell_back = true;
        }
    }
    if (re.strategy == .reverse_anchored) {
        const r = &re.reverse.?;
        if (strategy_mod.reverseAnchored(&r.nfa, &r.dfa, &c.reverse.?, input)) |found| {
            c.last = .reverse_anchored;
            c.last_start = .reverse_dfa;
            return if (found) |span| .{ .span = span } else .none;
        } else |_| {
            c.strategy_fell_back = true;
        }
    }
    const cut = re.narrowed(c, input) orelse return .none;
    if (c.last == .lazy_dfa) if (re.reverse) |*r| {
        // The match the lazy DFA found ends at the cut and starts in it: the reverse lazy DFA
        // finds that start, the earliest of any match ending there.
        if (lazy.searchReverse(&r.nfa, &r.dfa, &c.reverse.?, cut)) |start| {
            c.last_start = .reverse_dfa;
            return .{ .span = .{ .start = start orelse aegis.assert.never("a match ending at the cut starts in it"), .end = cut.span.end } };
        } else |_| c.last_start = .reverse_dfa_fell_back;
    };
    return .{ .search = cut };
}

/// `Strategy.reverse_suffix`'s search: occurrence by occurrence, read back from its end; at
/// the first with a match ending there, the leftmost-first match from where the earliest
/// starts (hir/suffix.zig says why it is the leftmost-first match).
fn reverseSuffix(re: *const Regex, c: *Cache, input: Input) (lazy.LimitedError)!?Span {
    const s = &re.suffix.?;
    const r = &re.reverse.?;
    var from = input.span.start;
    var min_start = input.span.start;
    while (true) {
        const at = s.prefilter.find(input.haystack, from, input.span.end) orelse return null;
        const end = at + s.len;
        var back = input;
        back.span = .{ .start = input.span.start, .end = end };
        if (try lazy.searchReverseLimited(&r.nfa, &r.dfa, &c.reverse.?, back, min_start)) |start| {
            var ahead = input;
            ahead.span = .{ .start = start, .end = input.span.end };
            ahead.anchored = true;
            const last = try lazy.search(&re.nfa, &re.dfa.?, &c.lazy.?, ahead);
            return .{ .start = start, .end = last orelse aegis.assert.never("a match read back from the suffix is found forward") };
        }
        from = at + 1;
        min_start = end;
    }
}

/// `Strategy.reverse_inner`'s search: occurrence by occurrence, read back with P's reverse
/// automaton to where P's earliest match ending there starts, and search forward from there;
/// the first confirmed is the leftmost-first match (hir/inner.zig says why). No byte is read
/// back twice (each reverse scan stops at the occurrence before) nor forward twice (an
/// occurrence before where the last forward scan stopped is `error.Quadratic`). The loop's
/// structure, with its two limits, follows regex-automata 0.4.18's meta/strategy.rs
/// `ReverseInner::try_search_full` (MIT OR Apache-2.0; LICENSES/regex-MIT.txt).
fn reverseInner(re: *const Regex, c: *Cache, input: Input) lazy.LimitedError!?Span {
    const i = &re.inner.?;
    var from = input.span.start;
    var back_limit = input.span.start;
    var ahead_limit = input.span.start;
    while (true) {
        const at = i.prefilter.find(input.haystack, from, input.span.end) orelse return null;
        if (at < ahead_limit) return error.Quadratic;
        var back = input;
        back.span = .{ .start = input.span.start, .end = at };
        if (try lazy.searchReverseLimited(&i.nfa, &i.dfa, &c.inner.?, back, back_limit)) |start| {
            var ahead = input;
            ahead.span = .{ .start = start, .end = input.span.end };
            ahead.anchored = true;
            if (try lazy.search(&re.nfa, &re.dfa.?, &c.lazy.?, ahead)) |end| return .{ .start = start, .end = end };
            ahead_limit = c.lazy.?.stopped;
        }
        from = at + 1;
        back_limit = at;
    }
}

/// Why a search is refused: `error.HaystackTooLong`, only where the compiled pattern holds a
/// lookaround it stores rows for in that kind of search and the haystack passes `Limits.oracle`
/// (`longestHaystack` says the limit up front), before a byte is read. Never otherwise.
pub const SearchError = error{HaystackTooLong};

/// The kinds of search, which may store different rows.
pub const Search = enum { is_match, find, captures, find_all };

/// Whether some match is where `options` look in `haystack`. `error.HaystackTooLong` only as
/// `SearchError` says, never otherwise.
pub fn isMatch(re: *const Regex, c: *Cache, haystack: []const u8, options: SearchOptions) SearchError!bool {
    re.checkCache(c);
    var input: Input = .from(haystack, options);
    c.generation += 1;
    if (re.look) |*l| {
        // That scan reads the whole haystack for a match anywhere; a span or an anchor is `find`'s.
        if (options.span == null and options.anchored == .no) return re.isMatchLook(l, c, haystack);
        try re.rows(c, haystack, .one);
        return re.preferredSpan(c, input) != null;
    }
    // The lazy DFA's leftmost-first match may stop short of the span's end where another covers it.
    if (input.whole) return re.preferredSpan(c, input) != null;
    if (re.strategy == .reverse_anchored or re.strategy == .literal or re.strategy == .reverse_suffix or re.strategy == .reverse_inner) return re.preferredSpan(c, input) != null;
    input.earliest = true;
    c.pike.visited = 0;
    const cut = re.narrowed(c, input) orelse return false;
    if (c.last == .lazy_dfa) return true;
    return pikevm.search(&re.nfa, &c.pike, cut, &.{}) != null;
}

/// The least place where a match that `options` allow ends: read from the left, the haystack up to
/// there is the shortest that holds one, so it is where a match is first certain. `find`'s match may
/// start elsewhere and end later (`a+` on "aaa" is found whole, and ends first at 1). Null where
/// nothing matches. `error.HaystackTooLong` only as `SearchError` says, where `find` gives it.
pub fn earliestEnd(re: *const Regex, c: *Cache, haystack: []const u8, options: SearchOptions) SearchError!?usize {
    re.checkCache(c);
    var input: Input = .from(haystack, options);
    c.generation += 1;
    try re.rows(c, haystack, .one);
    // Every match ends at one place, or is a literal: the leftmost one ends first.
    if (input.whole or re.strategy == .reverse_anchored or re.strategy == .literal) {
        return if (re.preferredSpan(c, input)) |span| span.end else null;
    }
    input.earliest = true;
    // An empty match inside a code point is none, and the lazy DFA has let go of the threads that
    // start after it when it finds that out: one of those may end first. The PikeVM keeps them.
    const splits = re.nfa.utf8 and re.nfa.empty_ok;
    if (!splits) {
        if (re.look) |*l| switch (re.locateLook(l, c, input)) {
            .none => return null,
            .span => |span| return span.end,
            .search => |cut| if (c.last == .lookaround_lazy_dfa) return cut.span.end,
        } else {
            const cut = re.narrowed(c, input) orelse return null;
            if (c.last == .lazy_dfa) return cut.span.end;
        }
    } else c.last = if (re.look != null) .lookaround_pikevm else .pikevm;
    return pikevm.search(&re.nfa, &c.pike, input, &.{});
}

/// The leftmost match where `options` look in `haystack`, of those that start there the one
/// `Options.matching` says: the preferred one, unless it asks the longest. `error.HaystackTooLong` only as
/// `SearchError` says, never otherwise.
pub fn find(re: *const Regex, c: *Cache, haystack: []const u8, options: SearchOptions) SearchError!?Span {
    re.checkCache(c);
    const input: Input = .from(haystack, options);
    c.generation += 1;
    try re.rows(c, haystack, .one);
    return re.findSpan(c, input);
}

/// Which lookarounds' groups a search rebuilds: every one the match took, or of those only the
/// ones a replacement's template names (`Cache.Body.wanted`).
const Rebuilt = enum { all, wanted };

/// The groups inside positive lookarounds (docs/design.md, Lookaround; PLDI 2024 §4.3.3): for each
/// that the match took, from the last position it took it at (its slot), one anchored run of its
/// body, read its way, whose preferred match is ECMA-262's first success, its groups copied in.
/// Only that last taking can define them: each earlier one lay in an earlier iteration of an
/// enclosing quantifier, whose next iteration cleared them (Capture Reset). Lookarounds come in
/// preorder, so an outer one's run sets the slot of each inner one it took before that one is
/// reached; each runs at most once, so the work is O(|r|·n). With `which` `.wanted`, the groups of
/// the lookarounds not marked in the cache are left unset instead: a run may read to the
/// haystack's end, so one that nobody asked for would make every match cost the haystack.
fn rebuild(re: *const Regex, c: *Cache, haystack: []const u8, slots: []?usize, which: Rebuilt) void {
    const l = &re.look.?;
    for (l.bodies, c.look_bodies) |maybe, *cache_slot| {
        const body = maybe orelse continue;
        const at = slots[body.slot] orelse continue;
        const lo = body.groups[0] * 2;
        const hi = body.groups[1] * 2 + 2;
        if (which == .wanted and !cache_slot.*.?.wanted) {
            // Its first group's slot holds where the match took it, not a group.
            @memset(slots[lo..hi], null);
            continue;
        }
        const bc = &cache_slot.*.?.pike;
        // A body reads only the rows of the lookarounds inside it, which every plan stores.
        bc.rows = c.pike.rows;
        bc.rows.?.streams = false;
        const scratch = bc.slots;
        @memset(scratch, null);
        const ended = switch (body.scan) {
            .forward => pikevm.search(&body.nfa, bc, .{ .haystack = haystack, .span = .{ .start = at, .end = haystack.len }, .anchored = true }, scratch),
            .backward => pikevm.searchBackward(&body.nfa, bc, .{ .haystack = haystack, .span = .{ .start = 0, .end = at } }, scratch),
        };
        aegis.assert.invariant(ended != null, "a lookaround the match took holds where it took it");
        @memcpy(slots[lo..hi], scratch[lo..hi]);
    }
}

/// A pattern with lookaround: where its lazy DFA, columns and lanes and all, finds the match's
/// end, the PikeVM searches the span cut there; where it quits or gives up, or the pattern has
/// none, the PikeVM searches the span.
fn locateLook(re: *const Regex, l: *const Look, c: *Cache, input: Input) Located {
    _ = re;
    const one = c.look_searches == .one;
    const combined = if (one) &l.stream_combined else &l.search_combined;
    const dfa = if (one) &l.stream_dfa else &l.search_dfa;
    const d = if (dfa.*) |*d| d else {
        c.last = if (combined.too_many_columns) .pikevm_columns else .lookaround_pikevm;
        return .{ .search = input };
    };
    // A whole search counts only a match at the span's end, which leftmost-first may pass over.
    if (input.whole) {
        c.last = .lookaround_pikevm;
        return .{ .search = input };
    }
    const lc = if (one) &c.look_stream_lazy.? else &c.look_search_lazy.?;
    const rows_of = c.pike.rows.?;
    var from: usize = undefined;
    const found = lazy.searchFrom(&combined.nfa, d, lc, input, &from, null, .{ .plan = rows_of.plan, .cache = rows_of.cache }) catch {
        c.last = .lookaround_lazy_dfa_fell_back;
        return .{ .search = input };
    };
    c.last = .lookaround_lazy_dfa;
    const end = found orelse return .none;
    var cut = input;
    cut.span = .{ .start = from, .end = end };
    return .{ .search = cut };
}

/// Whether a pattern with lookaround matches in `haystack`: its stored rows built, then one scan
/// of the main expression with its lookarounds streamed beside it, on its lazy DFA where it has
/// one (the NFA's lanes where the DFA quits or gives up).
fn isMatchLook(re: *const Regex, l: *const Look, c: *Cache, haystack: []const u8) SearchError!bool {
    try fillRows(l, &l.match, &c.look_match.?, c, haystack);
    const splits = re.nfa.utf8 and re.nfa.empty_ok;
    if (l.match_dfa) |*sc| if (sc.dfa) |*d| {
        const Sink = struct {
            haystack: []const u8,
            splits: bool,
            pub fn accept(k: @This(), at: usize) bool {
                return oracle.counts(k.haystack, at, k.splits);
            }
        };
        const cols: lazy.Columns = .{ .plan = &l.match, .cache = &c.look_match.? };
        if (lazy.scanAll(&sc.combined.nfa, d, &c.look_match_lazy.?, haystack, cols, Sink{ .haystack = haystack, .splits = splits })) |stopped| {
            c.last = .lookaround_scan_lazy_dfa;
            return stopped;
        } else |_| {
            c.last = .lookaround_scan_fell_back;
            return oracle.scanMain(&l.match, &c.look_match.?, &l.match_nfa, l.match_scan, haystack, splits);
        }
    };
    c.last = .lookaround_scan;
    return oracle.scanMain(&l.match, &c.look_match.?, &l.match_nfa, l.match_scan, haystack, splits);
}

/// `plan`'s stored rows over `haystack`, innermost first: each on its row's lazy DFA where it
/// has one and the plan streams nothing in that row's scan (the DFA reads the rows inside it as
/// columns), else on the NFA's lanes, which also take over where the DFA quits or gives up.
fn fillRows(l: *const Look, plan: *const oracle.Plan, rows_cache: *oracle.Cache, c: *Cache, haystack: []const u8) SearchError!void {
    try oracle.prepare(plan, rows_cache, haystack);
    c.rows_lazy_dfa = 0;
    c.rows_fell_back = 0;
    c.rows_nfa = 0;
    const Sink = struct {
        rows: *oracle.Cache,
        slot: u32,
        pub fn accept(k: @This(), at: usize) bool {
            k.rows.mark(k.slot, at);
            return false;
        }
    };
    var row = plan.rows.len;
    while (row > 0) {
        row -= 1;
        const slot = plan.rows[row].slot orelse continue;
        dfa: {
            const sc = if (l.row_dfas[row]) |*sc| sc else break :dfa;
            const d = if (sc.dfa) |*d| d else break :dfa;
            var k = plan.rows.len;
            while (k > row + 1) {
                k -= 1;
                if (plan.streamedIn(@intCast(k), @intCast(row))) break :dfa;
            }
            const cols: lazy.Columns = .{ .plan = plan, .cache = rows_cache };
            if (lazy.scanAll(&sc.combined.nfa, d, &c.look_row_lazy[row].?, haystack, cols, Sink{ .rows = rows_cache, .slot = slot })) |_| {
                c.rows_lazy_dfa += 1;
                continue;
            } else |_| {
                c.rows_fell_back += 1;
                oracle.scanRow(plan, rows_cache, @intCast(row), haystack);
                continue;
            }
        }
        c.rows_nfa += 1;
        oracle.scanRow(plan, rows_cache, @intCast(row), haystack);
    }
}

/// Lookaround's stored rows over `haystack`, before a search of a pattern with lookaround reads
/// a byte; nothing to do for any other. One search streams the main expression's lookbehinds
/// beside the PikeVM; every match in turn stores them, since its searches restart along the
/// haystack.
fn rows(re: *const Regex, c: *Cache, haystack: []const u8, searches: enum { one, all }) SearchError!void {
    const l = if (re.look) |*l| l else return;
    c.look_searches = switch (searches) {
        .one => .one,
        .all => .all,
    };
    switch (searches) {
        .one => {
            try fillRows(l, &l.stream, &c.look_stream.?, c, haystack);
            c.pike.rows = .{ .plan = &l.stream, .cache = &c.look_stream.?, .streams = true };
        },
        .all => {
            try fillRows(l, &l.search, &c.look_search.?, c, haystack);
            c.pike.rows = .{ .plan = &l.search, .cache = &c.look_search.?, .streams = false };
        },
    }
}

fn findSpan(re: *const Regex, c: *Cache, input: Input) ?Span {
    const preferred = re.preferredSpan(c, input) orelse return null;
    if (!re.extends(input)) return preferred;
    return .{ .start = preferred.start, .end = re.longestEnd(c, input, preferred.start) };
}

/// Whether a search in `input` gives another match than the preferred one: not where the match covers
/// the span, nor where every match is one literal's length.
fn extends(re: *const Regex, input: Input) bool {
    return re.matching == .leftmost_longest and !input.whole and re.strategy != .literal;
}

/// Where the longest match in `input` that starts at `start` ends, `start` being where the leftmost
/// one does: the lazy DFA of the all kind reads from there until no thread is left, or the PikeVM
/// where there is none or it quits or gives up.
fn longestEnd(re: *const Regex, c: *Cache, input: Input, start: usize) usize {
    var ahead = input;
    ahead.span.start = start;
    ahead.anchored = true;
    if (re.longestDfa()) |d| {
        const swept: ?usize = if (lazy.search(&re.nfa, d, &c.longest.?, ahead)) |end|
            end orelse aegis.assert.never("a match starts where one was found")
        else |err| switch (err) {
            // The PikeVM below searches what a DFA quits on or gives up.
            error.Quit, error.GaveUp => null,
        };
        if (swept) |end| return end;
    }
    const visited = c.pike.visited;
    defer c.pike.visited += visited;
    var slots: [1]?usize = undefined;
    return pikevm.searchLongest(&re.nfa, &c.pike, ahead, &slots) orelse aegis.assert.never("a match starts where one was found");
}

/// The leftmost-first match in `input`.
fn preferredSpan(re: *const Regex, c: *Cache, input: Input) ?Span {
    var slots: [2]?usize = undefined;
    const cut = switch (re.locate(c, input)) {
        .none => return null,
        .span => |span| return span,
        .search => |cut| cut,
    };
    _ = re.slotted(c, cut, &slots) orelse return null;
    return .{ .start = slots[0].?, .end = slots[1].? };
}

/// The leftmost-first match in `input` with `slots` written, as the PikeVM's `search`: by the
/// bounded backtracker where the span fits its bits and its stack holds, else the PikeVM.
fn slotted(re: *const Regex, c: *Cache, input: Input, slots: []?usize) ?usize {
    c.last_slots = .pikevm;
    // The backtracker takes the first match it reaches; a whole search wants the first that ends
    // at the span's end.
    if (re.backtracker) |b| if (!input.whole and input.span.len() <= b.longest().?) {
        if (backtrack.search(&re.nfa, &c.back.?, input, slots)) |end| {
            c.last_slots = .backtrack;
            return end;
        } else |_| c.last_slots = .backtrack_fell_back;
    };
    return pikevm.search(&re.nfa, &c.pike, input, slots);
}

/// The groups of the match `find` gives where `options` look in `haystack`, `captureCount()` of them. They live in the cache until its next search or its `deinit`. Where the lazy DFAs
/// found the match, the one-pass DFA, the backtracker or the PikeVM searches it alone, anchored
/// at its start: the preferred match from there ends where they said, so its captures are the
/// leftmost-first match's. `error.HaystackTooLong` only as `SearchError` says, never otherwise.
pub fn captures(re: *const Regex, c: *Cache, haystack: []const u8, options: SearchOptions) SearchError!?Groups {
    re.checkCache(c);
    const input: Input = .from(haystack, options);
    c.generation += 1;
    try re.rows(c, haystack, .one);
    return re.capturesOf(c, input, .all);
}

fn capturesOf(re: *const Regex, c: *Cache, input: Input, which: Rebuilt) ?Groups {
    if (re.extends(input)) {
        // The preferred way to match all of the longest match.
        var only = input;
        only.span = re.findSpan(c, input) orelse return null;
        only.whole = true;
        aegis.assert.invariant(re.slotted(c, only, c.pike.slots) != null, "the longest match is found again");
        return re.groupsOf(c, input.haystack, which);
    }
    const slots = c.pike.slots;
    const located = re.locate(c, input);
    const cut = switch (located) {
        .none => return null,
        .span => |span| blk: {
            var only = input;
            only.span = span;
            only.anchored = true;
            break :blk only;
        },
        .search => |cut| cut,
    };
    const end = (if (located == .span) if (re.onepass) |*d| blk: {
        c.last_slots = .onepass;
        break :blk onepass_mod.search(d, cut, slots);
    } else re.slotted(c, cut, slots) else re.slotted(c, cut, slots)) orelse {
        aegis.assert.invariant(located != .span, "the match the lazy DFAs found is found again");
        return null;
    };
    if (located == .span) aegis.assert.invariant(end == located.span.end and slots[0].? == located.span.start, "the match found again is the one the lazy DFAs found");
    return re.groupsOf(c, input.haystack, which);
}

/// The groups the cache's slots say, in the cache.
fn groupsOf(re: *const Regex, c: *Cache, haystack: []const u8, which: Rebuilt) Groups {
    const slots = c.pike.slots;
    if (re.look != null) re.rebuild(c, haystack, slots, which);
    for (c.groups, 0..) |*span, g| {
        span.* = if (slots[2 * g]) |start| .{ .start = start, .end = slots[2 * g + 1].? } else null;
    }
    return c.groups;
}

/// Every match in turn, leftmost first and apart, as the pattern's dialect iterates: in Rust's,
/// regex's rule, an empty match right after the one before passed over; in ECMAScript's, a global
/// `exec`'s, where the search after an empty match starts one character on and after any other
/// at its end (so an empty match right after a match counts). Either way the search moves on.
/// Each search runs over the whole haystack from its start, so assertions see before it. With
/// `options.anchored` of `start`, each match starts where the one before ended, or past it where
/// that one was empty: one character on in ECMAScript, one byte in Rust, whose matches end there
/// if that is inside a code point. Of `both`, there is one match at most, the span's.
///
/// The cache serves one iteration at a time: once another search begins on it, taking the next
/// match is refused, in every build. A search inside the loop takes a cache of its own.
///
/// Each search is linear, and each starts where the last match ended, so the iteration is linear
/// where each search stops near its match: over many matches and near misses alike. It is not
/// where a preferred branch outlives the matches it does not take: in `\w+X|\w` over a run of
/// word bytes with no X, each match is one byte but `\w+X` keeps each search reading to the end
/// of the run, so the iteration is quadratic in the run (counted in the tests: twice the run,
/// four times the work). Leftmost-first matching is like this in every engine, regex's among
/// them. Nor is it, for the groups alone, where a lookaround that holds groups reads far past its
/// match: `nextCaptures` on `\d(?=(\d*))` reads the rest of the run of digits again at each digit,
/// to say where group 1 ends. `next` reads no groups, and `replace` only those it writes. A caller
/// iterating over haystacks it does not choose bounds them by span.
pub fn findAll(re: *const Regex, c: *Cache, haystack: []const u8, options: SearchOptions) Matches {
    re.checkCache(c);
    return .{ .re = re, .cache = c, .iteration = .{ .input = .from(haystack, options), .dialect = re.dialect, .utf8 = re.nfa.utf8 } };
}

pub const Matches = struct {
    re: *const Regex,
    cache: *Cache,
    iteration: Iteration,
    /// The cache's when lookaround's rows were built for the haystack: once, before the first
    /// match.
    generation: ?u64 = null,

    fn prepare(m: *Matches) SearchError!void {
        if (m.generation) |g| return m.cache.serves(g);
        m.cache.generation += 1;
        try m.re.rows(m.cache, m.iteration.input.haystack, .all);
        m.generation = m.cache.generation;
    }

    /// The next match. `error.HaystackTooLong` only as `SearchError` says, never otherwise.
    pub fn next(m: *Matches) SearchError!?Span {
        try m.prepare();
        while (m.iteration.next()) |input| {
            const found = m.re.findSpan(m.cache, input) orelse return null;
            if (m.iteration.take(found)) return found;
        }
        return null;
    }

    /// The groups of the next match, the one `next` finds. They live in the cache until the
    /// match after it is asked for, or another search. `error.HaystackTooLong` only as
    /// `SearchError` says, never otherwise.
    pub fn nextCaptures(m: *Matches) SearchError!?Groups {
        return m.nextGroups(.all);
    }

    fn nextGroups(m: *Matches, which: Rebuilt) SearchError!?Groups {
        try m.prepare();
        while (m.iteration.next()) |input| {
            const groups = m.re.capturesOf(m.cache, input, which) orelse return null;
            if (m.iteration.take(groups[0].?)) return groups;
        }
        return null;
    }
};

/// The matches where `options` look in `haystack`, overlapping: at each position where some match
/// ends, the longest that ends there, so one match at most for each position. `findAll` gives matches
/// apart, and passes over every one that begins inside another; these say every place a match ends, and
/// between them cover all the text any match does. `a+` on "aa" gives [0, 1] and [0, 2]; [1, 2] ends
/// where a longer one does. They come in the order they end. `Options.matching` changes nothing here.
///
/// All of them together are one search's work, on the PikeVM: the haystack times the automaton, however
/// many there are. `captures` with a match's span, anchored at `both`, gives its groups.
///
/// The cache serves one iteration at a time, as `findAll` says.
pub fn overlapping(re: *const Regex, c: *Cache, haystack: []const u8, options: SearchOptions) Overlapping {
    re.checkCache(c);
    return .{ .re = re, .cache = c, .input = .from(haystack, options) };
}

/// The matches `overlapping` gives, one after another.
pub const Overlapping = struct {
    re: *const Regex,
    cache: *Cache,
    input: Input,
    /// The search, once begun, and the cache's generation then.
    search: ?pikevm.Overlapping = null,
    generation: u64 = 0,

    /// The next match. `error.HaystackTooLong` only as `SearchError` says, for `find_all`, never
    /// otherwise.
    pub fn next(o: *Overlapping) SearchError!?Span {
        if (o.search == null) {
            o.cache.generation += 1;
            try o.re.rows(o.cache, o.input.haystack, .all);
            o.cache.last = if (o.re.look != null) .lookaround_pikevm else .pikevm;
            o.generation = o.cache.generation;
            o.search = .begin(&o.re.nfa, &o.cache.pike, o.input);
        }
        o.cache.serves(o.generation);
        const found = o.search.?.next() orelse return null;
        return found.span;
    }
};

/// What a stream holds, and what it keeps of each match.
pub const StreamOptions = Stream_mod.Options;
/// How a stream ends before its haystack does.
pub const StreamError = Stream_mod.Error;

/// Searches a haystack that comes a piece at a time: `feed` a piece, take the matches `next` gives until
/// it gives none, and after the last piece `finish` and take the rest. The matches are `findAll`'s on
/// the whole haystack, wherever it is cut, their positions counted from its start.
///
/// Everything it needs is allocated here: the thread lists of the PikeVM, which a stream runs on alone,
/// and twice `options.window` for the bytes it keeps. No piece is kept once `next` has given null.
///
/// Each position is stepped once, in time bounded by the automaton, and once more for each match that
/// gives its bytes back (`a(?:.*b)?` reads ahead for a `b` that never comes), as `findAll` does.
///
/// A pattern with lookaround needs the whole haystack: `error.Unsupported`. The pattern stays where it
/// is and outlives the stream.
pub fn stream(re: *const Regex, gpa: Allocator, options: StreamOptions) error{ OutOfMemory, Unsupported }!Stream {
    if (re.look != null) return error.Unsupported;
    return .{ .search = try .init(gpa, &re.nfa, re.dialect, re.matching == .leftmost_longest, options) };
}

/// A haystack in pieces, being searched (`stream`). One thread uses it at a time.
pub const Stream = struct {
    /// The search itself. Private.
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

    /// The next match, or null where it needs more of the haystack, or there is no more. A match is given
    /// once what follows it can no longer change it.
    pub fn next(s: *Stream) StreamError!?Span {
        const found = try s.search.next() orelse return null;
        return found.span;
    }

    /// The bytes of the match `next` just gave, with `StreamOptions.text`; until the next call of `next`.
    pub fn text(s: *const Stream) []const u8 {
        return s.search.text();
    }

    /// The groups of the match `next` just gave, with `StreamOptions.groups`, counted from the haystack's
    /// start; until the next call of `next`.
    pub fn groups(s: *const Stream) Groups {
        return s.search.groups();
    }
};

// Replace and split.

/// What replaces each match: the dialect's template, bytes as they are, or a function.
pub const Replacement = union(enum) {
    /// The pattern's dialect's `$` syntax (`expand`): Rust's `Captures::expand`, or ECMA-262's
    /// GetSubstitution.
    template: []const u8,
    /// Written as they are, with no `$` read.
    literal: []const u8,
    /// Called at each match with the haystack, the match's groups (group 0 the match) and the
    /// writer: regex's closure replacer, ECMAScript's replacer function.
    call: Call,

    pub const Call = struct {
        context: ?*anyopaque,
        write: *const fn (context: ?*anyopaque, haystack: []const u8, groups: Groups, writer: *std.Io.Writer) std.Io.Writer.Error!void,
    };
};

pub const ReplaceOptions = struct {
    /// Only the first this many matches: 0 replaces none (unlike regex's `replacen`, which reads
    /// it as all). Null: every match.
    limit: ?usize = null,
};

/// `haystack` written to `writer` with each match replaced as `with` says, and how many were
/// replaced. Matches come as `findAll` gives them, each search over the whole haystack from
/// where the last match ended, so a lookbehind and `\b` see what lies before it. Nothing is
/// allocated: each match's groups are the cache's, and the writer is the caller's. The groups
/// inside lookarounds, which take a search each (`findAll`), are found for a function, and for a
/// template that names them. A function that searches takes another cache than `c`.
/// `error.HaystackTooLong` only as `SearchError` says; otherwise only the writer's errors.
pub fn replace(re: *const Regex, c: *Cache, writer: *std.Io.Writer, haystack: []const u8, with: Replacement, options: ReplaceOptions) (SearchError || std.Io.Writer.Error)!usize {
    var replaced: usize = 0;
    var last: usize = 0;
    var it = re.findAll(c, haystack, .{});
    if (with == .template) re.wantBodies(c, with.template);
    var match: [1]?Span = undefined;
    while (options.limit == null or replaced < options.limit.?) {
        const groups: Groups = switch (with) {
            .literal => literal: {
                match[0] = try it.next() orelse break;
                break :literal &match;
            },
            .template => try it.nextGroups(.wanted) orelse break,
            .call => try it.nextCaptures() orelse break,
        };
        const m = groups[0].?;
        try writer.writeAll(haystack[last..m.start]);
        switch (with) {
            .literal => |bytes| try writer.writeAll(bytes),
            .template => |template| try re.expand(writer, template, haystack, groups),
            .call => |call| try call.write(call.context, haystack, groups, writer),
        }
        last = m.end;
        replaced += 1;
    }
    try writer.writeAll(haystack[last..]);
    return replaced;
}

/// `template` expanded for a match whose groups are `groups`, by the pattern's dialect: Rust's
/// `$n`, `$name`, `${...}` and `$$`, a group that took no part or that the pattern lacks empty;
/// or ECMA-262's GetSubstitution: `$$`, `$&`, `` $` ``, `$'`, `$n` and `$nn` (two digits where
/// they name a group, else one), `$<name>` where the pattern names groups; anything else as it
/// stands.
pub fn expand(re: *const Regex, writer: *std.Io.Writer, template: []const u8, haystack: []const u8, groups: Groups) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < template.len) {
        const dollar = std.mem.findScalarPos(u8, template, i, '$') orelse {
            try writer.writeAll(template[i..]);
            return;
        };
        try writer.writeAll(template[i..dollar]);
        const reference = re.referenceAt(template, dollar);
        i = reference.end;
        switch (reference.to) {
            .text => |text| try writer.writeAll(text),
            .match => try writeGroup(writer, haystack, groups, 0),
            .before => try writer.writeAll(haystack[0..groups[0].?.start]),
            .past => try writer.writeAll(haystack[groups[0].?.end..]),
            .group => |index| try writeGroup(writer, haystack, groups, index),
            // Alternatives may each have a group of the name: at most one of them took part.
            .name => |name| for (re.nfa.names, 0..) |n, index| {
                if (n != null and std.mem.eql(u8, n.?, name)) try writeGroup(writer, haystack, groups, index);
            },
        }
    }
}

fn writeGroup(writer: *std.Io.Writer, haystack: []const u8, groups: Groups, index: usize) std.Io.Writer.Error!void {
    if (index >= groups.len) return;
    const span = groups[index] orelse return;
    try writer.writeAll(haystack[span.start..span.end]);
}

/// Marks in the cache the lookaround bodies `template` names a group of. A body's groups are its
/// own and those of the lookarounds inside it, so what an inner one is rebuilt from is marked with it.
fn wantBodies(re: *const Regex, c: *Cache, template: []const u8) void {
    for (c.look_bodies) |*slot| if (slot.*) |*body| {
        body.wanted = false;
    };
    if (c.look_bodies.len == 0) return;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, template, i, '$')) |dollar| {
        const reference = re.referenceAt(template, dollar);
        i = reference.end;
        switch (reference.to) {
            .text, .match, .before, .past => {},
            .group => |index| re.wantBodiesOf(c, index),
            .name => |name| for (re.nfa.names, 0..) |n, index| {
                if (n != null and std.mem.eql(u8, n.?, name)) re.wantBodiesOf(c, index);
            },
        }
    }
}

fn wantBodiesOf(re: *const Regex, c: *Cache, group: usize) void {
    for (re.look.?.bodies, c.look_bodies) |maybe, *slot| {
        const body = maybe orelse continue;
        if (body.groups[0] <= group and group <= body.groups[1]) slot.*.?.wanted = true;
    }
}

/// What a template says at a `$`, and where reading goes on after it.
const Reference = struct {
    to: To,
    end: usize,

    const To = union(enum) {
        /// Written as it is: the `$`, what it escapes, or nothing.
        text: []const u8,
        match,
        /// The haystack before the match, and past it.
        before,
        past,
        /// A group's number, which the pattern may not have.
        group: usize,
        /// Every group of the name.
        name: []const u8,
    };
};

/// The reference at `template[at]` (a `$`), by the pattern's dialect.
fn referenceAt(re: *const Regex, template: []const u8, at: usize) Reference {
    return switch (re.dialect) {
        .rust => re.referenceRust(template, at),
        .ecmascript => re.referenceEcma(template, at),
    };
}

fn isNameByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

fn referenceRust(re: *const Regex, template: []const u8, at: usize) Reference {
    const rest = template[at + 1 ..];
    if (rest.len > 0 and rest[0] == '$') return .{ .to = .{ .text = "$" }, .end = at + 2 };
    var braced: ?[]const u8 = null;
    if (rest.len > 0 and rest[0] == '{') {
        // Any text in braces names a group, or names none: `${}` too. A name is UTF-8.
        if (std.mem.findScalar(u8, rest, '}')) |close| {
            if (std.unicode.utf8ValidateSlice(rest[1..close])) braced = rest[1..close];
        }
    }
    var n: usize = 0;
    while (n < rest.len and isNameByte(rest[n])) n += 1;
    // No reference: the `$` as it stands.
    if (braced == null and n == 0) return .{ .to = .{ .text = "$" }, .end = at + 1 };
    const name = braced orelse rest[0..n];
    const end = at + 1 + if (braced == null) n else name.len + 2;
    const index: usize = groupNumber(name) orelse (re.captureIndex(name) orelse return .{ .to = .{ .text = "" }, .end = end });
    return .{ .to = .{ .group = index }, .end = end };
}

/// The number `name` is where it is one as Rust's `usize` reads it: decimal digits alone, or after
/// a `+`.
fn groupNumber(name: []const u8) ?usize {
    const digits = if (std.mem.startsWith(u8, name, "+")) name[1..] else name;
    for (digits) |b| if (!std.ascii.isDigit(b)) return null;
    return std.fmt.parseInt(usize, digits, 10) catch null;
}

/// ECMA-262's GetSubstitution for the reference at `template[at]` (a `$`).
fn referenceEcma(re: *const Regex, template: []const u8, at: usize) Reference {
    const rest = template[at + 1 ..];
    if (rest.len == 0) return .{ .to = .{ .text = "$" }, .end = at + 1 };
    switch (rest[0]) {
        '$' => return .{ .to = .{ .text = "$" }, .end = at + 2 },
        '&' => return .{ .to = .match, .end = at + 2 },
        '`' => return .{ .to = .before, .end = at + 2 },
        '\'' => return .{ .to = .past, .end = at + 2 },
        '0'...'9' => {
            // Two digits where they name a group, else one; `$0` and a group past the count
            // are literal.
            const count = re.captureCount() - 1;
            var digits: usize = if (rest.len >= 2 and std.ascii.isDigit(rest[1])) 2 else 1;
            var index: usize = rest[0] - '0';
            if (digits == 2) index = index * 10 + (rest[1] - '0');
            if (index > count and digits == 2) {
                digits = 1;
                index = rest[0] - '0';
            }
            const end = at + 1 + digits;
            return .{ .to = if (index >= 1 and index <= count) .{ .group = index } else .{ .text = template[at..end] }, .end = end };
        },
        '<' => {
            const named = for (re.nfa.names) |n| {
                if (n != null) break true;
            } else false;
            const close = std.mem.findScalar(u8, rest, '>');
            if (!named or close == null) return .{ .to = .{ .text = "$<" }, .end = at + 2 };
            return .{ .to = .{ .name = rest[1..close.?] }, .end = at + 1 + close.? + 1 };
        },
        else => return .{ .to = .{ .text = "$" }, .end = at + 1 },
    }
}

/// A piece of a split: the text between matches, or in the ECMAScript dialect a match's group,
/// null where it took no part (JavaScript's `undefined`).
pub const Piece = struct { text: ?[]const u8 };

pub const SplitOptions = struct {
    /// At most this many pieces: 0 gives none, and in the Rust dialect the last one is the rest of
    /// the haystack. Null: every piece.
    limit: ?usize = null,
};

/// The pieces of `haystack` between matches, by the pattern's dialect: regex's `split`/`splitn`,
/// or ECMA-262's `String.prototype.split` with each match's groups among the pieces, those inside
/// lookarounds too, which take a search each (`findAll`).
/// Each search runs over the whole haystack from a position, so a lookbehind and `\b` see what
/// lies before it. Nothing is allocated. The cache serves one iteration at a time, as `findAll`
/// says.
pub fn split(re: *const Regex, c: *Cache, haystack: []const u8, options: SplitOptions) Splits {
    return .{ .re = re, .cache = c, .haystack = haystack, .limit = options.limit, .matches = re.findAll(c, haystack, .{}) };
}

pub const Splits = struct {
    re: *const Regex,
    cache: *Cache,
    haystack: []const u8,
    limit: ?usize,
    /// Rust's pieces come between `findAll`'s matches.
    matches: Matches,
    yielded: usize = 0,
    done: bool = false,
    /// Where the next piece begins (ECMA-262's `p`), and where the next search starts (its `q`).
    last: usize = 0,
    from: usize = 0,
    /// ECMAScript: the next group of the last match to give, 0 for none.
    pending: usize = 0,
    /// ECMAScript: the cache's at the first step, as in `Matches`.
    generation: ?u64 = null,

    /// The next piece. `error.HaystackTooLong` only as `SearchError` says, never otherwise.
    pub fn next(s: *Splits) SearchError!?Piece {
        if (s.done) return null;
        if (s.limit) |l| if (s.yielded >= l) {
            s.done = true;
            return null;
        };
        const piece = switch (s.re.dialect) {
            .rust => try s.nextRust(),
            .ecmascript => try s.nextEcma(),
        } orelse return null;
        s.yielded += 1;
        return piece;
    }

    fn nextRust(s: *Splits) SearchError!?Piece {
        const h = s.haystack;
        // The last piece allowed is the rest of the haystack.
        if (s.limit) |l| if (s.yielded + 1 == l) {
            s.done = true;
            return .{ .text = h[s.last..] };
        };
        const m = try s.matches.next() orelse {
            s.done = true;
            return .{ .text = h[s.last..] };
        };
        const piece = h[s.last..m.start];
        s.last = m.end;
        return .{ .text = piece };
    }

    fn nextEcma(s: *Splits) SearchError!?Piece {
        const h = s.haystack;
        if (s.generation) |g| s.cache.serves(g) else {
            s.cache.generation += 1;
            // Lookaround's rows once for the haystack, as for every match in turn.
            try s.re.rows(s.cache, h, .all);
            s.generation = s.cache.generation;
            // An empty haystack: no pieces where the pattern matches there, else one empty one.
            if (h.len == 0) {
                s.done = true;
                if (s.re.capturesOf(s.cache, .{ .haystack = h, .span = .{ .start = 0, .end = 0 }, .anchored = true }, .all) != null) return null;
                return .{ .text = h };
            }
        }
        if (s.pending != 0) {
            const groups = s.cache.groups;
            const i = s.pending;
            s.pending = if (i + 1 < groups.len) i + 1 else 0;
            return .{ .text = if (groups[i]) |g| h[g.start..g.end] else null };
        }
        // The first position from `from` where a match starts, before the end, whose end is not
        // where the last piece began: the specification's `q`, found leftmost-first.
        while (s.from < h.len) {
            const groups = s.re.capturesOf(s.cache, .{ .haystack = h, .span = .{ .start = s.from, .end = h.len } }, .all) orelse break;
            const m = groups[0].?;
            if (m.start >= h.len) break;
            if (m.end == s.last) {
                s.from = m.start + 1;
                continue;
            }
            const piece = h[s.last..m.start];
            s.last = m.end;
            s.from = m.end;
            s.pending = if (groups.len > 1) 1 else 0;
            return .{ .text = piece };
        }
        s.done = true;
        return .{ .text = h[s.last..] };
    }
};
