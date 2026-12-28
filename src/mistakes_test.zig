//! The calls that are a caller's mistake, stopped in every build: each made by a program of its
//! own (`testing/mistakes.zig`), which must say why it stopped.
const std = @import("std");
const programs = @import("test_programs");
const expect = @import("shakedown").expect;
const testing = std.testing;

fn stops(mistake: []const u8, why: []const u8) !void {
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ programs.mistakes, mistake } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    errdefer std.debug.print("{s}: {any}: {s}\n", .{ mistake, result.term, result.stderr });
    try expect.equal(std.process.Child.Term{ .exited = 100 }, result.term);
    try testing.expectEqualStrings(why, result.stderr);
}

test "a span outside the haystack is refused" {
    const mistakes = [_][]const u8{
        "span_is_match", "span_find",         "span_backward",    "span_captures",
        "span_find_all", "span_set_is_match", "span_set_matches", "span_set_first",
    };
    for (mistakes) |mistake| try stops(mistake, "a search's span lies inside the haystack");
}

test "a cache serves one iteration at a time" {
    const mistakes = [_][]const u8{
        "iteration_find",        "iteration_is_match",     "iteration_captures", "iteration_other",
        "iteration_split",       "iteration_split_groups", "iteration_replace",  "iteration_set",
        "iteration_overlapping",
    };
    for (mistakes) |mistake| try stops(mistake, "a cache serves one iteration at a time");
}

test "a cache serves the pattern it was made for, and no other of its shape" {
    const mistakes = [_][]const u8{
        "cache_is_match", "cache_find",    "cache_captures",   "cache_find_all",
        "cache_split",    "cache_replace", "cache_lookaround",
    };
    for (mistakes) |mistake| try stops(mistake, "a cache searches the pattern it was made for");
    try stops("cache_automaton", "a cache steps the automaton it was made for");
}

test "a set's cache, patterns and matches are its own, and no other set's of the same patterns" {
    try stops("cache_set", "a cache searches the set it was made for");
    try stops("patterns_set", "a pattern set is filled by the set it was made for");
    try stops("match_set", "a match is read against the set that found it");
}

test "a set's groups are asked of a set that keeps them, for the haystack the match was found in" {
    try stops("groups_none", "a set gives groups where it was compiled with them");
    try stops("groups_haystack", "a match is read against the haystack it was found in");
}

test "a stream takes one piece at a time, none after the last, and gives what it was asked to keep" {
    try stops("stream_piece", "a piece is searched to its end before the next is fed");
    try stops("stream_finished", "nothing follows the last piece");
    try stops("stream_text", "a match's text is kept where the options ask it");
}

test "fields read the groups of the pattern they were held to" {
    try stops("fields_groups", "a match's groups are of the pattern its fields are");
}
