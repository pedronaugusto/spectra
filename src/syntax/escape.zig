//! A text written as a pattern that matches it alone: one spelling, which both dialects read
//! alike under every flag.
const std = @import("std");
const aegis = @import("aegis");
const properties = @import("xenoglyph").properties;
const utf8 = @import("../utf8.zig");

/// ECMA-262's SyntaxCharacter: what a backslash alone escapes in either dialect, `u` and `v`
/// among its flags.
const syntax_characters = "^$\\.*+?()[]{}|";

/// Writes `text` to `writer` as a pattern that matches it and nothing else (with
/// `case_insensitive`, in any case), in either dialect and under any flags: `ignore_whitespace`
/// skips none of it and `unicode_sets` reserves none of it. It may stand wherever an expression may,
/// and in a class, where it is its characters. A repetition written after it takes its last character
/// alone: put it in a group to repeat it whole.
///
/// `text` is UTF-8, as every pattern is: `error.InvalidUtf8` where it is not, before anything is
/// written. Otherwise only the writer's errors. At most four bytes are written for each of `text`'s.
pub fn escape(writer: *std.Io.Writer, text: []const u8) (std.Io.Writer.Error || error{InvalidUtf8})!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    // What stands as it is goes out in runs.
    var written: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[at]) catch aegis.assert.never("the text is UTF-8");
        const cp = utf8.decode(text[at..][0..n]) catch aegis.assert.never("the text is UTF-8");
        const start = at;
        at += n;
        if (standsForItself(cp)) continue;
        try writer.writeAll(text[written..start]);
        written = at;
        if (cp >= 0x80) {
            try writer.print("\\u{x:0>4}", .{cp});
        } else if (std.mem.findScalar(u8, syntax_characters, text[start]) != null) {
            try writer.writeAll(&.{ '\\', text[start] });
        } else try writer.print("\\x{x:0>2}", .{cp});
    }
    try writer.writeAll(text[written..]);
}

/// Whether `cp` means itself under every flag: a word character of ASCII, or anything past ASCII
/// but the spaces `ignore_whitespace` skips.
fn standsForItself(cp: u21) bool {
    if (cp < 0x80) return cp == '_' or std.ascii.isAlphanumeric(@intCast(cp)); // safe: below 0x80
    for (properties.whiteSpaceRanges()) |r| if (r[0] <= cp and cp <= r[1]) {
        // `\u` takes four digits: every space lies below U+10000.
        aegis.assert.invariant(cp <= 0xffff, "a space is in the Basic Multilingual Plane");
        return false;
    };
    return true;
}
