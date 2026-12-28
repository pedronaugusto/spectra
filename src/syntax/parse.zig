//! A pattern into an `Ast`, by its dialect: here the Rust dialect's grammar (regex-syntax's),
//! and `ecma.zig` the ECMAScript dialect's. Groups are
//! parsed with an explicit stack, bounded by `Limits.nesting`, and so are classes inside
//! classes; nothing recurses on the pattern's shape.
const std = @import("std");
const utf8 = @import("../utf8.zig");
const aegis = @import("aegis");
const xenoglyph = @import("xenoglyph");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Syntax = @import("../Syntax.zig");
const Limits = @import("../Limits.zig");
const ecma = @import("ecma.zig");
const diagnostic_zig = @import("diagnostic.zig");
const properties = xenoglyph.properties;

pub const Error = diagnostic_zig.Error;
pub const Diagnostics = diagnostic_zig.Diagnostics;
pub const Reason = diagnostic_zig.Reason;

pub const ParseOptions = struct {
    syntax: Syntax = .{},
    limits: Limits = .{},
    /// Where a refused pattern was refused, and why.
    diagnostics: ?*Diagnostics = null,
};

/// Parses `pattern` as `options.syntax.dialect` writes it, its nodes in `arena`, which the
/// `Ast` borrows, and the pattern too.
pub fn parse(arena: Allocator, pattern: []const u8, options: ParseOptions) Error!Ast {
    if (aegis.units.Bytes(usize).fromRaw(pattern.len).compare(options.limits.pattern.convert(usize)) == .gt) {
        if (options.diagnostics) |d| d.* = .{ .span = .{ .start = 0, .end = 0 }, .reason = .pattern_too_long };
        return error.TooLarge;
    }
    const syntax = options.syntax;
    switch (syntax.dialect) {
        .ecmascript => {
            if (syntax.ignore_whitespace or syntax.swap_greed or !syntax.utf8 or syntax.line_terminator != '\n') return notInDialect(options.diagnostics);
            const mode: ecma.Mode = if (syntax.unicode_sets) .unicode_sets else if (syntax.unicode) .unicode else .annex_b;
            return ecma.read(arena, pattern, mode, options.limits, options.diagnostics);
        },
        .rust => {
            if (syntax.unicode_sets) return notInDialect(options.diagnostics);
            if (syntax.utf8 and syntax.line_terminator >= 0x80) {
                if (options.diagnostics) |d| d.* = .{ .span = .{ .start = 0, .end = 0 }, .reason = .line_terminator_invalid };
                return error.Invalid;
            }
        },
    }
    var p: Parser = .{ .arena = arena, .pattern = pattern, .limits = options.limits, .diagnostics = options.diagnostics };
    return p.run(syntax.ignore_whitespace);
}

fn notInDialect(diagnostics: ?*Diagnostics) error{Invalid} {
    if (diagnostics) |d| d.* = .{ .span = .{ .start = 0, .end = 0 }, .reason = .syntax_not_in_dialect };
    return error.Invalid;
}

const Frame = struct {
    /// Where the group opened (its `(`), and what it is; null for the pattern itself.
    open: u32,
    group: ?Pending,
    /// The alternatives finished so far, and the items of the one being read.
    alternatives: std.ArrayList(Ast.Index) = .empty,
    items: std.ArrayList(Ast.Index) = .empty,
    /// Where the alternative being read began.
    alternative_start: u32,
    /// `x`, which changes how the group's text is read.
    ignore_whitespace: bool,
};

const Pending = union(enum) {
    capture: struct { index: u32, name: ?[]const u8 },
    non_capturing: Ast.Flags,
};

const Parser = struct {
    arena: Allocator,
    pattern: []const u8,
    limits: Limits,
    diagnostics: ?*Diagnostics,
    at: u32 = 0,
    nodes: std.ArrayList(Ast.Node) = .empty,
    class_items: std.ArrayList(Ast.ClassItem) = .empty,
    children: std.ArrayList(Ast.Index) = .empty,
    captures: u32 = 0,
    names: std.StringHashMapUnmanaged(void) = .empty,

    fn fail(p: *Parser, start: u32, stop: u32, reason: Reason) error{Invalid} {
        if (p.diagnostics) |d| d.* = .{ .span = .{ .start = start, .end = stop }, .reason = reason };
        return error.Invalid;
    }

    fn tooLarge(p: *Parser, start: u32, reason: Reason) error{TooLarge} {
        if (p.diagnostics) |d| d.* = .{ .span = .{ .start = start, .end = p.at }, .reason = reason };
        return error.TooLarge;
    }

    fn atEnd(p: *const Parser) bool {
        return p.at >= p.pattern.len;
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.atEnd()) null else p.pattern[p.at];
    }

    fn startsWith(p: *const Parser, text: []const u8) bool {
        return std.mem.startsWith(u8, p.pattern[p.at..], text);
    }

    /// The code point at the cursor, decoded and taken.
    fn take(p: *Parser) Error!u21 {
        const start = p.at;
        const n = std.unicode.utf8ByteSequenceLength(p.pattern[p.at]) catch return p.fail(start, start + 1, .invalid_utf8);
        if (@as(usize, p.at) + n > p.pattern.len) return p.fail(start, @intCast(p.pattern.len), .invalid_utf8);
        const cp = utf8.decode(p.pattern[p.at..][0..n]) catch return p.fail(start, start + n, .invalid_utf8);
        p.at += n;
        return cp;
    }

    /// The bytes of the White_Space character at the cursor, which Rust's `char::is_whitespace`
    /// names, or 0 where there is none.
    fn whitespace(p: *const Parser) u32 {
        const b = p.peek() orelse return 0;
        if (b < 0x80) return @intFromBool(b == ' ' or (b >= '\t' and b <= '\r'));
        const n = std.unicode.utf8ByteSequenceLength(b) catch return 0;
        if (@as(usize, p.at) + n > p.pattern.len) return 0;
        const cp = utf8.decode(p.pattern[p.at..][0..n]) catch return 0;
        for (properties.whiteSpaceRanges()) |r| if (cp >= r[0] and cp <= r[1]) return n;
        return 0;
    }

    fn skipWhitespace(p: *Parser) void {
        while (true) {
            const n = p.whitespace();
            if (n == 0) return;
            p.at += n;
        }
    }

    /// Under `x`: whitespace and `#` comments to the end of the line go.
    fn skipIgnored(p: *Parser, ignore_whitespace: bool) void {
        if (!ignore_whitespace) return;
        while (true) {
            p.skipWhitespace();
            if (p.peek() != '#') return;
            while (p.peek()) |c| : (p.at += 1) if (c == '\n') break;
        }
    }

    fn add(p: *Parser, start: u32, kind: Ast.Kind) Error!Ast.Index {
        const index: Ast.Index = @fromBackingInt(@intCast(p.nodes.items.len));
        try p.nodes.append(p.arena, .{ .span = .{ .start = start, .end = p.at }, .kind = kind });
        return index;
    }

    /// The items read, as one node: nothing is `empty`, one is itself, more a concatenation.
    fn sequence(p: *Parser, start: u32, items: []const Ast.Index) Error!Ast.Index {
        if (items.len == 0) return p.add(start, .empty);
        if (items.len == 1) return items[0];
        const slice: Ast.Slice = .{ .start = @intCast(p.children.items.len), .len = @intCast(items.len) };
        try p.children.appendSlice(p.arena, items);
        return p.add(start, .{ .concat = slice });
    }

    /// The frame's alternatives, as one node.
    fn finish(p: *Parser, frame: *Frame, start: u32) Error!Ast.Index {
        const last = try p.sequence(frame.alternative_start, frame.items.items);
        if (frame.alternatives.items.len == 0) return last;
        try frame.alternatives.append(p.arena, last);
        const slice: Ast.Slice = .{ .start = @intCast(p.children.items.len), .len = @intCast(frame.alternatives.items.len) };
        try p.children.appendSlice(p.arena, frame.alternatives.items);
        return p.add(start, .{ .alternation = slice });
    }

    fn run(p: *Parser, ignore_whitespace: bool) Error!Ast {
        var stack: std.ArrayList(Frame) = .empty;
        try stack.append(p.arena, .{ .open = 0, .group = null, .alternative_start = 0, .ignore_whitespace = ignore_whitespace });
        while (true) {
            const frame = &stack.items[stack.items.len - 1];
            p.skipIgnored(frame.ignore_whitespace);
            const start = p.at;
            const b = p.peek() orelse break;
            switch (b) {
                '(' => {
                    if (stack.items.len > p.limits.nesting.widen(usize)) return p.tooLarge(start, .nesting_too_deep);
                    p.at += 1;
                    if (try p.groupOpening(start, frame)) |opened| {
                        try stack.append(p.arena, opened);
                    }
                },
                ')' => {
                    if (stack.items.len == 1) return p.fail(start, start + 1, .unopened_group);
                    p.at += 1;
                    var closed = stack.pop().?;
                    const sub = try p.finish(&closed, closed.open + 1);
                    const group: Ast.Group = switch (closed.group.?) {
                        .capture => |cap| .{ .kind = .{ .capture = .{ .index = cap.index, .name = cap.name } }, .sub = sub },
                        .non_capturing => |set| .{ .kind = .{ .non_capturing = set }, .sub = sub },
                    };
                    const parent = &stack.items[stack.items.len - 1];
                    const node = try p.add(closed.open, .{ .group = group });
                    try parent.items.append(p.arena, node);
                },
                '|' => {
                    p.at += 1;
                    try frame.alternatives.append(p.arena, try p.sequence(frame.alternative_start, frame.items.items));
                    frame.items.clearRetainingCapacity();
                    frame.alternative_start = p.at;
                },
                '*', '+', '?', '{' => try p.repetition(frame),
                '[' => {
                    const bracketed = try p.class(frame.ignore_whitespace);
                    try frame.items.append(p.arena, try p.add(start, .{ .bracketed = bracketed }));
                },
                '.' => {
                    p.at += 1;
                    try frame.items.append(p.arena, try p.add(start, .dot));
                },
                '^' => {
                    p.at += 1;
                    try frame.items.append(p.arena, try p.add(start, .{ .assertion = .start_line }));
                },
                '$' => {
                    p.at += 1;
                    try frame.items.append(p.arena, try p.add(start, .{ .assertion = .end_line }));
                },
                '\\' => {
                    const kind = try p.escape(false, frame.ignore_whitespace);
                    try frame.items.append(p.arena, try p.add(start, kind));
                },
                else => {
                    const cp = try p.take();
                    try frame.items.append(p.arena, try p.add(start, .{ .literal = cp }));
                },
            }
        }
        if (stack.items.len > 1) {
            const open = stack.items[stack.items.len - 1].open;
            return p.fail(open, open + 1, .unclosed_group);
        }
        const root = try p.finish(&stack.items[0], 0);
        return .{
            .nodes = try p.nodes.toOwnedSlice(p.arena),
            .class_items = try p.class_items.toOwnedSlice(p.arena),
            .children = try p.children.toOwnedSlice(p.arena),
            .root = root,
            .captures = p.captures,
        };
    }

    /// After `(`: a capture, a named capture, a non-capturing group (with flags or none), or
    /// `(?flags)` alone, which sets them for the rest of `frame` and opens nothing.
    fn groupOpening(p: *Parser, start: u32, frame: *Frame) Error!?Frame {
        p.skipIgnored(frame.ignore_whitespace);
        if (p.peek() != '?') {
            p.captures += 1;
            return .{ .open = start, .group = .{ .capture = .{ .index = p.captures, .name = null } }, .alternative_start = p.at, .ignore_whitespace = frame.ignore_whitespace };
        }
        p.at += 1;
        if (p.startsWith("P<") or p.peek() == '<') {
            p.at += if (p.peek() == 'P') 2 else 1;
            const name_start = p.at;
            const name = try p.groupName();
            if ((try p.names.getOrPut(p.arena, name)).found_existing) return p.fail(name_start, p.at - 1, .group_name_duplicate);
            p.captures += 1;
            return .{ .open = start, .group = .{ .capture = .{ .index = p.captures, .name = name } }, .alternative_start = p.at, .ignore_whitespace = frame.ignore_whitespace };
        }
        const read = try p.flags(start);
        var inside = frame.ignore_whitespace;
        if (read.set.ignore_whitespace) inside = true;
        if (read.clear.ignore_whitespace) inside = false;
        if (p.peek() == ')') {
            p.at += 1;
            frame.ignore_whitespace = inside;
            try frame.items.append(p.arena, try p.add(start, .{ .flags = read }));
            return null;
        }
        // `flags` stopped at `:` or `)`; only these two end it.
        p.at += 1;
        return .{ .open = start, .group = .{ .non_capturing = read }, .alternative_start = p.at, .ignore_whitespace = inside };
    }

    /// The flags after `(?`, up to `:` or `)`, which is left.
    fn flags(p: *Parser, start: u32) Error!Ast.Flags {
        var out: Ast.Flags = .{};
        var negating = false;
        var any_after_negation = false;
        var seen: Ast.Flags.Set = .{};
        while (true) {
            const at = p.at;
            const c = p.peek() orelse return p.fail(start, p.at, .unclosed_group);
            if (c == ':' or c == ')') {
                if (negating and !any_after_negation) return p.fail(at - 1, at, .flag_dangling_negation);
                if (c == ')' and @as(u8, @bitCast(out.set)) == 0 and @as(u8, @bitCast(out.clear)) == 0 and !negating) return p.fail(start, at + 1, .flags_empty);
                return out;
            }
            p.at += 1;
            if (c == '-') {
                if (negating) return p.fail(at, at + 1, .flag_repeated);
                negating = true;
                continue;
            }
            var one: Ast.Flags.Set = .{};
            switch (c) {
                'i' => one.case_insensitive = true,
                'm' => one.multi_line = true,
                's' => one.dot_matches_new_line = true,
                'U' => one.swap_greed = true,
                'u' => one.unicode = true,
                'x' => one.ignore_whitespace = true,
                'R' => one.crlf = true,
                else => return p.fail(at, at + 1, .flag_unrecognized),
            }
            const bit: u8 = @bitCast(one);
            if (@as(u8, @bitCast(seen)) & bit != 0) return p.fail(at, at + 1, .flag_repeated);
            seen = @bitCast(@as(u8, @bitCast(seen)) | bit);
            if (negating) {
                any_after_negation = true;
                out.clear = @bitCast(@as(u8, @bitCast(out.clear)) | bit);
            } else out.set = @bitCast(@as(u8, @bitCast(out.set)) | bit);
        }
    }

    /// A group's name and its `>`, taken: one character or more, each a `nameChar`.
    fn groupName(p: *Parser) Error![]const u8 {
        const start = p.at;
        var fits = true;
        while (p.peek()) |b| {
            if (b == '>') break;
            const first = p.at == start;
            if (!nameChar(try p.take(), first)) fits = false;
        }
        if (p.atEnd() or p.at == start or !fits) return p.fail(start, p.at, .group_name_invalid);
        const name = p.pattern[start..p.at];
        p.at += 1;
        return name;
    }

    /// regex-syntax's rule: a name begins with `_` or an alphabetic character, and goes on with
    /// those, numeric ones, `.`, `[` and `]`.
    fn nameChar(cp: u21, first: bool) bool {
        if (cp == '_' or properties.core(cp).alphabetic) return true;
        if (first) return false;
        return switch (cp) {
            '.', '[', ']' => true,
            else => switch (properties.generalCategory(cp)) {
                .decimal_number, .letter_number, .other_number => true,
                else => false,
            },
        };
    }

    /// `*`, `+`, `?` or `{n}`, `{n,}`, `{n,m}`, then `?` for lazy, applied to the last item.
    fn repetition(p: *Parser, frame: *Frame) Error!void {
        const start = p.at;
        const c = p.peek().?;
        p.at += 1;
        var min: u32 = 0;
        var max: ?u32 = null;
        switch (c) {
            '*' => {},
            '+' => min = 1,
            '?' => max = 1,
            '{' => {
                p.skipIgnored(frame.ignore_whitespace);
                min = try p.count(start, frame.ignore_whitespace);
                if (p.peek() == ',') {
                    p.at += 1;
                    p.skipIgnored(frame.ignore_whitespace);
                    max = if (p.peek() == '}') null else try p.count(start, frame.ignore_whitespace);
                } else max = min;
                if (p.peek() != '}') return p.fail(start, p.at, .repetition_count_invalid);
                p.at += 1;
                if (max) |m| if (m < min) return p.fail(start, p.at, .repetition_count_out_of_order);
                // Before a count's lazy `?` alone: `a* ?` repeats `a*`.
                p.skipIgnored(frame.ignore_whitespace);
            },
            else => aegis.assert.never("only *, +, ? and { reach repetition"),
        }
        var greedy = true;
        if (p.peek() == '?') {
            p.at += 1;
            greedy = false;
        }
        const target = frame.items.pop() orelse return p.fail(start, p.at, .repetition_missing);
        const target_node = p.nodes.items[@backingInt(target)];
        if (target_node.kind == .flags) return p.fail(start, p.at, .repetition_missing);
        try frame.items.append(p.arena, try p.add(target_node.span.start, .{ .repetition = .{ .min = min, .max = max, .greedy = greedy, .sub = target } }));
    }

    /// A count's digits, with whitespace before them and after, `x` or not; under `x`, between
    /// them too.
    fn count(p: *Parser, start: u32, ignore_whitespace: bool) Error!u32 {
        p.skipWhitespace();
        var any = false;
        var value: u64 = 0;
        while (p.peek()) |c| {
            if (!std.ascii.isDigit(c)) break;
            value = value * 10 + (c - '0');
            if (value > p.limits.repetition.widen(u64)) return p.tooLarge(start, .repetition_count_too_large);
            any = true;
            p.at += 1;
            p.skipIgnored(ignore_whitespace);
        }
        if (!any) return p.fail(start, p.at, .repetition_count_invalid);
        p.skipWhitespace();
        return @intCast(value);
    }

    /// After `\`: a literal, an assertion, a Perl class or a Unicode class. In a class, an
    /// assertion is refused. Under `x`, what is ignored may stand between the letter and what it
    /// takes, and inside that.
    fn escape(p: *Parser, in_class: bool, ignore_whitespace: bool) Error!Ast.Kind {
        const start = p.at;
        p.at += 1;
        const c = p.peek() orelse return p.fail(start, p.at, .escape_unexpected_end);
        p.at += 1;
        const kind: Ast.Kind = switch (c) {
            'a' => .{ .literal = 0x07 },
            'f' => .{ .literal = 0x0c },
            't' => .{ .literal = '\t' },
            'n' => .{ .literal = '\n' },
            'r' => .{ .literal = '\r' },
            'v' => .{ .literal = 0x0b },
            'x' => blk: {
                p.skipIgnored(ignore_whitespace);
                const braced = p.peek() == '{';
                const value = try p.hex(start, 2, ignore_whitespace);
                if (!braced and value >= 0x80) break :blk .{ .byte = @intCast(value) };
                break :blk .{ .literal = value };
            },
            'u' => .{ .literal = try p.hex(start, 4, ignore_whitespace) },
            'U' => .{ .literal = try p.hex(start, 8, ignore_whitespace) },
            'd', 'D' => .{ .perl = .{ .class = .digit, .negated = c == 'D' } },
            's', 'S' => .{ .perl = .{ .class = .space, .negated = c == 'S' } },
            'w', 'W' => .{ .perl = .{ .class = .word, .negated = c == 'W' } },
            'p', 'P' => .{ .unicode = try p.unicodeClass(start, c == 'P', ignore_whitespace) },
            'A' => .{ .assertion = .start_text },
            'z' => .{ .assertion = .end_text },
            'B' => .{ .assertion = .not_word_boundary },
            '<' => .{ .assertion = .word_start },
            '>' => .{ .assertion = .word_end },
            'b' => .{ .assertion = p.wordBoundary(ignore_whitespace) },
            else => blk: {
                // Any other ASCII punctuation, or a space, stands for itself.
                if (c < 0x80 and !std.ascii.isAlphanumeric(c) and c != '<' and c != '>') break :blk .{ .literal = c };
                return p.fail(start, p.at, .escape_unrecognized);
            },
        };
        if (in_class and kind == .assertion) return p.fail(start, p.at, .assertion_in_class);
        return kind;
    }

    /// `\b`, or `\b{start}`, `\b{end}`, `\b{start-half}`, `\b{end-half}`.
    fn wordBoundary(p: *Parser, ignore_whitespace: bool) Ast.Assertion {
        if (p.peek() != '{') return .word_boundary;
        const names = [_]struct { []const u8, Ast.Assertion }{
            .{ "start", .word_start }, .{ "end", .word_end }, .{ "start-half", .word_start_half }, .{ "end-half", .word_end_half },
        };
        const brace = p.at;
        p.at += 1;
        p.skipIgnored(ignore_whitespace);
        var word: [names[2][0].len]u8 = undefined;
        var len: usize = 0;
        while (p.peek()) |c| {
            if (len == word.len or !(std.ascii.isAlphabetic(c) or c == '-')) break;
            word[len] = c;
            len += 1;
            p.at += 1;
            p.skipIgnored(ignore_whitespace);
        }
        if (p.peek() == '}') for (names) |entry| if (std.mem.eql(u8, word[0..len], entry[0])) {
            p.at += 1;
            return entry[1];
        };
        // `\b` then a counted repetition, as `\b{2}`: the brace is the repetition's.
        p.at = brace;
        return .word_boundary;
    }

    /// A code point in hexadecimal: `fixed` digits, or any count in braces.
    fn hex(p: *Parser, start: u32, fixed: u32, ignore_whitespace: bool) Error!u21 {
        var value: u32 = 0;
        p.skipIgnored(ignore_whitespace);
        if (p.peek() == '{') {
            p.at += 1;
            p.skipIgnored(ignore_whitespace);
            var any = false;
            while (p.peek()) |c| {
                if (c == '}') break;
                const d = std.fmt.charToDigit(c, 16) catch return p.fail(start, p.at + 1, .escape_hex_invalid);
                value = value * 16 + d;
                if (value > 0x10ffff) return p.fail(start, p.at + 1, .code_point_invalid);
                any = true;
                p.at += 1;
                p.skipIgnored(ignore_whitespace);
            }
            if (p.atEnd() or !any) return p.fail(start, p.at, .escape_hex_invalid);
            p.at += 1;
        } else {
            var n: u32 = 0;
            while (n < fixed) : (n += 1) {
                p.skipIgnored(ignore_whitespace);
                const c = p.peek() orelse return p.fail(start, p.at, .escape_hex_invalid);
                const d = std.fmt.charToDigit(c, 16) catch return p.fail(start, p.at + 1, .escape_hex_invalid);
                value = value * 16 + d;
                p.at += 1;
            }
            if (value > 0x10ffff) return p.fail(start, p.at, .code_point_invalid);
        }
        if (value >= 0xd800 and value <= 0xdfff) return p.fail(start, p.at, .code_point_invalid);
        return @intCast(value);
    }

    /// After `\p` or `\P`: one letter, or a name in braces, `=`, `:` or `!=` before a value.
    fn unicodeClass(p: *Parser, start: u32, negated: bool, ignore_whitespace: bool) Error!Ast.Unicode {
        p.skipIgnored(ignore_whitespace);
        if (p.peek() != '{') {
            const c = p.peek() orelse return p.fail(start, p.at, .unicode_class_invalid);
            if (!std.ascii.isAlphabetic(c)) return p.fail(start, p.at + 1, .unicode_class_invalid);
            p.at += 1;
            return .{ .name = p.pattern[p.at - 1 .. p.at], .value = null, .negated = negated };
        }
        p.at += 1;
        const body = try p.classBody(ignore_whitespace);
        if (p.atEnd()) return p.fail(start, p.at, .unicode_class_invalid);
        p.at += 1;
        if (std.mem.find(u8, body, "!=")) |i| {
            if (i == 0 or i + 2 == body.len) return p.fail(start, p.at, .unicode_class_invalid);
            return .{ .name = body[0..i], .value = body[i + 2 ..], .negated = !negated };
        }
        if (std.mem.findAny(u8, body, "=:")) |i| {
            if (i == 0 or i + 1 == body.len) return p.fail(start, p.at, .unicode_class_invalid);
            return .{ .name = body[0..i], .value = body[i + 1 ..], .negated = negated };
        }
        if (body.len == 0) return p.fail(start, p.at, .unicode_class_invalid);
        return .{ .name = body, .value = null, .negated = negated };
    }

    /// What stands before the `}` of a `\p{...}`, or before the pattern's end: the pattern's own
    /// bytes, or under `x` a copy without what is ignored.
    fn classBody(p: *Parser, ignore_whitespace: bool) Error![]const u8 {
        const start = p.at;
        if (!ignore_whitespace) {
            while (p.peek()) |c| : (p.at += 1) if (c == '}') break;
            return p.pattern[start..p.at];
        }
        var kept: std.ArrayList(u8) = .empty;
        p.skipIgnored(true);
        while (p.peek()) |c| {
            if (c == '}') break;
            try kept.append(p.arena, c);
            p.at += 1;
            p.skipIgnored(true);
        }
        return kept.items;
    }

    /// One class level being read: its items so far, and the operation they are the
    /// right-hand side of, if any.
    const Level = struct {
        start: u32,
        negated: bool,
        items: std.ArrayList(Ast.ClassItem) = .empty,
        /// The union before an operator, and the operator, while its right side is read.
        lhs: ?Ast.ItemSlice = null,
        op: @FieldType(Ast.Operation, "op") = .intersection,
    };

    /// `[...]`, its nested classes read with an explicit stack.
    fn class(p: *Parser, ignore_whitespace: bool) Error!Ast.Bracketed {
        var levels: std.ArrayList(Level) = .empty;
        try p.openLevel(&levels, ignore_whitespace);
        while (true) {
            const level = &levels.items[levels.items.len - 1];
            p.skipIgnored(ignore_whitespace);
            const at = p.at;
            const c = p.peek() orelse return p.fail(levels.items[0].start, p.at, .unclosed_class);
            if (c == ']') {
                p.at += 1;
                const done = try p.closeLevel(level);
                _ = levels.pop();
                if (levels.items.len == 0) return done;
                const parent = &levels.items[levels.items.len - 1];
                try parent.items.append(p.arena, .{ .nested = done });
                continue;
            }
            if (p.startsWith("&&") or p.startsWith("--") or p.startsWith("~~")) {
                const op: @FieldType(Ast.Operation, "op") = switch (c) {
                    '&' => .intersection,
                    '-' => .difference,
                    else => .symmetric_difference,
                };
                p.at += 2;
                try p.combine(level);
                level.lhs = try p.flush(level);
                level.op = op;
                continue;
            }
            if (c == '[') {
                if (try p.asciiClass()) |ascii| {
                    try level.items.append(p.arena, .{ .ascii = ascii });
                    continue;
                }
                if (levels.items.len >= p.limits.nesting.widen(usize)) return p.tooLarge(at, .nesting_too_deep);
                try p.openLevel(&levels, ignore_whitespace);
                continue;
            }
            const first = try p.classAtom(ignore_whitespace);
            const first_end = p.at;
            p.skipIgnored(ignore_whitespace);
            if (p.peek() == '-' and p.joinsRange(ignore_whitespace)) {
                p.at += 1;
                p.skipIgnored(ignore_whitespace);
                const end_at = p.at;
                // `joinsRange` read into a comment, which can run to the pattern's end.
                if (p.atEnd()) return p.fail(levels.items[0].start, p.at, .unclosed_class);
                const last = try p.classAtom(ignore_whitespace);
                const low = rangeEnd(first) orelse return p.fail(at, first_end, .class_range_bad_end);
                const high = rangeEnd(last) orelse return p.fail(end_at, p.at, .class_range_bad_end);
                if (high < low) return p.fail(at, p.at, .class_range_out_of_order);
                if (first == .byte or last == .byte) {
                    try level.items.append(p.arena, .{ .hex_range = .{ .ends = .{ low, high }, .hex = .{ first == .byte, last == .byte } } });
                } else try level.items.append(p.arena, .{ .range = .{ low, high } });
                continue;
            }
            try level.items.append(p.arena, first);
        }
    }

    /// A class item as the end of a range, if it can be one.
    fn rangeEnd(item: Ast.ClassItem) ?u21 {
        return switch (item) {
            .literal => |cp| cp,
            .byte => |b| b,
            else => null,
        };
    }

    /// Whether the `-` at the cursor is `a-z`'s: not one that ends the class or begins an operator.
    /// Under `x` a comment after it counts by what the comment says, as regex-syntax's
    /// `peek_space` reads it: `[a- # z next` goes on to a range, `[a- # ] next` does not.
    fn joinsRange(p: *Parser, ignore_whitespace: bool) bool {
        const at = p.at;
        defer p.at = at;
        p.at += 1;
        if (ignore_whitespace) {
            p.skipWhitespace();
            if (p.peek() == '#') {
                p.at += 1;
                p.skipWhitespace();
            }
        }
        const c = p.peek() orelse return false;
        return c != ']' and c != '-';
    }

    /// A class from its `[`: whether it is negated, and what stands for itself only there, every
    /// `-` in a row, or where there is none a `]`.
    fn openLevel(p: *Parser, levels: *std.ArrayList(Level), ignore_whitespace: bool) Error!void {
        var level: Level = .{ .start = p.at, .negated = false };
        p.at += 1;
        p.skipIgnored(ignore_whitespace);
        if (p.peek() == '^') {
            p.at += 1;
            p.skipIgnored(ignore_whitespace);
            level.negated = true;
        }
        while (p.peek() == '-') {
            p.at += 1;
            p.skipIgnored(ignore_whitespace);
            try level.items.append(p.arena, .{ .literal = '-' });
        }
        if (level.items.items.len == 0 and p.peek() == ']') {
            p.at += 1;
            try level.items.append(p.arena, .{ .literal = ']' });
        }
        try levels.append(p.arena, level);
    }

    /// The items read so far, appended to the class items, as their slice.
    fn flush(p: *Parser, level: *Level) Error!Ast.ItemSlice {
        const slice: Ast.ItemSlice = .{ .start = @intCast(p.class_items.items.len), .len = @intCast(level.items.items.len) };
        try p.class_items.appendSlice(p.arena, level.items.items);
        level.items.clearRetainingCapacity();
        return slice;
    }

    /// An operation pending on `level`, folded with what was read since into one item.
    fn combine(p: *Parser, level: *Level) Error!void {
        const lhs = level.lhs orelse return;
        const rhs = try p.flush(level);
        try level.items.append(p.arena, .{ .operation = .{ .op = level.op, .lhs = lhs, .rhs = rhs } });
        level.lhs = null;
    }

    fn closeLevel(p: *Parser, level: *Level) Error!Ast.Bracketed {
        try p.combine(level);
        if (level.items.items.len == 0) return p.fail(level.start, p.at, .empty_class);
        return .{ .negated = level.negated, .items = try p.flush(level) };
    }

    /// `[:name:]` or `[:^name:]` at the cursor, taken; null where the `[` is something else. It
    /// reads no further than the letters that would be the name: a class may hold many `[:`.
    fn asciiClass(p: *Parser) Error!?Ast.Ascii {
        if (!p.startsWith("[:")) return null;
        const rest = p.pattern[p.at + 2 ..];
        const negated = std.mem.startsWith(u8, rest, "^");
        const from: usize = @intFromBool(negated);
        var to = from;
        while (to < rest.len and std.ascii.isAlphabetic(rest[to])) to += 1;
        if (!std.mem.startsWith(u8, rest[to..], ":]")) return null;
        const class_kind = std.meta.stringToEnum(Ast.AsciiClass, rest[from..to]) orelse return null;
        p.at += @intCast(2 + to + 2);
        return .{ .class = class_kind, .negated = negated };
    }

    /// One item of a class: a literal (escaped or not), a Perl or Unicode class.
    fn classAtom(p: *Parser, ignore_whitespace: bool) Error!Ast.ClassItem {
        if (p.peek() == '\\') {
            return switch (try p.escape(true, ignore_whitespace)) {
                .literal => |cp| .{ .literal = cp },
                .byte => |b| .{ .byte = b },
                .perl => |perl| .{ .perl = perl },
                .unicode => |unicode| .{ .unicode = unicode },
                else => aegis.assert.never("in a class, escape gives a literal or a class"),
            };
        }
        return .{ .literal = try p.take() };
    }
};
