//! How every match in turn is come by, one search after another: where the next starts once a
//! match is found, and which match is passed over. A `Regex`'s matches and a `Set`'s keep the same
//! rules here, and a stream of either (Stream.zig) `after`'s.
const Iteration = @This();
const pikevm = @import("pikevm.zig");
const Syntax = @import("Syntax.zig");

/// What the next search reads: the whole haystack, from where the search starts.
input: pikevm.Input,
dialect: Syntax.Dialect,
/// The haystack is read as UTF-8.
utf8: bool,
/// Where the last match taken ended.
last_end: ?usize = null,

/// What the next search reads, or null where there is no search left.
pub fn next(it: *const Iteration) ?pikevm.Input {
    return if (it.input.span.start > it.input.span.end) null else it.input;
}

/// Whether `found`, the match of the search `next` gave, is one of the iteration's: in Rust an
/// empty match right after the one before is not. The next search is set either way.
///
/// In ECMAScript it starts one character past an empty match, as AdvanceStringIndex under `u` has it:
/// a byte, and in UTF-8 the rest of a code point's encoding with it, since an anchored search from
/// inside one finds nothing. Rust's goes one byte on, as regex's own suite has it: anchored, a search
/// from inside a code point is the last. A match that covers the span is the only one: the next
/// search would start past the span, where there is none.
pub fn take(it: *Iteration, found: pikevm.Span) bool {
    const step = after(it.dialect, it.last_end, found);
    var from = step.from;
    if (step.taken) {
        if (it.input.whole) from = found.end + 1;
        if (from > found.end and it.utf8) while (from < it.input.haystack.len and !pikevm.isBoundary(it.input.haystack, from)) {
            from += 1;
        };
        it.last_end = found.end;
    }
    it.input.span.start = from;
    return step.taken;
}

pub const Step = struct {
    taken: bool,
    /// Where the next search starts. Past the match, it may be inside a code point, where a search
    /// that is not anchored finds what it finds from the next one.
    from: usize,
};

/// The dialect's rule for `found` after a match that ended at `last_end`. In Rust's, regex's, an empty
/// match right after a match is passed over, and the search goes on a byte later. In ECMAScript's, a
/// global `exec`'s, every match counts, and the search after an empty one starts past it.
pub fn after(dialect: Syntax.Dialect, last_end: ?usize, found: pikevm.Span) Step {
    const empty = found.start == found.end;
    return switch (dialect) {
        .rust => if (empty and last_end == found.end) .{ .taken = false, .from = found.end + 1 } else .{ .taken = true, .from = found.end },
        .ecmascript => .{ .taken = true, .from = if (empty) found.end + 1 else found.end },
    };
}
