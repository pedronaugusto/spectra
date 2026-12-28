//! Typed groups: what each field takes, what is refused, and that the check at compile time never
//! refuses a name the pattern has.
const std = @import("std");
const shakedown = @import("shakedown");
const fields_zig = @import("fields.zig");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");
const Fields = fields_zig.Fields;
const testing = std.testing;
const expect = shakedown.expect;
const gpa = testing.allocator;

const Level = enum { info, warn };

/// A share written in percent.
const Share = struct {
    hundredths: u8,

    pub fn parse(bytes: []const u8) error{Past}!Share {
        const n = std.fmt.parseInt(u8, bytes, 10) catch return error.Past;
        return if (n > 100) error.Past else .{ .hundredths = n };
    }
};

const Line = struct {
    level: Level,
    code: ?u16,
    took: f32,
    share: Share,
    text: []const u8,
    place: Regex.Span,
};
const line_pattern = "(?<level>\\w+) (?:(?P<code>\\d+) )?(?<took>[\\d.]+)s (?<share>\\d+)% (?<text>(?<place>\\w+).*)";

test "each field takes the group of its name" {
    var re = try Regex.compile(gpa, line_pattern, .{});
    defer re.deinit();
    const fields: Fields(Line, line_pattern) = try .of(&re);
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const whole = "warn 404 0.5s 12% not found";
    const got = try fields.read(whole, (try re.captures(&cache, whole, .{})).?);
    try expect.equal(Level.warn, got.level);
    try expect.equal(@as(?u16, 404), got.code);
    try expect.equal(@as(f32, 0.5), got.took);
    try expect.equal(12, got.share.hundredths);
    try testing.expectEqualStrings("not found", got.text);
    try expect.equal(Regex.Span{ .start = 18, .end = 21 }, got.place);
    const without = "info 2s 0% ok";
    try expect.equal(null, (try fields.read(without, (try re.captures(&cache, without, .{})).?)).code);
    // No tag, past 16 bits, no float, and what `parse` refuses.
    for ([_][]const u8{ "error 1 1s 1% x", "info 70000 1s 1% x", "info 1 1.2.3s 1% x", "info 1 1s 101% x" }) |bad| {
        try expect.failure(error.GroupInvalid, fields.read(bad, (try re.captures(&cache, bad, .{})).?));
    }
}

test "a group that took no part is refused where its field is not optional" {
    var re = try Regex.compile(gpa, "(?<a>x)|(?<b>y)", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const fields: Fields(struct { a: []const u8 }, null) = try .of(&re);
    try expect.failure(error.GroupAbsent, fields.read("y", (try re.captures(&cache, "y", .{})).?));
}

test "a name the pattern has not is found by of, where it is not known at compile time" {
    var re = try Regex.compile(gpa, "(?<a>x)", .{});
    defer re.deinit();
    try expect.failure(error.UnknownGroup, Fields(struct { a: []const u8, b: []const u8 }, null).of(&re));
}

test "of several ECMAScript groups of one name, the one that took part" {
    const pattern = "(?<year>\\d{4})-\\d\\d|\\d\\d/(?<year>\\d{4})";
    var re = try Regex.compile(gpa, pattern, .{ .syntax = .{ .dialect = .ecmascript } });
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const fields: Fields(struct { year: u16 }, pattern) = try .of(&re);
    for ([_][]const u8{ "2026-12", "12/2026" }) |haystack| {
        try expect.equal(2026, (try fields.read(haystack, (try re.captures(&cache, haystack, .{})).?)).year);
    }
}

test "a set's matches and a stream's are read the same" {
    var set = try Set.compile(gpa, &.{ "[a-z]+", "(?<n>\\d+)" }, .{ .groups = true });
    defer set.deinit();
    var cache = try set.cache(gpa);
    defer cache.deinit();
    var it = set.findAll(&cache, "ab 12", .{});
    _ = try it.next();
    const m = (try it.next()).?;
    const Number = struct { n: u8, place: ?Regex.Span = null };
    try expect.failure(error.UnknownGroup, Fields(Number, null).ofSet(&set, set.pattern(m)));
    const fields: Fields(struct { n: u8 }, null) = try .ofSet(&set, set.pattern(m));
    try expect.equal(12, (try fields.read("ab 12", set.groups(&cache, "ab 12", m))).n);

    const pattern = "#(?<n>\\d+)";
    var re = try Regex.compile(gpa, pattern, .{});
    defer re.deinit();
    const numbered: Fields(struct {
        n: u8,
    }, pattern) = try .of(&re);
    var s = try re.stream(gpa, .{ .text = true, .groups = true });
    defer s.deinit();
    try s.feed("ab #1");
    try expect.equal(null, try s.next());
    try s.feed("2");
    s.finish();
    _ = (try s.next()).?;
    try expect.equal(12, (try numbered.readText(s.text(), s.groups())).n);
}

test "a group's opening is told from an escaped one, and a name written with an escape is left to of" {
    try testing.expect(fields_zig.mayName("a(?<b>c)", "b"));
    try testing.expect(fields_zig.mayName("a(?P<b>c)", "b"));
    try testing.expect(fields_zig.mayName("\\\\(?<b>c)", "b"));
    try testing.expect(!fields_zig.mayName("\\(?<b>c)", "b"));
    try testing.expect(!fields_zig.mayName("(?<bb>c)(?<=b>)", "b"));
    try testing.expect(!fields_zig.mayName("(b)(?<b", "b"));
    // `(?<\u0062>c)` names `b` in ECMAScript.
    try testing.expect(fields_zig.mayName("(?<\\u0062>c)", "b"));
    try testing.expect(!fields_zig.mayName("", "b"));
    try testing.expect(!fields_zig.mayName("(", "b"));
}

test "a named group whose opening holds what x ignores is no refusal" {
    const pattern = "(?x) ( ?<n>\\d+ ) ( # why (?\n\u{a0}?P<unit>[a-z]+ )";
    var re = try Regex.compile(gpa, pattern, .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const fields: Fields(struct { n: u8, unit: []const u8 }, pattern) = try .of(&re);
    const got = try fields.read("12kg", (try re.captures(&cache, "12kg", .{})).?);
    try expect.equal(12, got.n);
    try testing.expectEqualStrings("kg", got.unit);
    try testing.expect(!fields_zig.mayName(pattern, "kind"));
}
