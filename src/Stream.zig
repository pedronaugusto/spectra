//! The search of a haystack that comes a piece at a time, for `Regex.stream` and `Set.stream`.
//!
//! The PikeVM's threads carry where they started, so a match may span any number of pieces that are
//! gone. A position is stepped once what it reads ahead has come: its byte; with assertions the code
//! point after that byte too, since the threads that read it go on there; and where a match may be
//! empty, the rest of the code point the position may be inside. What is kept behind it is what an
//! assertion reads back, and the bytes a search may read again: from the end of a match a preferred
//! one may still outrun, and with `Options.text` from the start of the earliest thread.
//! `Options.window` bounds those, and whether they pass it is told by the haystack alone, never by
//! where it was cut.
const Stream = @This();
const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Nfa = @import("Nfa.zig");
const Syntax = @import("Syntax.zig");
const pikevm = @import("pikevm.zig");
const Iteration = @import("Iteration.zig");
const Span = pikevm.Span;

/// What a stream holds, and what it keeps of each match.
pub const Options = struct {
    /// The most bytes a match may make the stream hold: those read since a match's end while a
    /// preferred one may still outrun it, and with `text` those of a match being followed. The stream
    /// allocates twice this and a few bytes.
    window: aegis.units.Bytes(usize) = .literal("64KiB"),
    /// `text` gives each match's bytes.
    text: bool = false,
    /// `groups` gives each match's groups. Each thread then carries all of them.
    groups: bool = false,
};

/// `WindowTooSmall`: a match made the stream hold more than `Options.window`. The stream is over, and
/// says so each time it is asked; the matches given before are right.
pub const Error = error{WindowTooSmall};

/// A match, and the number of its pattern: 0 but in a set.
pub const Found = struct { span: Span, pattern: u32 };

/// The most bytes an assertion reads on either side of a position: a code point's encoding.
const reach = 4;

gpa: Allocator,
nfa: *const Nfa,
dialect: Syntax.Dialect,
window: usize,
keeps_text: bool,
/// How much past a position must have come for it to be stepped.
ahead: usize,
pike: pikevm.Cache,
steps: pikevm.Steps,
/// The slots of the match being found, one or all.
slots: []?usize,
/// Where each match's groups are written; none unless `Options.groups`.
spans: []?Span,
buffer: []u8,
/// How much of the haystack lies before the buffer's first byte, and how much of the buffer is filled.
base: usize = 0,
filled: usize = 0,
/// What is left of the piece fed.
piece: []const u8 = &.{},
/// How much of the haystack has been fed.
fed: usize = 0,
finished: bool = false,
/// The next position to step, counted from the haystack's start.
at: usize = 0,
last_end: ?usize = null,
/// The match given last, until `next` is called again.
given: ?Span = null,
over: enum { no, done, too_small } = .no,
/// The positions stepped, one for each time.
positions: u64 = 0,

/// Allocates all the search needs. `nfa` has no lookaround and outlives it.
pub fn init(gpa: Allocator, nfa: *const Nfa, dialect: Syntax.Dialect, longest: bool, options: Options) Allocator.Error!Stream {
    const window = options.window.raw();
    // A window no memory holds is out of it.
    const twice = std.math.mul(usize, window, 2) catch return error.OutOfMemory;
    const length = std.math.add(usize, twice, 4 * reach) catch return error.OutOfMemory;
    var size = pikevm.sizes(nfa);
    if (!options.groups) size.slots = 1;
    var pike: pikevm.Cache = try .initSized(gpa, size, nfa.states.len);
    errdefer pike.deinit(gpa);
    const spans = try gpa.alloc(?Span, if (options.groups) nfa.groups else 0);
    errdefer gpa.free(spans);
    const buffer = try gpa.alloc(u8, length);
    errdefer gpa.free(buffer);
    var s: Stream = .{
        .gpa = gpa,
        .nfa = nfa,
        .dialect = dialect,
        .window = window,
        .keeps_text = options.text,
        .ahead = if (nfa.looks.count() > 0) 1 + reach else if (nfa.utf8 and nfa.empty_ok) reach else 1,
        .slots = pike.slots,
        .pike = pike,
        .spans = spans,
        .buffer = buffer,
        .steps = undefined,
    };
    s.steps = .{ .nfa = nfa, .cache = &s.pike, .slots = s.slots, .longest = longest, .anchored = nfa.start_anchored == nfa.start_unanchored, .start = 0 };
    s.pike.curr.set.len = 0;
    s.pike.next.set.len = 0;
    return s;
}

/// Frees it.
pub fn deinit(s: *Stream) void {
    s.pike.deinit(s.gpa);
    s.gpa.free(s.spans);
    s.gpa.free(s.buffer);
    s.* = undefined;
}

/// The next piece, held until `next` gives null. A stream that is over takes it and reads none.
pub fn feed(s: *Stream, piece: []const u8) error{StreamTooLong}!void {
    aegis.assert.invariant(!s.finished, "nothing follows the last piece");
    if (s.over != .no) return;
    aegis.assert.invariant(s.piece.len == 0, "a piece is searched to its end before the next is fed");
    const fed = std.math.add(usize, s.fed, piece.len) catch return error.StreamTooLong;
    // The position after the last byte is counted too, and the one a search would start at past it.
    if (fed == std.math.maxInt(usize)) return error.StreamTooLong;
    s.fed = fed;
    s.piece = piece;
}

/// The piece fed last was the last.
pub fn finish(s: *Stream) void {
    s.finished = true;
}

/// The next match, or null where it needs more or there is none.
pub fn next(s: *Stream) Error!?Found {
    s.given = null;
    // The stream may have moved since the last call, its cache with it.
    s.steps.cache = &s.pike;
    while (true) {
        switch (s.over) {
            .no => {},
            .done => return null,
            .too_small => return error.WindowTooSmall,
        }
        const end = s.base + s.filled;
        const whole = s.finished and s.piece.len == 0;
        if (s.steps.done(s.at) or (whole and s.at > end)) {
            if (s.taken()) |found| return found;
            continue;
        }
        if (s.at - s.kept() > s.window) {
            s.stop(.too_small);
            continue;
        }
        if (!whole and end - s.at < s.ahead) {
            if (s.piece.len == 0) return null;
            s.fill();
            continue;
        }
        s.pike.base = s.base;
        s.steps.step(s.buffer[0..s.filled], s.at - s.base, s.filled);
        s.positions += 1;
        s.at += 1;
    }
}

/// The bytes of the match given last.
pub fn text(s: *const Stream) []const u8 {
    aegis.assert.invariant(s.keeps_text, "a match's text is kept where the options ask it");
    const span = s.given orelse aegis.assert.never("a match's text is read once it is given");
    return s.buffer[span.start - s.base .. span.end - s.base];
}

/// The groups of the match given last.
pub fn groups(s: *const Stream) []const ?Span {
    aegis.assert.invariant(s.spans.len > 0, "a match's groups are kept where the options ask them");
    aegis.assert.invariant(s.given != null, "a match's groups are read once it is given");
    return s.spans;
}

fn stop(s: *Stream, how: @FieldType(Stream, "over")) void {
    s.over = how;
    s.piece = &.{};
}

/// The match of the search that is over, if it found one and the iteration takes it; the next search
/// is set either way, and where there is none the stream is over.
fn taken(s: *Stream) ?Found {
    const end = s.steps.found orelse {
        s.stop(.done);
        return null;
    };
    const span: Span = .{ .start = s.slots[0].?, .end = end };
    const pattern = s.pike.pattern;
    const step = Iteration.after(s.dialect, s.last_end, span);
    if (step.taken) {
        s.last_end = end;
        s.given = span;
        for (s.spans, 0..) |*group, g| {
            group.* = if (g == 0) span else if (s.slots[2 * g]) |start| .{ .start = start, .end = s.slots[(2 * g) + 1].? } else null;
        }
    }
    const old = s.steps;
    s.steps = .begin(s.nfa, &s.pike, s.slots, step.from, old.anchored, old.longest);
    s.at = step.from;
    return if (step.taken) .{ .span = span, .pattern = pattern } else null;
}

/// The first byte that may be read again, or asked for.
fn kept(s: *const Stream) usize {
    var from = s.at;
    if (s.steps.found) |end| {
        from = @min(from, end);
        if (s.keeps_text) from = @min(from, s.slots[0].?);
    }
    if (s.keeps_text) if (s.steps.oldest) |start| {
        from = @min(from, start);
    };
    return from;
}

/// Takes as much of the piece as fits, once what is no longer needed is gone. That is at least the
/// window and eight bytes: what stays is within the window, and at most `reach` before it and
/// `reach` after. So a byte is moved at most once for each byte that comes.
fn fill(s: *Stream) void {
    if (s.filled == s.buffer.len) {
        const from = @max(s.kept() -| reach, s.base);
        const rest = s.buffer[from - s.base .. s.filled];
        @memmove(s.buffer[0..rest.len], rest);
        s.base = from;
        s.filled = rest.len;
        aegis.assert.invariant(s.filled < s.buffer.len, "the store holds the window twice");
    }
    const n = @min(s.buffer.len - s.filled, s.piece.len);
    @memcpy(s.buffer[s.filled..][0..n], s.piece[0..n]);
    s.filled += n;
    s.piece = s.piece[n..];
}
