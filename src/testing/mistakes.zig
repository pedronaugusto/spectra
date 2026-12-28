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
    iteration_find,
    iteration_is_match,
    iteration_captures,
    iteration_other,
    iteration_split,
    iteration_split_groups,
    iteration_replace,
    cache_is_match,
    cache_find,
    cache_captures,
    cache_find_all,
    cache_split,
    cache_replace,
    cache_lookaround,
    cache_automaton,
    cache_set,
    iteration_set,
    iteration_overlapping,
    stream_piece,
    stream_finished,
    stream_text,
    fields_groups,
    patterns_set,
    match_set,
    groups_none,
    groups_haystack,
};

/// A replacement that searches on the cache the matches it replaces come from.
const Searching = struct {
    re: *const Regex,
    cache: *Regex.Cache,

    fn write(context: ?*anyopaque, haystack: []const u8, _: Regex.Groups, _: *std.Io.Writer) std.Io.Writer.Error!void {
        const s: *Searching = @ptrCast(@alignCast(context.?));
        _ = s.re.find(s.cache, haystack, .{}) catch return error.WriteFailed;
    }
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
    var ecma = try Regex.compile(init.gpa, "(a)b", .{ .syntax = .{ .dialect = .ecmascript } });
    defer ecma.deinit();
    var ecma_cache = try ecma.cache(init.gpa);
    defer ecma_cache.deinit();
    var ecma_split = ecma.split(&ecma_cache, "abab", .{});
    var split = re.split(&cache, "abab", .{});
    var each = re.findAll(&cache, "abab", .{});
    var other = re.findAll(&cache, "abab", .{});
    // Two patterns of one shape: their caches differ in nothing but what they were made for.
    var one = try Regex.compile(init.gpa, "[a-m]+[n-z]", .{});
    defer one.deinit();
    var two = try Regex.compile(init.gpa, "[a-m][n-z]+", .{});
    defer two.deinit();
    var one_cache = try one.cache(init.gpa);
    defer one_cache.deinit();
    // The same patterns again, which make a set of its own.
    var again = try Set.compile(init.gpa, &.{ "a", "b" }, .{});
    defer again.deinit();
    var again_cache = try again.cache(init.gpa);
    defer again_cache.deinit();
    const past: Regex.SearchOptions = .{ .span = .{ .start = 1, .end = 4 } };
    switch (mistake) {
        .span_is_match => _ = try re.isMatch(&cache, "abc", past),
        .span_find => _ = try re.find(&cache, "abc", past),
        .span_backward => _ = try re.find(&cache, "abc", .{ .span = .{ .start = 2, .end = 1 } }),
        .span_captures => _ = try re.captures(&cache, "abc", past),
        // Refused where it is given, before a match is asked for.
        .span_find_all => _ = re.findAll(&cache, "abc", past),
        .span_set_is_match => _ = try set.isMatch(&set_cache, "abc", past),
        .span_set_matches => _ = try set.matches(&set_cache, "abc", &matched, past),
        .span_set_first => _ = try set.first(&set_cache, "abc", past),
        .iteration_find => {
            _ = try each.next();
            _ = try re.find(&cache, "abc", .{});
            _ = try each.next();
        },
        .iteration_is_match => {
            _ = try each.next();
            _ = try re.isMatch(&cache, "abc", .{});
            _ = try each.next();
        },
        .iteration_captures => {
            _ = try each.nextCaptures();
            _ = try re.captures(&cache, "abc", .{});
            _ = try each.nextCaptures();
        },
        // The second begins, and the first goes on.
        .iteration_other => {
            _ = try each.next();
            _ = try other.next();
            _ = try each.next();
        },
        .iteration_split => {
            _ = try split.next();
            _ = try re.find(&cache, "abc", .{});
            _ = try split.next();
        },
        // The next piece is the first match's group, which the search replaced.
        .iteration_split_groups => {
            _ = try ecma_split.next();
            _ = try ecma.captures(&ecma_cache, "xab", .{});
            _ = try ecma_split.next();
        },
        .iteration_replace => {
            var searching: Searching = .{ .re = &re, .cache = &cache };
            var out: std.Io.Writer.Discarding = .init(&.{});
            _ = try re.replace(&cache, &out.writer, "abab", .{ .call = .{ .context = &searching, .write = Searching.write } }, .{});
        },
        .cache_is_match => _ = try two.isMatch(&one_cache, "aan", .{}),
        .cache_find => _ = try two.find(&one_cache, "aan", .{}),
        .cache_captures => _ = try two.captures(&one_cache, "aan", .{}),
        // Refused where it is given, before a match is asked for.
        .cache_find_all => _ = two.findAll(&one_cache, "aan", .{}),
        .cache_split => _ = two.split(&one_cache, "aan", .{}),
        .cache_replace => {
            var out: std.Io.Writer.Discarding = .init(&.{});
            _ = try two.replace(&one_cache, &out.writer, "aan", .{ .literal = "" }, .{});
        },
        .cache_set => _ = try again.isMatch(&set_cache, "ab", .{}),
        .patterns_set => _ = try again.matches(&again_cache, "ab", &matched, .{}),
        .iteration_set => {
            var in_turn = set.findAll(&set_cache, "abab", .{});
            _ = try in_turn.next();
            _ = try set.isMatch(&set_cache, "ab", .{});
            _ = try in_turn.next();
        },
        // Its threads are in the cache the search takes.
        .iteration_overlapping => {
            var ending = re.overlapping(&cache, "abab", .{});
            _ = try ending.next();
            _ = try re.find(&cache, "ab", .{});
            _ = try ending.next();
        },
        // Compiled without its groups.
        .groups_none => _ = set.groups(&set_cache, "ab", (try set.first(&set_cache, "ab", .{})).?),
        .cache_lookaround, .cache_automaton => try shaped(init.gpa, mistake),
        .stream_piece, .stream_finished, .stream_text, .fields_groups => try piecemeal(init.gpa, mistake, &re),
        .groups_haystack => try elsewhere(init.gpa),
        .match_set => _ = again.pattern((try set.first(&set_cache, "ab", .{})).?),
    }
}

/// A cache of one pattern given to another whose automaton has its shape.
fn shaped(gpa: std.mem.Allocator, mistake: Mistake) !void {
    switch (mistake) {
        .cache_lookaround => {
            var ahead = try Regex.compile(gpa, "a(?=b)", .{ .syntax = .{ .dialect = .ecmascript } });
            defer ahead.deinit();
            var ahead_cache = try ahead.cache(gpa);
            defer ahead_cache.deinit();
            var other_ahead = try Regex.compile(gpa, "b(?=a)", .{ .syntax = .{ .dialect = .ecmascript } });
            defer other_ahead.deinit();
            _ = try other_ahead.find(&ahead_cache, "ab", .{});
        },
        // Another pattern compiled where the first one was.
        .cache_automaton => {
            var place = try Regex.compile(gpa, "[a-m]+[n-z]", .{});
            defer place.deinit();
            var walk = try place.automaton().?.cache(gpa);
            defer walk.deinit();
            place.deinit();
            place = try Regex.compile(gpa, "[a-m][n-z]+", .{});
            _ = try place.automaton().?.start(&walk, .{});
        },
        else => return error.UnknownMistake,
    }
}

/// A haystack in pieces, and fields read from groups.
fn piecemeal(gpa: std.mem.Allocator, mistake: Mistake, re: *const Regex) !void {
    switch (mistake) {
        // The piece before is not searched yet.
        .stream_piece => {
            var pieces = try re.stream(gpa, .{});
            try pieces.feed("ab");
            try pieces.feed("ab");
        },
        .stream_finished => {
            var pieces = try re.stream(gpa, .{});
            pieces.finish();
            try pieces.feed("ab");
        },
        // Not asked for in the options.
        .stream_text => {
            var pieces = try re.stream(gpa, .{});
            try pieces.feed("ab");
            pieces.finish();
            _ = try pieces.next();
            _ = pieces.text();
        },
        // Another pattern's groups, which has one more or fewer.
        .fields_groups => {
            const fields: spectra.Fields(struct {}, null) = try .of(re);
            _ = try fields.read("ab", &.{.{ .start = 0, .end = 2 }});
        },
        else => return error.UnknownMistake,
    }
}

/// A match's groups asked of another haystack than its own.
fn elsewhere(gpa: std.mem.Allocator) !void {
    var grouped = try Set.compile(gpa, &.{"(a)b"}, .{ .groups = true });
    defer grouped.deinit();
    var grouped_cache = try grouped.cache(gpa);
    defer grouped_cache.deinit();
    const m = (try grouped.first(&grouped_cache, "ab", .{})).?;
    _ = grouped.groups(&grouped_cache, "ba", m);
}
