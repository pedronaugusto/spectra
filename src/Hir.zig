//! A pattern with its sugar gone: flags applied, classes as sets, escapes resolved, adjacent
//! literals joined. What the compiler reads, whichever dialect wrote it. Nodes live in one
//! array and refer to each other by index, a parent after its children. A node that holds a
//! lookaround is the child of one node at most; one nothing refers to (what `{0}` was on) stays.

const Hir = @This();
const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;

nodes: []const Node,
children: []const Index,
/// What each node can match, by its index (`propertiesOf`): worked out once per pattern, and read by
/// every automaton made of it, whichever node that automaton begins at.
properties: []const Property,
root: Index,
/// How many capturing groups, as the pattern's.
captures: u32,
/// How many lookarounds, numbered in preorder: one inside another has a higher number.
lookarounds: u32 = 0,
/// `Syntax.line_terminator`: where `start_line_lf` and `end_line_lf` hold.
line_terminator: u8,

pub const Index = enum(u32) { _ };

pub const Node = union(enum) {
    /// Matches the empty string.
    empty,
    /// These bytes, one or more: UTF-8, or without `u` and with `Syntax.utf8 = false` any bytes.
    literal: []const u8,
    /// One code point of the sorted ranges (surrogates dropped where it is compiled), or none:
    /// an empty class never matches.
    unicode_class: []const [2]u21,
    /// One byte of the sorted ranges.
    byte_class: []const [2]u8,
    look: Look,
    repetition: Repetition,
    capture: Capture,
    /// The children, a slice of `children`, at least two.
    concat: Slice,
    /// The children, first preferred.
    alternation: Slice,
    /// ECMAScript's `(?=...)`, `(?!...)`, `(?<=...)` and `(?<!...)`.
    lookaround: Lookaround,
};

pub const Slice = struct { start: u32, len: u32 };

pub const Repetition = struct {
    min: u32,
    /// Null: no upper bound.
    max: ?u32,
    greedy: bool,
    sub: Index,
};

pub const Capture = struct {
    /// From 1, the group's number.
    index: u32,
    name: ?[]const u8,
    sub: Index,
};

pub const Lookaround = struct {
    /// Ahead: decided by the haystack after the position; behind: by the haystack before it.
    kind: enum { ahead, behind },
    negated: bool,
    sub: Index,
    /// Its number, in preorder from 0: what its row in the oracle is kept by.
    index: u32,
};

/// What a node can match, read from its children's.
pub const Property = struct {
    /// It can match the empty string.
    empty_ok: bool,
    /// It matches nothing but the empty string.
    only_empty: bool,
    /// Every match begins at the haystack's start.
    anchored: bool = false,
    /// Every match ends at the haystack's end.
    end_anchored: bool = false,
    /// The lowest and highest group it holds: a node's groups are numbered in a run.
    groups: ?[2]u32 = null,
};

/// A zero-width assertion, each the exact test it makes.
pub const Look = enum {
    start_text,
    end_text,
    /// After the line terminator (`\n` where `Syntax.line_terminator` names no other), or at the start.
    start_line_lf,
    /// Before it, or at the end.
    end_line_lf,
    /// Rust's `R`: lines end in `\r` or `\n`, and never between a `\r\n`.
    start_line_crlf,
    end_line_crlf,
    /// ECMAScript's `m`: after or before `\n`, `\r`, U+2028 or U+2029.
    start_line_ecma,
    end_line_ecma,
    word_ascii,
    not_word_ascii,
    word_unicode,
    not_word_unicode,
    /// ECMAScript's `\b` under `u` or `v` with `i`: `[0-9A-Za-z_]`, U+017F and U+212A.
    word_ecma_folded,
    not_word_ecma_folded,
    word_start_ascii,
    word_end_ascii,
    word_start_unicode,
    word_end_unicode,
    word_start_half_ascii,
    word_end_half_ascii,
    word_start_half_unicode,
    word_end_half_unicode,
};

pub fn node(hir: *const Hir, index: Index) Node {
    return hir.nodes[@backingInt(index)];
}

pub fn childrenOf(hir: *const Hir, slice: Slice) []const Index {
    return hir.children[slice.start..][0..slice.len];
}

pub fn property(hir: *const Hir, index: Index) Property {
    return hir.properties[@backingInt(index)];
}

/// The property of each of `nodes`, in one pass: a parent comes after its children.
pub fn propertiesOf(arena: Allocator, nodes: []const Node, children: []const Index) Allocator.Error![]Property {
    const out = try arena.alloc(Property, nodes.len);
    for (nodes, out, 0..) |n, *o, i| o.* = propertyOf(n, children, out[0..i]);
    return out;
}

/// The property of `n`, whose children lie among the nodes `before` it.
pub fn propertyOf(n: Node, children: []const Index, before: []const Property) Property {
    return switch (n) {
        .empty => .{ .empty_ok = true, .only_empty = true },
        .literal, .unicode_class, .byte_class => .{ .empty_ok = false, .only_empty = false },
        .look => |l| .{ .empty_ok = true, .only_empty = true, .anchored = l == .start_text, .end_anchored = l == .end_text },
        .repetition => |r| blk: {
            const sub = childProperty(before, r.sub);
            break :blk .{
                .empty_ok = r.min == 0 or sub.empty_ok,
                .only_empty = sub.only_empty or r.max == 0,
                .anchored = r.min > 0 and sub.anchored,
                .end_anchored = r.min > 0 and sub.end_anchored,
                .groups = sub.groups,
            };
        },
        .capture => |cap| blk: {
            var p = childProperty(before, cap.sub);
            p.groups = joinGroups(p.groups, .{ cap.index, cap.index });
            break :blk p;
        },
        .concat => |slice| blk: {
            var p: Property = .{ .empty_ok = true, .only_empty = true };
            for (children[slice.start..][0..slice.len], 0..) |child, k| {
                const sub = childProperty(before, child);
                p.empty_ok = p.empty_ok and sub.empty_ok;
                p.only_empty = p.only_empty and sub.only_empty;
                p.groups = joinGroups(p.groups, sub.groups);
                if (k == 0) p.anchored = sub.anchored;
                if (k == slice.len - 1) p.end_anchored = sub.end_anchored;
            }
            break :blk p;
        },
        .alternation => |slice| blk: {
            var p: Property = .{ .empty_ok = false, .only_empty = true, .anchored = slice.len > 0, .end_anchored = slice.len > 0 };
            for (children[slice.start..][0..slice.len]) |child| {
                const sub = childProperty(before, child);
                p.empty_ok = p.empty_ok or sub.empty_ok;
                p.only_empty = p.only_empty and sub.only_empty;
                p.groups = joinGroups(p.groups, sub.groups);
                p.anchored = p.anchored and sub.anchored;
                p.end_anchored = p.end_anchored and sub.end_anchored;
            }
            break :blk p;
        },
        // Zero-width, reading nothing of the match; its groups are its body's, which an
        // enclosing quantifier clears with the rest.
        .lookaround => |la| .{ .empty_ok = true, .only_empty = true, .groups = childProperty(before, la.sub).groups },
    };
}

fn childProperty(before: []const Property, child: Index) Property {
    aegis.assert.invariant(@backingInt(child) < before.len, "a child comes before its parent");
    return before[@backingInt(child)];
}

fn joinGroups(a: ?[2]u32, b: ?[2]u32) ?[2]u32 {
    const x = a orelse return b;
    const y = b orelse return a;
    return .{ @min(x[0], y[0]), @max(x[1], y[1]) };
}
