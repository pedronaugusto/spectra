//! The nodes of a pattern as a parser builds them, and the lists of children they name. Both
//! parsers build through it, each with its own reading of the text. Everything is allocated in the
//! arena a call is given, the same for a whole pattern.
const std = @import("std");
const Ast = @import("Ast.zig");

const Allocator = std.mem.Allocator;
const Tree = @This();

nodes: std.ArrayList(Ast.Node) = .empty,
children: std.ArrayList(Ast.Index) = .empty,

/// A node that stands for `span` of the pattern.
pub fn add(t: *Tree, arena: Allocator, span: Ast.Span, kind: Ast.Kind) Allocator.Error!Ast.Index {
    const index: Ast.Index = @fromBackingInt(@intCast(t.nodes.items.len));
    try t.nodes.append(arena, .{ .span = span, .kind = kind });
    return index;
}

/// The items read, as one node: nothing is `empty`, one is itself, more a concatenation.
pub fn sequence(t: *Tree, arena: Allocator, span: Ast.Span, items: []const Ast.Index) Allocator.Error!Ast.Index {
    if (items.len == 0) return t.add(arena, span, .empty);
    if (items.len == 1) return items[0];
    return t.add(arena, span, .{ .concat = try t.list(arena, items) });
}

/// A group's alternatives, two or more, as one node.
pub fn alternation(t: *Tree, arena: Allocator, span: Ast.Span, alternatives: []const Ast.Index) Allocator.Error!Ast.Index {
    return t.add(arena, span, .{ .alternation = try t.list(arena, alternatives) });
}

fn list(t: *Tree, arena: Allocator, items: []const Ast.Index) Allocator.Error!Ast.Slice {
    const slice: Ast.Slice = .{ .start = @intCast(t.children.items.len), .len = @intCast(items.len) };
    try t.children.appendSlice(arena, items);
    return slice;
}
