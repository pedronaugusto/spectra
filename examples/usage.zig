const std = @import("std");
const spectra = @import("spectra");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // --- README:usage ---
    // Compiled once, searched by any number of threads, each with a cache of its own.
    var re = try spectra.Regex.compile(gpa, "(\\w+)@(\\w+)\\.com", .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const haystack = "write to ann@example.com or bob@test.com";
    std.debug.assert(try re.isMatch(&cache, haystack, .{}));
    const m = (try re.find(&cache, haystack, .{})).?;
    std.debug.assert(std.mem.eql(u8, haystack[m.start..m.end], "ann@example.com"));
    // Each group's span, the whole match first; null where a group took no part. They live in the
    // cache until its next search.
    if (try re.captures(&cache, haystack, .{})) |groups| {
        std.debug.assert(std.mem.eql(u8, haystack[groups[2].?.start..groups[2].?.end], "example"));
    }
    // Every match in turn. A search inside the loop takes a cache of its own.
    var it = re.findAll(&cache, haystack, .{});
    var count: usize = 0;
    while (try it.next()) |_| count += 1;
    std.debug.assert(count == 2);
    // --- README:usage ---
    try sets(gpa);
    try typed(gpa);
    try streams(gpa);
    try text(gpa);
    try dialects(gpa);
    try refusals(gpa);
}

fn sets(gpa: std.mem.Allocator) !void {
    // --- README:set ---
    // Many patterns searched in one pass. `groups` keeps what gives a match's groups.
    const kinds = [_][]const u8{ "(?<name>\\w+)\\(", "\"([^\"]*)\"", "\\d+" };
    var set = try spectra.Set.compile(gpa, &kinds, .{ .groups = true });
    defer set.deinit();
    var cache = try set.cache(gpa);
    defer cache.deinit();
    const source = "print(\"on\", 12)";
    var it = set.findAll(&cache, source, .{});
    // Each match says which pattern it is of: here the call, the string, the number.
    var seen: u32 = 0;
    while (try it.next()) |m| : (seen += 1) {
        std.debug.assert(set.pattern(m).raw() == seen);
        if (seen == 0) {
            const name = set.groups(&cache, source, m)[1].?;
            std.debug.assert(std.mem.eql(u8, source[name.start..name.end], "print"));
        }
    }
    std.debug.assert(seen == 3);
    // --- README:set ---
}

fn typed(gpa: std.mem.Allocator) !void {
    // --- README:fields ---
    // Named groups read into a struct. The pattern is known here, so a field it has no group for does
    // not compile.
    const pattern = "(?<level>info|warn) (?:(?<code>\\d+) )?(?<text>.*)";
    const Line = struct { level: enum { info, warn }, code: ?u16, text: []const u8 };
    var re = try spectra.Regex.compile(gpa, pattern, .{});
    defer re.deinit();
    const fields: spectra.Fields(Line, pattern) = try .of(&re);
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const haystack = "warn 404 not found";
    const line = try fields.read(haystack, (try re.captures(&cache, haystack, .{})).?);
    std.debug.assert(line.level == .warn);
    std.debug.assert(line.code.? == 404);
    std.debug.assert(std.mem.eql(u8, line.text, "not found"));
    // --- README:fields ---
}

fn streams(gpa: std.mem.Allocator) !void {
    // --- README:stream ---
    // A haystack that comes a piece at a time. A match may span pieces, and its place counts from the
    // start of the first.
    var re = try spectra.Regex.compile(gpa, "\\bERROR \\d+", .{});
    defer re.deinit();
    var log = try re.stream(gpa, .{ .text = true });
    defer log.deinit();
    const pieces = [_][]const u8{ "ok\nERR", "OR 4", "04\nok" };
    var found: u32 = 0;
    for (pieces, 1..) |piece, n| {
        try log.feed(piece);
        if (n == pieces.len) log.finish();
        while (try log.next()) |m| : (found += 1) {
            std.debug.assert(m.start == 3);
            std.debug.assert(std.mem.eql(u8, log.text(), "ERROR 404"));
        }
    }
    std.debug.assert(found == 1);
    // --- README:stream ---
}

fn text(gpa: std.mem.Allocator) !void {
    // --- README:escape ---
    // A text someone typed, looked for as it is inside a larger pattern.
    var pattern: std.Io.Writer.Allocating = .init(gpa);
    defer pattern.deinit();
    try pattern.writer.writeAll("(?m)^");
    try spectra.escape(&pattern.writer, "a+b (c)");
    var re = try spectra.Regex.compile(gpa, pattern.written(), .{});
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    std.debug.assert(try re.isMatch(&cache, "x\na+b (c)", .{}));
    std.debug.assert(!try re.isMatch(&cache, "aab c", .{}));
    // --- README:escape ---
}

fn dialects(gpa: std.mem.Allocator) !void {
    // --- README:ecmascript ---
    // ECMAScript's dialect, as JSON Schema's `pattern` and JavaScript read it: an iteration
    // that matches empty fails, as ECMA-262 says, so `(|a)+` on "a" is "a", as in V8.
    var re = try spectra.Regex.compile(gpa, "(|a)+", .{ .syntax = .{ .dialect = .ecmascript, .unicode = true } });
    defer re.deinit();
    var cache = try re.cache(gpa);
    defer cache.deinit();
    const m = (try re.find(&cache, "a", .{})).?;
    std.debug.assert(m.start == 0);
    std.debug.assert(m.end == 1);
    // Whether a pattern is valid ECMA-262, whatever spectra runs.
    std.debug.assert(try spectra.ecmascript.validate(gpa, "(?<year>\\d{4})-\\k<year>", "u", .{}));
    // --- README:ecmascript ---
}

fn refusals(gpa: std.mem.Allocator) !void {
    // --- README:refusal ---
    // What spectra cannot run in linear time is refused by name, with where: here an
    // ECMAScript backreference, valid ECMA-262 but not regular.
    var d: spectra.Regex.Diagnostics = .{};
    const got = spectra.Regex.compile(gpa, "(a)\\1", .{ .syntax = .{ .dialect = .ecmascript }, .diagnostics = &d });
    std.debug.assert(got == error.Unsupported);
    std.debug.assert(d.reason == .unsupported_backreference);
    std.debug.assert(d.span.start == 3);
    std.debug.assert(d.span.end == 5);
    // --- README:refusal ---
}
