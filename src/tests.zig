//! Every test of spectra, run by `bay test`.
test {
    _ = @import("spectra.zig");
    _ = @import("utf8.zig");
    _ = @import("Charged.zig");
    _ = @import("identity.zig");
    _ = @import("syntax/parse_test.zig");
    _ = @import("syntax/ecma_test.zig");
    _ = @import("escape_test.zig");
    _ = @import("line_terminator_test.zig");
    _ = @import("fields_test.zig");
    _ = @import("matching_test.zig");
    _ = @import("stream_test.zig");
    _ = @import("hir/ranges_test.zig");
    _ = @import("hir/translate_test.zig");
    _ = @import("hir/literals_test.zig");
    _ = @import("nfa/compile_test.zig");
    _ = @import("regex_test.zig");
    _ = @import("set_test.zig");
    _ = @import("mistakes_test.zig");
    _ = @import("automaton_test.zig");
    _ = @import("sweep_queries_test.zig");
    _ = @import("oracle_test.zig");
    _ = @import("lookaround_test.zig");
    _ = @import("test262_test.zig");
    _ = @import("replace_test.zig");
    _ = @import("v8_replace_test.zig");
    _ = @import("re2_search_test.zig");
    _ = @import("regex_suite_test.zig");
    _ = @import("ecma_verdicts_test.zig");
    _ = @import("testing/ecma.zig");
}
