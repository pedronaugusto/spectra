//! A match's named groups read into a struct: `Fields(T, pattern)`.
const std = @import("std");
const aegis = @import("aegis");
const Nfa = @import("Nfa.zig");
const Regex = @import("Regex.zig");
const Set = @import("Set.zig");

/// `UnknownGroup`: a field no group of the pattern is named for.
pub const Error = error{UnknownGroup};

/// `GroupAbsent`: the group of a field that is not optional took no part in the match. `GroupInvalid`:
/// a group's bytes are not what its field takes.
pub const ReadError = error{ GroupAbsent, GroupInvalid };

/// Reads the groups of a match into the struct `T`, each field from the group of its name. A field is
///
/// - `[]const u8`, the group's bytes, or `Regex.Span`, its place;
/// - an integer in base ten, as `std.fmt.parseInt` reads one, or a float, as `std.fmt.parseFloat` does;
/// - an enum, by its tag's name;
/// - any type with `pub fn parse(bytes: []const u8) E!Self`, which is asked before the rest;
/// - an optional of these, null where the group took no part.
///
/// `pattern` is the pattern where it is known at compile time: a field no group in it is named for does
/// not compile. With null, `of` alone finds that. Where ECMAScript names several groups alike, the
/// first that took part is read.
pub fn Fields(comptime T: type, comptime pattern: ?[]const u8) type {
    comptime check(T, pattern);
    const info = @typeInfo(T).@"struct";
    return struct {
        const Self = @This();

        /// The pattern's groups and their names. Private: it is the pattern's, which outlives this.
        nfa: *const Nfa,
        /// Each field's first group. Private.
        firsts: [info.field_names.len]u32,

        /// Holds the fields against the names of `re`, once: `read` looks none up. `re` stays where it is
        /// and outlives the result.
        pub fn of(re: *const Regex) Error!Self {
            return held(&re.nfa);
        }

        /// `of`, for a pattern of a set compiled with `Set.Options.groups`: its matches' groups are
        /// `Set.groups`.
        pub fn ofSet(set: *const Set, index: Set.Pattern) Error!Self {
            // Checks that the set has groups and the pattern.
            _ = set.captureCount(index);
            return held(&set.captors[index.raw()]);
        }

        fn held(nfa: *const Nfa) Error!Self {
            var self: Self = .{ .nfa = nfa, .firsts = undefined };
            inline for (info.field_names, 0..) |name, i| {
                self.firsts[i] = nfa.groupNamed(name) orelse return error.UnknownGroup;
            }
            return self;
        }

        /// The fields of the match whose groups are `groups`, found in `haystack`. Nothing is allocated:
        /// bytes are the haystack's.
        pub fn read(self: *const Self, haystack: []const u8, groups: Regex.Groups) ReadError!T {
            return self.readFrom(haystack, 0, groups);
        }

        /// `read` where only the match's own bytes are at hand, as a stream's are: `Regex.Stream.text` and
        /// `Regex.Stream.groups`.
        pub fn readText(self: *const Self, text: []const u8, groups: Regex.Groups) ReadError!T {
            aegis.assert.invariant(groups.len > 0, of_pattern);
            const whole = groups[0] orelse aegis.assert.never("a match's first group is the match");
            return self.readFrom(text, whole.start, groups);
        }

        /// `bytes` begin at `base`, as the groups count.
        fn readFrom(self: *const Self, bytes: []const u8, base: usize, groups: Regex.Groups) ReadError!T {
            aegis.assert.invariant(groups.len == self.nfa.groups, of_pattern);
            var out: T = undefined;
            inline for (info.field_names, info.field_types, self.firsts) |name, Field, first| {
                @field(out, name) = try readField(Field, bytes, base, self.took(first, groups));
            }
            return out;
        }

        /// The group a field whose first is `first` reads: that one, or the next of its name, where it
        /// took no part.
        fn took(self: *const Self, first: u32, groups: Regex.Groups) ?Regex.Span {
            if (groups[first]) |span| return span;
            const name = self.nfa.names[first].?;
            for (self.nfa.names[first + 1 ..], groups[first + 1 ..]) |other, span| {
                if (span != null and other != null and std.mem.eql(u8, other.?, name)) return span;
            }
            return null;
        }
    };
}

const of_pattern = "a match's groups are of the pattern its fields are";

fn readField(comptime Field: type, bytes: []const u8, base: usize, group: ?Regex.Span) ReadError!Field {
    if (@typeInfo(Field) == .optional) {
        return if (group) |span| try readGroup(@typeInfo(Field).optional.child, bytes, base, span) else null;
    }
    return readGroup(Field, bytes, base, group orelse return error.GroupAbsent);
}

fn readGroup(comptime Value: type, bytes: []const u8, base: usize, span: Regex.Span) ReadError!Value {
    if (Value == Regex.Span) return span;
    aegis.assert.invariant(base <= span.start and span.start <= span.end and span.end - base <= bytes.len, "a match's groups lie inside the bytes they are read from");
    const text = bytes[span.start - base .. span.end - base];
    if (Value == []const u8) return text;
    if (comptime std.meta.hasFn(Value, "parse")) return Value.parse(text) catch return error.GroupInvalid;
    return switch (@typeInfo(Value)) {
        .int => std.fmt.parseInt(Value, text, 10) catch return error.GroupInvalid,
        .float => std.fmt.parseFloat(Value, text) catch return error.GroupInvalid,
        .@"enum" => std.meta.stringToEnum(Value, text) orelse return error.GroupInvalid,
        else => comptime unreachable,
    };
}

/// Refuses, at compile time, what `T` cannot be, and a field `pattern` has no group for.
fn check(comptime T: type, comptime pattern: ?[]const u8) void {
    const info = switch (@typeInfo(T)) {
        .@"struct" => |s| s,
        else => @compileError("a match is read into a struct, not " ++ @typeName(T)),
    };
    if (info.is_tuple) @compileError("a match is read into a struct with names, not " ++ @typeName(T));
    const length = if (pattern) |p| p.len else 0;
    @setEvalBranchQuota(@min(64 * (length + 64) * (info.field_names.len + 1), std.math.maxInt(u32)));
    for (info.field_names, info.field_types) |name, Field| {
        const Value = if (@typeInfo(Field) == .optional) @typeInfo(Field).optional.child else Field;
        if (!readable(Value)) @compileError("field '" ++ name ++ "': a group is not read as " ++ @typeName(Value) ++ " without a `parse` of its own");
        if (pattern) |p| if (!mayName(p, name)) @compileError("field '" ++ name ++ "': no group of the pattern has its name");
    }
}

fn readable(comptime Value: type) bool {
    if (Value == Regex.Span or Value == []const u8) return true;
    if (std.meta.hasFn(Value, "parse")) return true;
    return switch (@typeInfo(Value)) {
        .int, .float, .@"enum" => true,
        else => false,
    };
}

/// Whether a group of `pattern` may be named `name`: false only where none is. A group's opening that is
/// escaped is none; one inside a class or a comment is taken for one, and so is any name where the
/// pattern writes one with an escape: `of` knows.
pub fn mayName(pattern: []const u8, name: []const u8) bool {
    var at: usize = 0;
    while (at < pattern.len) : (at += 1) {
        if (pattern[at] == '\\') {
            at += 1;
            continue;
        }
        if (pattern[at] != '(') continue;
        const rest = pattern[afterIgnored(pattern, at + 1)..];
        const opening: usize = if (std.mem.startsWith(u8, rest, "?<")) 2 else if (std.mem.startsWith(u8, rest, "?P<")) 3 else continue;
        const got = rest[opening..];
        const end = std.mem.findScalar(u8, got, '>') orelse return false;
        if (std.mem.findScalar(u8, got[0..end], '\\') != null) return true;
        if (std.mem.eql(u8, got[0..end], name)) return true;
    }
    return false;
}

/// Where `pattern` goes on from `from` past what `ignore_whitespace` ignores, which may stand between a
/// group's `(` and its `?`: whitespace and comments. No byte past ASCII opens a group, so each is taken
/// for whitespace.
fn afterIgnored(pattern: []const u8, from: usize) usize {
    var at = from;
    while (at < pattern.len) : (at += 1) switch (pattern[at]) {
        ' ', '\t'...'\r', 0x80...0xff => {},
        '#' => at = std.mem.findScalarPos(u8, pattern, at, '\n') orelse return pattern.len,
        else => return at,
    };
    return at;
}
