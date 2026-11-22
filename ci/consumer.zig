//! What a project that depends on spectra and nothing else writes. Built by
//! `zig build check-consumer` with no packages to fetch beyond aegis,
//! xenoglyph and ladar, so spectra's build.zig must work without any of its
//! own CI dependencies.
const std = @import("std");
const spectra = @import("spectra");

pub fn main(init: std.process.Init) !void {
    var re = try spectra.Regex.compile(init.gpa, .init("(\\w+)@(\\w+)\\.com"), .{});
    defer re.deinit();
    var cache = try re.cache(init.gpa);
    defer cache.deinit();
    std.debug.assert(try re.isMatch(&cache, "write to ann@example.com"));
}
