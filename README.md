# spectra

spectra is regular expressions for Zig in linear time, for every pattern and every input, guaranteed rather than
hoped: a lazy DFA to search, NFA simulations for captures, Unicode classes from
[xenoglyph](https://github.com/pedronaugusto/xenoglyph), and nothing that backtracks without a bound. It reads Rust
regex's syntax and ECMAScript's (JavaScript's, and JSON Schema's `pattern`), searches bytes or UTF-8, and refuses by
name at compile what it cannot run in linear time, never running it slowly.

## Install

Requires Zig 0.17.1. Fetch with `zig fetch --save "git+https://github.com/pedronaugusto/spectra#v0.3.0"`, then
obtain the `spectra` module through `b.dependency` and add it to your executable's imports. spectra depends on
[aegis](https://github.com/pedronaugusto/aegis), [xenoglyph](https://github.com/pedronaugusto/xenoglyph) (Unicode
data) and [ladar](https://github.com/pedronaugusto/ladar) (which SIMD instructions the CPU has). See [the
design](docs/design.md) for the engines, their bounds and how they are tested.

## Usage

A `Regex` is compiled once and immutable; each thread searches with a `Cache` of its own, allocated once, and no
search allocates:

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const spectra = @import("spectra");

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
```
<!-- END GENERATED -->

A `Set` searches many patterns in one pass, and says which of them each match is of:

<!-- BEGIN GENERATED zig build docs -- set -->
```zig
const spectra = @import("spectra");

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
```
<!-- END GENERATED -->

`Fields` reads a match's named groups as numbers, enums, bytes or types with a `parse` of their own:

<!-- BEGIN GENERATED zig build docs -- fields -->
```zig
const spectra = @import("spectra");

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
```
<!-- END GENERATED -->

A stream searches what is not all in memory, a file or a socket, within a memory bound its caller gives:

<!-- BEGIN GENERATED zig build docs -- stream -->
```zig
const spectra = @import("spectra");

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
```
<!-- END GENERATED -->

`escape` writes a text as a pattern that matches it alone, whatever flags the pattern around it is read under:

<!-- BEGIN GENERATED zig build docs -- escape -->
```zig
const spectra = @import("spectra");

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
```
<!-- END GENERATED -->

The ECMAScript dialect follows ECMA-262 2025, including its rule that an iteration matching the empty string fails:

<!-- BEGIN GENERATED zig build docs -- ecmascript -->
```zig
const spectra = @import("spectra");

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
```
<!-- END GENERATED -->

A pattern spectra cannot run in linear time is refused with the reason and the span:

<!-- BEGIN GENERATED zig build docs -- refusal -->
```zig
const spectra = @import("spectra");

// What spectra cannot run in linear time is refused by name, with where: here an
// ECMAScript backreference, valid ECMA-262 but not regular.
var d: spectra.Regex.Diagnostics = .{};
const got = spectra.Regex.compile(gpa, "(a)\\1", .{ .syntax = .{ .dialect = .ecmascript }, .diagnostics = &d });
std.debug.assert(got == error.Unsupported);
std.debug.assert(d.reason == .unsupported_backreference);
std.debug.assert(d.span.start == 3);
std.debug.assert(d.span.end == 5);
```
<!-- END GENERATED -->

## Scope

- **Dialects.** Rust's `regex` 1.13 syntax (every flag, Unicode classes and properties, `(?-u)` bytes) and ECMAScript
  (ECMA-262 2025: `u`, `v` with class set operations and `\q{}`, `i`, `m`, `s`, modifiers, named groups; Annex B's
  grammar without `u` or `v`). In the Rust dialect lines may end in another byte than `\n` (`Syntax.line_terminator`).
  `ecmascript.validate` says whether a pattern is valid ECMA-262 whatever spectra runs.
- **Matching.** Leftmost-first, as Rust's `regex` and backtracking engines report it: is-match, find, captures and every
  match in turn, where a match is first certain (`earliestEnd`), over a span of the haystack with assertions seeing the whole of it, anchored at its start, at both ends
  or not at all; replace (a template in the dialect's `$` syntax, literal bytes, or a function, written to a writer) and
  split (by each dialect's rules), over the whole haystack. The longest of the leftmost matches instead of the preferred
  one (`Options.matching`), and overlapping matches, the longest at each end. No search allocates: a match's groups are
  the cache's. Sets of patterns searched in one pass (`Set`): which of them match, and every match in turn with its
  pattern and its groups. A stepping automaton for walking a trie or a path (`Automaton`).
- **Typed groups.** `Fields` reads a match's named groups into a struct, its names held against the pattern at compile
  time where it is known then.
- **Streams.** A haystack in pieces (`Regex.stream`, `Set.stream`): the matches `findAll` gives on the whole, wherever it
  is cut, with their texts and groups where asked, on the PikeVM. No lookaround.
- **Lookaround** in the ECMAScript dialect: lookahead and lookbehind, positive and negative, nested, with any body,
  in linear time by the method of Barrière and Pit-Claudel ("Linear Matching of JavaScript Regular Expressions", PLDI
  2024): each lookaround's truth at every position is built before the search reads it, or computed beside it where
  the scan reads the haystack the lookaround's way. Rows that must be stored take a bit per position each, bounded by
  `Limits.oracle`: a longer haystack is refused by name (`error.HaystackTooLong`, said up front by
  `Regex.longestHaystack`), never searched slowly. Groups inside a positive lookaround are its first success's, as
  ECMA-262 says (a lookbehind's read backward). The lazy DFA finds where a match ends, its lookarounds
  folded into its states or read as up to four columns; past that, the PikeVM.
- **Refused by name.** Backreferences (not regular); in the ECMAScript dialect without `u` or `v`, half of a code
  point past U+FFFF named alone (spectra reads UTF-8, not UTF-16 code units); `v`'s properties of strings, and Rust's
  `\p{Age=...}` (no data for them here); a lookaround in a `Set`. The limits on the pattern (`Limits`: its length,
  nesting, repetition counts, automaton and cache) refuse past them, before allocating; the ones on one engine's
  memory leave the pattern without that engine.
- **Linear time, and its limits.** Every search is linear in the haystack times the automaton: each engine either is
  (the PikeVM, the bounded backtracker, the one-pass DFA) or hands the search to one that is when its own bound
  would break (the lazy DFAs give up after too many cache clears, the reverse strategies never read a byte twice).
  Iterating every match is linear where each search stops near its match; where a preferred branch outlives the
  matches it does not take (`\w+X|\w` over word characters with no `X`) it is quadratic in the run, in every
  leftmost-first engine, and so are the groups of every match where a lookaround holds groups and reads far past it
  (`\d(?=(\d*))` over digits). `Regex.findAll`'s documentation shows both. Memory is fixed at compile by `Limits`.
- **Differences from V8** in the ECMAScript dialect: four of V8's 14,596 verdicts, where V8 reads UTF-16 code units
  and spectra reads code points, besides the 60 it refuses for naming half of one.
- **Not yet.** Dense DFAs built ahead, compiling patterns to tables at build time.

## Stability

spectra is 0.x and tracks Zig 0.17.x; 0.1.0 is its first release. A 0.x minor version may change the API and says how in
the CHANGELOG; a patch never does. What a pattern matches is fixed by its dialect's reference, Rust's `regex` 1.13
for the Rust dialect and ECMA-262 2025 (checked against V8) for ECMAScript: a difference from it is a bug, fixed in a
patch, whatever code relied on it. `Limits`' defaults may grow in a minor version; which engine answers a search, and
the `Cache`'s layout, are not part of the API.

## Platforms

CI runs the suite on x86_64 and aarch64 Linux, musl, macOS, Windows (x64 with the GNU and MSVC ABIs, and arm64),
riscv64 Linux under QEMU and FreeBSD on its own kernel under KVM, and the Teddy kernels on an AVX2 runner; it compiles
for NetBSD too. The prefilters' Teddy kernels use SSSE3 or AVX2 on x86-64 where the CPU has them and NEON on AArch64;
elsewhere, and on CPUs without them, portable code finds the same matches, so other targets Zig supports build from
the same source, untested by CI.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library; nothing is linked.
- [bay](https://github.com/pedronaugusto/bay) runs spectra's development. [preflight](https://github.com/pedronaugusto/preflight)
  (the source checks, the tests and CI), [shakedown](https://github.com/pedronaugusto/shakedown) (the properties and
  fuzz targets) and [strand](https://github.com/pedronaugusto/strand) (reading regex's TOML suite) are dev dependencies
  through bay, which a project that depends on spectra never sees.

## Testing

`bay test` runs the suite and the usage example. Rust's `regex` test suite (the files regex 1.13.1 loads, vendored in
`testdata/regex` with its licenses) runs through the Rust dialect on every engine path, the PikeVM alone and the
default engines, each path counted; V8's verdicts on 14,596 ECMAScript cases (`testdata/v8`, generated by
`testdata/v8/generate.mjs` under Node) run the same way, beside ECMA-262's semantics written as a test-only matcher
over the HIR. A bounded backtracker over the automaton is the oracle for random patterns and haystacks in both
dialects: the PikeVM, the lazy DFAs forward and reversed, the bounded backtracker, the one-pass DFA, every prefilter
and every strategy are checked against it or against the PikeVM. The linear bound is counted, not timed, on the
shapes that make backtracking exponential. test262's RegExp lookaround cases (every file that writes a
lookaround) are transcribed with their expected answers, V8's verdicts include lookaround patterns and replace and
split, and RE2's search tests run against the test backtracker. Every property runs seeded in `bay test`, and under `bay test --fuzz`
Zig's fuzzer searches further; the release tier's `bay hardened-fuzz` runs them under the fuzzer with safety on.

## License

MIT.

src/hir/suffix.zig and src/hir/inner.zig include code translated from the Rust regex project (MIT OR Apache-2.0); see
LICENSES/.
src/test262_test.zig transcribes test cases from test262, the ECMAScript test suite (BSD-3-Clause); its licence is
LICENSES/test262-BSD.txt.
src/re2_search_test.zig holds the pattern and text table of RE2's search tests (BSD-3-Clause); its licence is
LICENSES/re2-BSD.txt.
