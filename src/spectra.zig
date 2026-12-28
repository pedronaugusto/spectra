//! spectra: regular expressions in linear time. See README.md and docs/design.md.
pub const Syntax = @import("Syntax.zig");
pub const Limits = @import("Limits.zig");
/// A compiled pattern and its searches.
pub const Regex = @import("Regex.zig");
pub const Set = @import("Set.zig");
pub const Automaton = @import("Automaton.zig");
/// A match's named groups read into a struct, a field for each.
pub const Fields = @import("fields.zig").Fields;
/// A pattern that matches one text and nothing else, for either dialect and any flags.
pub const escape = @import("syntax/escape.zig").escape;
/// A pattern parsed and not compiled: its tree, each node with its place in the
/// pattern, for tools that read, check or translate patterns.
pub const syntax = struct {
    pub const Ast = @import("syntax/Ast.zig");
    pub const parse = @import("syntax/parse.zig").parse;
    pub const ParseOptions = @import("syntax/parse.zig").ParseOptions;
    pub const Diagnostics = @import("syntax/parse.zig").Diagnostics;
    pub const Reason = @import("syntax/parse.zig").Reason;
    pub const Error = @import("syntax/parse.zig").Error;
};
/// ECMA-262's patterns apart from what spectra runs.
pub const ecmascript = struct {
    pub const validate = @import("syntax/ecma.zig").validate;
    pub const ValidateOptions = @import("syntax/ecma.zig").ValidateOptions;
};

test {
    _ = syntax;
    _ = ecmascript;
    _ = Regex;
}
