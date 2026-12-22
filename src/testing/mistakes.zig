//! A program that makes one mistake in a call, for the suite to see it stopped: a failed
//! assertion ends the process, so each is made in a process of its own. Its argument names the
//! mistake. Stopped, it writes the assertion's message to standard error and exits with 100; it
//! exits with 0 only where nothing stopped it.
//!
//! The build compiles it and names its path to the suite (`mistakes_test.zig`).
const std = @import("std");
const spectra = @import("spectra");
const Regex = spectra.Regex;
const Set = spectra.Set;

/// The message alone, with no stack trace, on every backend.
pub const panic = std.debug.FullPanic(stopped);

fn stopped(message: []const u8, _: ?usize) noreturn {
    std.debug.print("{s}", .{message});
    std.process.exit(100);
}

const Mistake = enum {
    span_is_match,
    span_find,
    span_backward,
    span_captures,
    span_find_all,
    span_set_is_match,
    span_set_matches,
    span_set_first,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.OneMistakeRequired;
    const mistake = std.meta.stringToEnum(Mistake, args[1]) orelse return error.UnknownMistake;
    var re = try Regex.compile(init.gpa, "(a)b", .{});
    defer re.deinit();
    var cache = try re.cache(init.gpa);
    defer cache.deinit();
    var set = try Set.compile(init.gpa, &.{ "a", "b" }, .{});
    defer set.deinit();
    var set_cache = try set.cache(init.gpa);
    defer set_cache.deinit();
    var matched = try set.patterns(init.gpa);
    defer matched.deinit();
    var groups: [2]?Regex.Span = undefined;
    const past: Regex.SearchOptions = .{ .span = .{ .start = 1, .end = 4 } };
    switch (mistake) {
        .span_is_match => _ = try re.isMatch(&cache, "abc", past),
        .span_find => _ = try re.find(&cache, "abc", past),
        .span_backward => _ = try re.find(&cache, "abc", .{ .span = .{ .start = 2, .end = 1 } }),
        .span_captures => _ = try re.captures(&cache, "abc", &groups, past),
        // Refused where it is given, before a match is asked for.
        .span_find_all => _ = re.findAll(&cache, "abc", past),
        .span_set_is_match => _ = try set.isMatch(&set_cache, "abc", past),
        .span_set_matches => _ = try set.matches(&set_cache, "abc", &matched, past),
        .span_set_first => _ = try set.first(&set_cache, "abc", past),
    }
}
