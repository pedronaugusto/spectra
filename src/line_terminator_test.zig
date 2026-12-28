//! `Syntax.line_terminator`: what `.`, `^` and `$` take a line's end for, on every engine path; where
//! the byte is refused; and regex's own cases of it.
const std = @import("std");
const shakedown = @import("shakedown");
const regex_suite = @import("regex_suite");
const strand = @import("strand");
const backtrack = @import("testing/backtrack.zig");
const grammar = @import("testing/grammar.zig");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");
const Syntax = @import("Syntax.zig");
const Limits = @import("Limits.zig");
const testing = std.testing;
const expect = shakedown.expect;
const gpa = testing.allocator;

/// The PikeVM alone.
const pikevm_alone: Limits = .{ .lazy_dfa = .fromRaw(0), .backtrack = .fromRaw(0), .onepass = .fromRaw(0) };

fn expectAll(pattern: []const u8, syntax: Syntax, haystack: []const u8, want: []const Regex.Span) !void {
    for ([_]Limits{ .{}, pikevm_alone }) |limits| {
        var re = try Regex.compile(gpa, pattern, .{ .syntax = syntax, .limits = limits });
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        errdefer std.debug.print("/{s}/ on {any}\n", .{ pattern, haystack });
        var spans = re.findAll(&cache, haystack, .{});
        for (want) |w| try expect.equal(@as(?Regex.Span, w), try spans.next());
        try expect.equal(null, try spans.next());
        // The groups come from the one-pass DFA or the backtracker where there is one.
        var groups = re.findAll(&cache, haystack, .{});
        for (want) |w| try expect.equal(@as(?Regex.Span, w), (try groups.nextCaptures()).?[0]);
    }
}

test "lines end where the pattern is told they do: records apart by NUL, a line feed among their bytes" {
    const nul: Syntax = .{ .line_terminator = 0, .multi_line = true };
    try expectAll("^.+$", nul, "a\nb\x00c\x00", &.{ .{ .start = 0, .end = 3 }, .{ .start = 4, .end = 5 } });
    try expectAll("^$", nul, "\x00\n", &.{.{ .start = 0, .end = 0 }});
    try expectAll("(b)$", nul, "b\nb\x00", &.{.{ .start = 2, .end = 3 }});
    // `s` takes it, and `R` keeps its own two.
    try expectAll("(?s).+", nul, "a\x00b", &.{.{ .start = 0, .end = 3 }});
    try expectAll("(?R)^.$", nul, "\x00\r\na", &.{ .{ .start = 0, .end = 1 }, .{ .start = 3, .end = 4 } });
    // Both in one pattern, where a byte would be two things to the lazy DFA.
    try expectAll("(?R:^)a(?-R:$)", nul, "\na\x00\x00a\n", &.{.{ .start = 1, .end = 2 }});
}

test "a set's lines end where its patterns are told" {
    var set = try Set.compile(gpa, &.{ "^a$", "^b.b$" }, .{ .syntax = .{ .line_terminator = ';', .multi_line = true } });
    defer set.deinit();
    var cache = try set.cache(gpa);
    defer cache.deinit();
    var it = set.findAll(&cache, "a;b\nb;a\n", .{});
    try expect.equal(Set.Span{ .start = 0, .end = 1 }, (try it.next()).?.span);
    try expect.equal(Set.Span{ .start = 2, .end = 5 }, (try it.next()).?.span);
    try expect.equal(null, try it.next());
}

test "a line's end that is a word byte beside a word boundary, or beside R's own, leaves no lazy DFA" {
    const word: Syntax = .{ .line_terminator = 'Z', .multi_line = true };
    for ([_]struct { pattern: []const u8, syntax: Syntax, dfa: bool }{
        .{ .pattern = "^a$", .syntax = word, .dfa = true },
        .{ .pattern = "^\\ba", .syntax = word, .dfa = false },
        // Neither `^` nor `$` reads it here.
        .{ .pattern = "\\ba.", .syntax = word, .dfa = true },
        .{ .pattern = "^\\ba", .syntax = .{ .line_terminator = ';', .multi_line = true }, .dfa = true },
        .{ .pattern = "(?R:^)a$", .syntax = .{ .line_terminator = ';', .multi_line = true }, .dfa = false },
    }) |case| {
        var re = try Regex.compile(gpa, case.pattern, .{ .syntax = case.syntax });
        defer re.deinit();
        errdefer std.debug.print("/{s}/\n", .{case.pattern});
        try expect.equal(case.dfa, re.engines().lazy_dfa);
    }
}

test "a line's end no pattern can mean is refused by name" {
    var d: Regex.Diagnostics = .{};
    try expect.failure(error.Invalid, Regex.compile(gpa, "a", .{ .syntax = .{ .line_terminator = 0xff }, .diagnostics = &d }));
    try expect.equal(.line_terminator_invalid, d.reason);
    // Over any bytes it is one, but not to a `.` that takes code points: the `.` is named.
    try expect.failure(error.Invalid, Regex.compile(gpa, "a.", .{ .syntax = .{ .line_terminator = 0xff, .utf8 = false }, .diagnostics = &d }));
    try expect.equal(.line_terminator_invalid, d.reason);
    try expect.equal(1, d.span.start);
    try expectAll("a(?-u:.)", .{ .line_terminator = 0xff, .utf8 = false }, "a\xffa\xfe", &.{.{ .start = 2, .end = 4 }});
    try expect.failure(error.Invalid, Regex.compile(gpa, "a", .{ .syntax = .{ .dialect = .ecmascript, .line_terminator = 0 }, .diagnostics = &d }));
    try expect.equal(.syntax_not_in_dialect, d.reason);
}

test "regex's own cases of a line terminator" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const a = state.allocator();
    var ran: usize = 0;
    for (regex_suite.files) |file| {
        const doc = try strand.toml.parseLeaky(strand.toml.Value, a, file.bytes, .{});
        const tests = (doc.get("test") orelse continue).array;
        for (tests) |t| {
            const given = (t.get("line-terminator") orelse continue).string;
            const line = try bytes(a, given);
            if (std.mem.eql(u8, line, "\n")) continue;
            ran += 1;
            errdefer std.debug.print("{s}/{s}\n", .{ file.name, t.get("name").?.string });
            const syntax: Syntax = .{ .line_terminator = line[0], .utf8 = if (t.get("utf8")) |v| v.boolean else true };
            const haystack = try bytes(a, t.get("haystack").?.string);
            const options: Regex.SearchOptions = .{
                .span = if (t.get("bounds")) |b| spanOf(b) else null,
                .anchored = if (t.get("anchored")) |v| (if (v.boolean) .start else .no) else .no,
            };
            for ([_]Limits{ .{}, pikevm_alone }) |limits| {
                var re = try Regex.compile(gpa, t.get("regex").?.string, .{ .syntax = syntax, .limits = limits });
                defer re.deinit();
                var cache = try re.cache(gpa);
                defer cache.deinit();
                var it = re.findAll(&cache, haystack, options);
                for (t.get("matches").?.array) |m| try expect.equal(@as(?Regex.Span, spanOf(m)), try it.next());
                try expect.equal(null, try it.next());
            }
        }
    }
    // Every one the suite passes over (regex_suite_test.zig), but none more.
    try expect.equal(11, ran);
}

fn spanOf(v: strand.toml.Value) Regex.Span {
    return .{ .start = @intCast(v.array[0].integer), .end = @intCast(v.array[1].integer) };
}

/// The bytes of a text of the suite, whose `\xNN` stand for themselves.
fn bytes(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        if (std.mem.startsWith(u8, text[at..], "\\x")) {
            try out.append(a, try std.fmt.parseInt(u8, text[at + 2 ..][0..2], 16));
            at += 4;
        } else if (std.mem.startsWith(u8, text[at..], "\\r")) {
            try out.append(a, '\r');
            at += 2;
        } else if (std.mem.startsWith(u8, text[at..], "\\n")) {
            try out.append(a, '\n');
            at += 2;
        } else {
            try out.append(a, text[at]);
            at += 1;
        }
    }
    return out.items;
}

/// Any pattern, read with any line end: the same matches with every engine it has, on the PikeVM
/// alone, and in the test backtracker.
fn anyLine(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    var pattern: std.ArrayList(u8) = .empty;
    try grammar.write(s, &pattern, a, 3);
    const lines = [_]u8{ 0, ';', 'b', '\r', ' ' };
    const line = lines[shakedown.gen.intRange(s, usize, 0, lines.len - 1)];
    const unicode = shakedown.gen.boolean(s);
    // A `.` that takes one byte is refused where a match must be UTF-8.
    const syntax: Syntax = .{ .line_terminator = line, .multi_line = true, .unicode = unicode, .utf8 = unicode };
    var haystack: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(s, usize, 0, 12)) |_| {
        const units = [_]u8{ 'a', 'b', '\n', line, line };
        try haystack.append(a, units[shakedown.gen.intRange(s, usize, 0, units.len - 1)]);
    }
    const h = haystack.items;
    case.note("/{s}/ lines end in {d}, on {any}", .{ pattern.items, line, h });
    var re = Regex.compile(case.gpa, pattern.items, .{ .syntax = syntax }) catch |err| switch (err) {
        error.TooLarge => return,
        else => return err,
    };
    defer re.deinit();
    var alone = try Regex.compile(case.gpa, pattern.items, .{ .syntax = syntax, .limits = pikevm_alone, .prefilter = false });
    defer alone.deinit();
    var cache = try re.cache(case.gpa);
    defer cache.deinit();
    var alone_cache = try alone.cache(case.gpa);
    defer alone_cache.deinit();
    const slots = try a.alloc(?usize, re.nfa.slots());
    const end = try backtrack.search(a, &re.nfa, h, .{ .start = 0, .end = h.len }, false, slots);
    const want: ?Regex.Span = if (end) |e| .{ .start = slots[0].?, .end = e } else null;
    try expect.equal(want, try re.find(&cache, h, .{}));
    try expect.equal(want, try alone.find(&alone_cache, h, .{}));
    const groups = try re.captures(&cache, h, .{});
    try expect.equal(want == null, groups == null);
    if (groups) |got| for (got, 0..) |g, i| {
        try expect.equal(@as(?Regex.Span, if (slots[2 * i]) |start| .{ .start = start, .end = slots[2 * i + 1].? } else null), g);
    };
}

test "fuzz: with any line end, every engine finds what the backtracker finds" {
    try shakedown.check(gpa, {}, anyLine, .{ .cases = 3000, .seed = 0x71e });
}
