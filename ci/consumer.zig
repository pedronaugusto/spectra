//! What a project that depends on spectra and nothing else writes. Built by
//! `zig build check-consumer` with no packages to fetch beyond aegis,
//! xenoglyph and ladar, so spectra's build.zig must work without any of its
//! own CI dependencies.
const std = @import("std");
const spectra = @import("spectra");

pub fn main(init: std.process.Init) !void {
    const pattern = "(?<user>\\w+)@(?<host>\\w+)\\.com";
    var re = try spectra.Regex.compile(init.gpa, pattern, .{});
    defer re.deinit();
    var cache = try re.cache(init.gpa);
    defer cache.deinit();
    const haystack = "write to ann@example.com";
    std.debug.assert(try re.isMatch(&cache, haystack, .{}));

    const Address = struct { user: []const u8, host: []const u8 };
    const fields: spectra.Fields(Address, pattern) = try .of(&re);
    const address = try fields.read(haystack, (try re.captures(&cache, haystack, .{})).?);
    std.debug.assert(std.mem.eql(u8, address.user, "ann"));

    // The same in two pieces.
    var stream = try re.stream(init.gpa, .{});
    defer stream.deinit();
    try stream.feed(haystack[0..14]);
    std.debug.assert(try stream.next() == null);
    try stream.feed(haystack[14..]);
    stream.finish();
    std.debug.assert((try stream.next()).?.start == 9);

    // A text as it is, for a larger pattern.
    var literal: std.Io.Writer.Allocating = .init(init.gpa);
    defer literal.deinit();
    try spectra.escape(&literal.writer, "a.b");
    std.debug.assert(std.mem.eql(u8, literal.written(), "a\\.b"));
}
