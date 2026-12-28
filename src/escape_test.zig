//! `escape`: its one spelling, that it matches its text alone in every dialect and under every
//! flag, and what it refuses.
const std = @import("std");
const shakedown = @import("shakedown");
const escape = @import("syntax/escape.zig").escape;
const Regex = @import("Regex.zig");
const Syntax = @import("Syntax.zig");
const testing = std.testing;
const expect = shakedown.expect;
const gpa = testing.allocator;

fn expectEscaped(want: []const u8, text: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try escape(&out.writer, text);
    try testing.expectEqualStrings(want, out.written());
}

test "what a pattern reads as more than itself is escaped, and the rest stands" {
    try expectEscaped("", "");
    try expectEscaped("abc_09", "abc_09");
    try expectEscaped("\\^\\$\\\\\\.\\*\\+\\?\\(\\)\\[\\]\\{\\}\\|", "^$\\.*+?()[]{}|");
    try expectEscaped("a\\x2db\\x26\\x26c", "a-b&&c");
    try expectEscaped("\\x20\\x09\\x0a\\x00\\x7f\\x23\\x2f", " \t\n\x00\x7f#/");
    try expectEscaped("caf\u{e9}\u{1f600}", "caf\u{e9}\u{1f600}");
    // White_Space past ASCII, which `x` skips.
    try expectEscaped("\\u0085\\u00a0\\u2028\\u3000", "\u{85}\u{a0}\u{2028}\u{3000}");
}

test "a text that is not UTF-8 is refused, and nothing of it written" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for ([_][]const u8{ "\xff", "ab\xc3", "a\xed\xa0\x80" }) |text| {
        try expect.failure(error.InvalidUtf8, escape(&out.writer, text));
        try expect.equal(0, out.written().len);
    }
}

test "a writer with no room says so" {
    var buffer: [3]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try expect.failure(error.WriteFailed, escape(&out, "a.b"));
}

/// Every way a pattern of either dialect may be read that changes what a character means.
const syntaxes = [_]Syntax{
    .{},
    .{ .ignore_whitespace = true },
    .{ .unicode = false },
    .{ .utf8 = false, .unicode = false },
    .{ .swap_greed = true, .multi_line = true, .dot_matches_new_line = true },
    .{ .dialect = .ecmascript, .unicode = false },
    .{ .dialect = .ecmascript },
    .{ .dialect = .ecmascript, .unicode_sets = true },
};

fn anyText(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var state: std.heap.ArenaAllocator = .init(case.gpa);
    defer state.deinit();
    const a = state.allocator();
    var text: std.ArrayList(u8) = .empty;
    const wide = [_][]const u8{ "\u{85}", "\u{a0}", "\u{e9}", "\u{2028}", "\u{3000}", "\u{1f600}", "\\Q", "&&", "--", "(?" };
    for (0..shakedown.gen.intRange(s, usize, 0, 8)) |_| {
        if (shakedown.gen.intRange(s, u8, 0, 3) == 0) {
            try text.appendSlice(a, wide[shakedown.gen.intRange(s, usize, 0, wide.len - 1)]);
        } else try text.append(a, shakedown.gen.intRange(s, u8, 0, 0x7f));
    }
    const syntax = syntaxes[shakedown.gen.intRange(s, usize, 0, syntaxes.len - 1)];
    case.note("{any} as {any}", .{ text.items, syntax });
    var pattern: std.Io.Writer.Allocating = .init(a);
    try escape(&pattern.writer, text.items);
    try testing.expect(pattern.written().len <= 4 * text.items.len);
    var re = try Regex.compile(case.gpa, pattern.written(), .{ .syntax = syntax });
    defer re.deinit();
    var cache = try re.cache(case.gpa);
    defer cache.deinit();
    // The text itself, whole, and nothing with a character more, less or other.
    const whole: Regex.SearchOptions = .{ .anchored = .both };
    try testing.expect(try re.isMatch(&cache, text.items, whole));
    const longer = try std.mem.concat(a, u8, &.{ text.items, "a" });
    try testing.expect(!try re.isMatch(&cache, longer, whole));
    if (text.items.len == 0) return;
    var cut = text.items.len - 1;
    while (text.items[cut] & 0xc0 == 0x80) cut -= 1;
    try testing.expect(!try re.isMatch(&cache, text.items[0..cut], whole));
    const other = try std.mem.concat(a, u8, &.{ text.items[0..cut], if (text.items[cut] == 'q') "z" else "q" });
    try testing.expect(!try re.isMatch(&cache, other, whole));
}

test "fuzz: an escaped text matches itself and no other, in either dialect under any flags" {
    try shakedown.check(gpa, {}, anyText, .{ .cases = 2000, .seed = 0xe5c });
}

test "an escaped text in a class is its characters" {
    var pattern: std.Io.Writer.Allocating = .init(gpa);
    defer pattern.deinit();
    try pattern.writer.writeAll("[");
    try escape(&pattern.writer, "^a-c]&&");
    try pattern.writer.writeAll("]");
    for (syntaxes) |syntax| {
        var re = try Regex.compile(gpa, pattern.written(), .{ .syntax = syntax });
        defer re.deinit();
        var cache = try re.cache(gpa);
        defer cache.deinit();
        for ([_][]const u8{ "^", "a", "-", "c", "]", "&" }) |in| try testing.expect(try re.isMatch(&cache, in, .{}));
        for ([_][]const u8{ "b", "[", "\\", "x" }) |out| try testing.expect(!try re.isMatch(&cache, out, .{}));
    }
}
