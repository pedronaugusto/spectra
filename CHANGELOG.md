# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), and versions
follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.3.1] - 2026-12-31

### Added

- `Regex.earliestEnd` gives the least place where a match ends: how much of the haystack has to be read before a match
  is certain.
- `\p{Age=3.2}` in the Rust dialect: every code point assigned by that version of Unicode. It was
  `unsupported_unicode_property`.

### Changed

- Pins xenoglyph 0.8.1; developed on preflight 0.28.0.

## [0.3.0] - 2026-12-29

### Added

- `escape` writes a text as a pattern that matches it alone, in either dialect and under any flags.
- `Syntax.line_terminator` is the byte lines end in for `.`, `^` and `$` in the Rust dialect, `\n` unless given: a NUL for
  records that end in one. Where no pattern can mean it, the compile is refused (`line_terminator_invalid`).
- `Regex.Options.matching` and `Set.Options.matching` of `leftmost_longest` give the longest of the matches that start
  leftmost, in place of the one the pattern prefers.
- `Regex.overlapping` and `Set.overlapping` give, at each place a match ends, the longest that ends there, for each
  pattern of a set, in one linear pass.
- `Regex.stream` and `Set.stream` search a haystack that comes a piece at a time: the matches `findAll` gives on the
  whole, wherever it is cut, within the memory `Regex.StreamOptions.window` bounds.
- `Fields` reads a match's named groups into a struct; a field the pattern has no group for does not compile where the
  pattern is known then, and is `error.UnknownGroup` otherwise.
- `Regex.captureName` gives a group's name by its number.
- `Set.findAll` gives every match of a set in turn, each with its pattern. A set compiled with `Set.Options.groups` gives
  a match's groups (`Set.groups`), and each pattern's group count, names and numbers (`Set.captureCount`,
  `Set.captureName`, `Set.captureIndex`).

### Breaking

- `syntax.Reason` (which `Regex.Diagnostics.reason` and `syntax.Diagnostics.reason` give) has a new member,
  `syntax.Reason.line_terminator_invalid`: a `switch` over every member takes it.
- `Set.Options` is a set's own, no longer `Regex.Options`, and `Set.compile` takes it: it gains `groups` and has no
  `prefilter` (`Set.Options.prefilter`), which a set never read. A call that writes its options as `.{ ... }` changes
  nothing unless it set `prefilter`, and `Regex.compile` takes a `Regex.Options` as before.
- A set's cache serves one iteration at a time, as a `Regex`'s does: a search on it ends every `Set.Matches` begun
  before, checked in every build.
- What a set (`Set`), its cache (`Set.Cache`) and an iteration (`Regex.Matches`) hold for themselves has changed: `Set.captors`, `Set.dialect`,
  `Set.matching`, `Set.Cache.captor` and `Set.Cache.groups` are new, and `Regex.Matches.input` and
  `Regex.Matches.last_end` are in `Regex.Matches.iteration`. A program that takes them from the calls that make them
  writes nothing else.

### Changed

- Every name a module exports has a doc comment.
- Pins aegis 0.7.0, xenoglyph 0.8.0, ladar 0.2.0 and strand 0.19.0.

### Fixed

- In the Rust dialect a script's bare name is its Script, as the regex crate has it: `\p{Greek}` is `\p{sc=Greek}`. It was
  `\p{scx=Greek}`, which also takes marks and punctuation that several scripts share; write that for them.

## [0.2.1] - 2026-12-26

### Fixed

- A class under `x` that ends in a comment where a range's second end belongs (`(?x)[a-#z`) is refused as `unclosed_class`.
  The parser read past the pattern's end: a panic in a safe build.

## [0.2.0] - 2026-12-25

### Breaking

- `Regex.compile`, `Set.compile`, `syntax.parse` and `ecmascript.validate` take `[]const u8`:
  `Regex.compile(gpa, "a+", .{})`.
- `Regex.Options.diagnostic` and `Set.Options.diagnostic` are `diagnostics`, and `Regex.Diagnostic` and
  `syntax.Diagnostic` are `Diagnostics`, with the fields they had (`Regex.Diagnostic.span`, `Regex.Diagnostic.reason`,
  `Regex.Diagnostic.pattern`, `syntax.Diagnostic.span`, `syntax.Diagnostic.reason`, `syntax.Diagnostic.pattern`).
- `ecmascript.validate` and `syntax.parse` take options (`ValidateOptions`, `ParseOptions`) in place of their limits,
  syntax and diagnostic arguments.
- `Regex.find`, `Regex.captures`, `Set.isMatch`, `Set.matches` and `Set.first` take a haystack, and `SearchOptions` last
  (`span`, and `anchored`: `no`, `start` or `both`); `Regex.Input` and `Set.Input` are gone:
  `re.find(&cache, haystack, .{})`, with `.{ .anchored = .start }` where `anchored` was set and `.{ .anchored = .both }`
  where `whole` was. Where `earliest` was, call `isMatch` (`Regex.Input.haystack`, `Regex.Input.span`,
  `Regex.Input.anchored`, `Regex.Input.earliest`, `Regex.Input.whole`, `Regex.Input.of`, `Regex.Input.startAnchored`,
  `Set.Input.haystack`, `Set.Input.span`, `Set.Input.anchored`, `Set.Input.earliest`, `Set.Input.whole`, `Set.Input.of`,
  `Set.Input.startAnchored`).
- `Regex.isMatch` and `Regex.findAll` take `SearchOptions` last.
- `Regex.findAllIn` is `findAll` with `span` or `anchored`. Anchored at `both`, it gives one match at most, the
  span's, in either dialect.
- `Regex.captures` and `Regex.Matches.nextCaptures` return the match's groups (`Groups`, null for no match), which live
  in the cache until its next search, in place of filling a slice of `captureCount()` spans. The cache allocates them
  once; `cacheBytes` and `Limits.cache` count them.
- `Regex.replace` and `Regex.split` take no slice of groups; `limit` is in their options: `.{ .limit = 1 }`.
- In the Rust dialect `\p{^Greek}` is refused, as Rust's `regex` refuses it: no property has that name
  (`unicode_property_unknown`). Write `\P{Greek}`.
- A cache serves one iteration at a time, checked in every build: `Matches`, `Splits` and `replace` refuse to go on
  once another search begins on their cache. A search inside the loop takes a cache of its own.
- A cache serves the `Regex` it was made for, checked in every build: a search with a cache of another one, the same
  pattern compiled twice among them, is refused. An `Automaton.Cache` is held the same way to its pattern or set, whose
  identity `Automaton.of` takes.
- What a `Regex.Cache`, a `Regex.Look`, an `Automaton` and an iteration hold for themselves has changed; a program that
  takes them from the calls that make them writes nothing else. `Regex.Look.capacity` is `limit`, `Automaton.Cache.dfa`
  is `owner`, `Regex.Cache.look_bodies` holds a `Regex.Cache.Body` for each, and `Regex.Matches.rows`,
  `Regex.Splits.started` and `Regex.Splits.groups` are gone.

### Changed

- Pins aegis 0.6.0, xenoglyph 0.7.0 and ladar 0.1.3.

### Removed

- `Limits.dense_dfa`, which bounded nothing: spectra builds no dense DFA.
- `syntax.Reason.ascii_class_invalid`, which no pattern gave: `[[:name:]]` with a name that is none opens a class of
  its characters, as in regex-syntax. A switch over `syntax.Reason` drops its arm.

### Added

- `Regex.patternBytes`: the memory a compiled pattern holds, its caches' apart, the same whatever allocator it was compiled with.

### Fixed

- `cacheBytes` and `Limits.cache` count every byte the cache of a pattern with lookaround allocates, and `Limits.cache`
  every byte of a `Set.Cache`: a few words of tables and bit sets were left out.
- A chain of repetitions (`a++++...`) as long as `Limits.pattern` allows compiles in constant stack: the proofs behind
  the reverse suffix and reverse inner strategies walk it without recursing.
- A class of surrogates alone (`[\uD800-\uDBFF]` under `u`, `\p{Surrogate}`, Rust's `\p{Cs}`) compiles to a class
  that never matches, reversed as well as forward.
- `Regex.compile` of nested lookarounds that ends in an error, a refusal or a failed allocation, frees every row's
  automaton made before it, and only those.
- A concatenation inside groups inside concatenations is gathered once: translating nested groups takes memory linear
  in the pattern, and a lookaround grouped inside another's body (`(?=(?:a(?<=a))b)`) is searched as part of it.
- The literals a compile extracts are charged to `Limits.nfa` together; past the charge the pattern goes without the
  prefilter they would give.
- `Limits.nfa` bounds every automaton a pattern with lookaround keeps, its lookarounds' and the lazy DFAs' copies among
  them, together. A pattern whose automata pass it is refused (`nfa_too_large`).
- Rust's classes open as regex-syntax's do: every `-` before the first item stands for itself (`[--a]` is `-` and `a`),
  and a `]` first ends no range (`[]-a]` is `]`, `-` and `a`).
- Under Rust's `x`, whitespace and comments are ignored everywhere in a class: before its `^`, before its first item, and
  around a range's `-`.
- In an ECMAScript template, `$<name>` is the group that took part where several alternatives give one of that name
  (`(?<y>a)|(?<y>b)`).
- An anchored search for a literal reads at most the literal's length, not on to where the literal is next.
- A pattern that matches empty inside code points (`\B` under ECMAScript over text past ASCII) is searched in time
  linear in the haystack: such a match is passed over within the scan.
- `isMatch` finds a match begun before an empty one inside a code point (`\u00e9a|\B` over `a\u00e9a`), as `find` does.
- `findAll` anchored at `start` goes on a whole character after an empty match in the ECMAScript dialect: `a*` over
  `éa` matches at 0 and at 2. The Rust dialect goes on a byte, as regex does, and ends at 0.
- A group's name in the Rust dialect is regex-syntax's: `_` or an alphabetic character of any script, then those,
  numeric ones, `.`, `[` and `]`. `(?<année>x)` compiles, and `(?<.a>x)` and `(?<[a>x)` are refused.
- Under Rust's `x`, whitespace is Unicode's White_Space (a no-break space, U+0085, U+3000), and it and comments are
  ignored wherever regex-syntax ignores them: after a group's `(`, inside `\x41`, `\x{...}`, `\p{...}` and `\b{...}`,
  inside a count, and before a count's lazy `?`. A comment after a class's `-` decides by its text whether the `-`
  joins a range, as regex-syntax reads it.
- Whitespace around a Rust count's digits is ignored without `x` too: `a{ 2 , 3 }` is `a{2,3}`.
- A Rust class refuses a range that starts at a class (`[\d-a]`), with `class_range_bad_end`, as it refuses one that
  ends at one. `[\d-]` is still a digit or `-`.
- In a Rust template, `${}` is a reference to no group and gives nothing, and braces around bytes that are not UTF-8
  are no reference and stand as written.
- In a Rust template, a group's number is decimal digits, after a `+` or not, as Rust's `usize` reads one: `$0_1` and
  `${-0}` name a group, and give nothing where there is none.
- A set's lazy DFA orders the patterns that match at one place by a sort: building a transition no longer costs the
  square of how many there are.
- Compiling a pattern of many lookarounds no longer reads the whole pattern for each of them: what each part can match
  is worked out once, and the automaton of a lookaround's groups holds none of the pattern's names.
- A pattern anchored at the start (`^[a-z]+@x`) is searched from there alone, never by a scan for its inner literal.
- The package compiles for targets with no 64-bit atomic (32-bit MIPS and PowerPC): the count its patterns' identities
  come from is behind a lock there.
- On a 32-bit target a cache counts its work in 64 bits: one that searched four gigabytes without filling its store, or
  one search of many states over a long haystack, no longer overflows a count.
- `Regex.replace` finds the groups inside a lookaround only for a function, or for a template that names one: adding
  thousands separators with `(\d)(?=(\d{3})+$)` and `$1,` no longer reads the rest of a run of digits at every match.
  `Regex.findAll` says where `Matches.nextCaptures` still does.
- `Set.compile` holds no more for many patterns than for one: their classes are charged to `Limits.nfa` together, and
  what each pattern's translation needs on the way is freed before the next. A set whose classes pass it is refused
  (`nfa_too_large`, naming no pattern) before its automaton is built.
- `Regex.longestHaystack` is a length its search takes under any `Limits.oracle`: each stored row has a word at the
  least, where a limit under a word a row said 0 and refused the empty haystack.
- Parsing takes time linear in the pattern where a Rust class holds many `[:` that begin no `[:alpha:]`, and where a
  pattern of either dialect names many groups.

## [0.1.1] - 2026-12-20

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. ci/workflow.json gives the Linux release legs' measured seconds (`legs_seconds`, from the latest nightly) in place of `release_legs`, which preflight 0.21 refuses; each tier folds the legs into the fewest jobs they fit.
- Pins aegis 0.5.1, ladar 0.1.2 and xenoglyph 0.6.3.

## [0.1.0] - 2026-12-19

### Added

- `Regex.Cache.strategy_fell_back`: whether the last search's strategy (reverse suffix, reverse inner or reverse
  anchored) quit or gave up and the search went on as the core engines did.
- `Regex.Suffix`, `Regex.Inner`, `Regex.Reverse`, `Regex.Look` (with `Look.Body` and `Look.Scanner`) are public, as
  the types of `Regex`'s public fields.
- Benchmark rows (`bench/main.zig`, `zig build bench`): rebar's shapes over a synthetic text, compile time by pattern
  class, sets of 10 to 1000 patterns, zod's lookaround patterns, replace and split. CI compiles them.
- RE2's search tests (the pattern and text table of re2/testing/search_test.cc) run against the test backtracker,
  with RE2's licence in LICENSES/re2-BSD.txt.
- `Regex.replace` (a `Replacement`: the dialect's `$` template, literal bytes, or a function; `limit` null for all,
  0 for none, n for the first n; written to the caller's writer) and `Regex.split` (an iterator of `Piece`s by the
  dialect's rules), allocating nothing; `Regex.expand`.
- test262's RegExp lookaround cases, transcribed from the 52 files that write a lookaround, with test262's licence
  in LICENSES/test262-BSD.txt.
- Lookaround in the ECMAScript dialect: lookahead and lookbehind, positive and negative, nested, with any body, by
  Barrière and Pit-Claudel's oracle method. Each lookaround's row (its truth at every position) is built by a scan
  that writes every match, innermost first, or streamed beside the scan that queries it where that scan reads its
  way. `find`, `captures` and `findAll` run the PikeVM over rows stored before a byte is read; `isMatch` scans the
  main expression with its lookarounds streamed; `find` and `captures` stream the main expression's lookbehinds
  beside the PikeVM; the lazy DFA finds where the match ends, its streamed lookarounds folded into its states and up
  to four stored rows read as columns (`Cache.Path.lookaround_lazy_dfa`, `pikevm_columns` past four); the rows
  and `isMatch`'s scan run on lazy DFAs that report every accept (`lookaround_scan_lazy_dfa`).
  `Limits.oracle` bounds the stored rows; a haystack past it is
  refused with `error.HaystackTooLong`, and `Regex.longestHaystack` says the limit. Groups inside a positive
  lookaround are its first success's, rebuilt after the match by one anchored run of its body read its way (a new
  `backward` compile mode and a backward PikeVM for lookbehind). A lookaround in a `Set` is refused
  (`unsupported_lookaround_in_set`). The reasons `unsupported_lookahead`, `unsupported_lookbehind` and
  `unsupported_nested_lookaround` are gone.
- `Automaton`, the stepping automaton over a pattern's or a set's forward lazy DFA of the all kind (`Regex.automaton`,
  `Set.automaton`): `start`, `step`, `stepEnd` (whether the bytes so far match, a match being seen one byte late),
  `isMatch`, `isDead` and `patterns`, in a `Cache` of the walker's. `error.Stale` refuses a state built before the
  store's last clear and `error.GaveUp` follows the give-up rule; the doc gives the walker's recipe for each (re-walk
  from `start` within ten times the bytes stepped, else the whole-string searches). Null where the DFA has quit
  bytes (a Unicode word boundary).
- `Set`: many patterns compiled together into one automaton (a match state per pattern) and searched in one pass:
  `isMatch`, `matches` (every pattern with a match, each pattern's matches on their own, into a caller-allocated
  `Set.Patterns`), and `first` (the leftmost-first match over the patterns as one alternation, with its pattern).
  Pattern indexes are branded, and a match is checked against the set that found it. A refused pattern is named by
  `Diagnostic.pattern`. Two lazy DFAs answer a set: one of the all kind (no thread dropped at a match, a state's
  match the set of patterns it reached) for `matches`, `isMatch` and whole searches, and one leftmost-first for
  where `first`'s match ends; the PikeVM where either quits, gives up or is absent (`Set.engines`,
  `Set.Cache.last`).
- `Input.whole`: only a match covering the span counts. `Regex` searches it on the PikeVM (`Cache.Path.whole`).
- `Regex.SearchError` (`error.HaystackTooLong`): every search (`isMatch`, `find`, `captures`, and `Matches.next` and
  `nextCaptures`) returns it, for lookaround's stored rows to come, which a search past `Limits.oracle` refuses by
  name. No pattern stores rows yet, so no search returns it. `Regex.longestHaystack(search)` says the limit up
  front; null today.
- The Rust dialect's parser: a pattern into an `Ast` whose every node carries its span, groups and nested classes read
  with explicit stacks bounded by `Limits.nesting`, every count and code point checked before use, the pattern taken
  as `aegis.input.Untrusted`.
- The ECMAScript dialect (`Syntax.dialect = .ecmascript`, `u` by `Syntax.unicode`, `v` by `Syntax.unicode_sets`):
  ECMA-262's pattern grammar with modifiers, duplicate group names in separate alternatives and `v`'s class set
  expressions and `\q{...}` strings; Annex B's grammar without `u` or `v`. Lookarounds and backreferences are read into
  the `Ast` (`lookaround`, `backreference`), to be refused at translation where spectra cannot run them.
- `ecmascript.validate(gpa, pattern, flags, limits, diagnostic)`: whether a pattern is valid ECMA-262 whatever spectra
  runs; `\p{...}` held to ECMA-262's tables exactly, by xenoglyph's names.
- The HIR's range sets (`hir/ranges.zig`), of code points and of bytes: sorted ranges kept apart, union,
  intersection, difference, symmetric difference and negation in time linear in the ranges, and closing under case
  three ways: simple case folding (Rust's regex, ECMA-262 under `u` and `v`), ASCII's letters, and ECMA-262's
  Canonicalize without `u` or `v` (full uppercase to one code unit, never from past U+007F into ASCII), orbit by orbit
  through xenoglyph's `case.nextFolding`.
- The HIR and the translation of both dialects into it (`hir/Hir.zig`, `hir/translate.zig`): flags applied, classes as
  sets, Unicode names resolved (Rust's loosely, in regex-syntax's order; ECMA-262's exactly), each dialect's own `.`, `\d`,
  `\s`, `\w`, `\b` and case rules. Refused by name as `Unsupported`: backreferences, lookbehind, a lookaround in a
  lookaround, `v`'s properties of strings, and without `u` or `v` half of a code point past U+FFFF named alone; `.` and a
  negated class there take one code point, where a UTF-16 engine takes half of one. Walked on explicit stacks.
- Literal extraction (`hir/literals.zig`): the literals every match starts or ends with, exact or not, regex-syntax's
  extractor with its limits, read on an explicit stack.
- The Thompson NFA over bytes (`nfa/compile.zig`): regex-automata's fragments and preference order, UTF-8 classes as
  minimal byte automata, a repetition's further times copied rather than compiled again, every state charged to
  `Limits.nfa` before it is allocated; reversed (`Options.reverse`) for the reverse searches.
- The public engine, `Regex`: `compile(gpa, pattern, .{ syntax, limits, diagnostic, prefilter })`, `cache`, `isMatch`,
  `find`, `captures`, `captureCount`, `captureIndex`, `findAll` and `findAllIn` over a span, anchored or not, with
  `Matches.next` and `nextCaptures`; `engines()` says which engines a pattern has. A `Regex` is immutable and shared;
  each thread searches with a `Cache` of its own, sized once within `Limits.cache`, and no search allocates.
- ECMAScript's repetition semantics: each iteration clears its atom's captures, and an iteration past the minimum that
  matches empty fails (ECMA-262's RepeatMatcher), in linear time by a bit each thread carries (Barrière and
  Pit-Claudel, PLDI 2024, §4.1).
- The engines: the PikeVM; the lazy DFA, forward and reversed, in a fixed store with RE2's give-up rule and quit bytes
  for assertions that read code points; the bounded backtracker (`Limits.backtrack`); the one-pass DFA
  (`Limits.onepass`); each checked against a backtracker over the automaton and the PikeVM.
- The meta strategies (`strategy.zig`): the forward lazy DFA for the end, the reverse one for the start, captures over
  the match alone; reading back from the end for a pattern anchored there; the literal strategy; reverse suffix and
  reverse inner, each taken only where a proof shows the literal's order is the matches' order.
- Prefilters (`Limits.prefilter`): memchr for the bytes literals start with, a rare-byte-pair search for one literal,
  Aho-Corasick for many, Teddy for up to 64 on SSSE3, AVX2 or NEON as [ladar](https://github.com/pedronaugusto/ladar)
  detects them.
- Every property (parsers, translation, compilation, every engine against its oracle, any bytes as a pattern) runs
  under Zig's fuzzer with `bay test --fuzz`, and in the release tier's `hardened-fuzz`.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.
- spectra's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json declares; the hardened and hardened-tsan legs pass. `zig build check-consumer` builds ci/consumer.zig as a project that depends on spectra alone would, and runs among the gate's extra checks; .gitattributes keeps every file LF.
- `Regex.Cache.deinit`, `Set.Cache.deinit`, `Set.Patterns.deinit` and `Automaton.Cache.deinit` take no allocator: each
  keeps the one that made it (`Regex.cache`, `Set.cache`, `Set.patterns`, `Automaton.cache`).
- Pins aegis 0.5.0, xenoglyph 0.6.2 and ladar 0.1.1; development on shakedown 0.8.0, preflight 0.20.1 and strand 0.16.0 (its test fixtures read through `json.Accept`, as strand 0.16.0 asks), and the workflow generated for that preflight's ci, release and nightly tiers (its Linux release legs in one job, its Windows links in one and its riscv64 suite in one shard), each job within its tier's minutes and the nightly within its 19 jobs: riscv64 under QEMU in two shards (18 minutes whole on 11-29's nightly) and ThreadSanitizer in two (17 minutes 53 whole).
- The release tier's "Teddy on AVX2" job (`zig build teddy-avx2 -Dteddy-avx2=true`, Linux, under preflight's runner): the Teddy test alone, ReleaseFast, its line naming the kernel this CPU runs in the job's log; it fails by name unless the AVX2 kernel ran (`CpuHasNoAvx2`, `Avx2KernelNotBuilt`), so it never passes on SSSE3.
- In the ECMAScript dialect, `findAll` (and so `replace`) iterates as a global `exec` does: an empty match right after
  a match is reported, so a caller may see one more empty match than before; after an empty match the search moves on
  one character. The Rust dialect keeps regex's rule.
- `Set.Patterns.Iterator` holds the set's pattern count, `len`, beside the bit iterator, and makes each pattern
  through `Pattern.from`; a bit past the count stops the program in every build.
- The package no longer ships docs/design.md; it stays in the repository.
- The parsers read the nesting and repetition limits through aegis's `Ranged.widen`.

### Fixed

- In UTF-8 (`Syntax.utf8`), a match ending before a byte of no valid sequence (a stray continuation byte, or one after a sequence cut short) was passed over as if it split a code point, so `a|` found nothing in `a\x80` cut at 1 while is-match found a match: such a byte is no code point's, and a match may end before it. Inside a valid sequence nothing changes.
- A search whose span starts past 0, in a pattern with a lookbehind whose lane dies before that start (its body anchored at the haystack's start, as `(?<!^)` or `(?<!^a)`), read the byte before its start as the haystack's start on the lazy DFA, so `\b` and `\B` there and at every position after it could be decided wrong: `(?<!^)\b` found nothing in "aa" from 1, where the match is the empty one at 2. The lanes stepped to the start now take the context of the byte before it, as a search from 0 does. Found by the hardened fuzz run (release run 44120371024), its case shrunk into a test with the class around it, nested lanes included.
- The work translation and compilation are charged no longer depends on the allocator they run in: a list's growth is charged what it adds whether the allocator grows it in place or the list moves, where a move was charged what it added and its whole new length besides. Whether an arena has room in place depends on what it holds and on the machine's page size, so a pattern's charge differed by machine (a class naming one property many times was charged more on aarch64 Linux than its test allows).

