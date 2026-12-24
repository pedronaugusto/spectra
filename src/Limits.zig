//! What a pattern may ask of the compiler, each checked before anything is allocated for it.
const aegis = @import("aegis");

/// The longest pattern.
pattern: aegis.units.Bytes(u32) = .literal("64KiB"),
/// The deepest nesting of groups, and of classes inside classes.
nesting: aegis.int.Ranged(u16, 1, 1024) = .literal(250),
/// The largest bound of a counted repetition (`{n,m}`).
repetition: aegis.int.Ranged(u32, 1, 100_000) = .literal(1000),
/// The largest automaton; a pattern with lookaround makes several, and they are bounded together.
/// The sets translation makes, and the literals extracted for prefilters, are bounded by it too,
/// each on their own; a `Set`'s patterns are bounded together, their classes and their automaton.
nfa: aegis.units.Bytes(usize) = .literal("10MiB"),
/// The most memory one `Cache` holds, every engine's within it: what each search of the
/// pattern keeps, sized once to the automaton (the PikeVM's thread sets and their capture
/// slots). The slot tables grow as states times groups, so it is many groups in a long pattern
/// that reach it: 300 groups one after another (`(a)(a)...`) fit the default and 500 do not.
cache: aegis.units.Bytes(usize) = .literal("32MiB"),
/// The store of each lazy DFA's states in each `Cache`, the forward one's and the reverse one's,
/// within `cache`: regex-automata's default. It is cleared when full and never grows; a pattern
/// whose fewest states do not fit has no lazy DFA that way (`Regex.engines`), and the PikeVM
/// answers what it would have.
lazy_dfa: aegis.units.Bytes(usize) = .literal("2MiB"),
/// The bounded backtracker's bits and stack in each `Cache`, within `cache`: regex-automata's
/// default for its bits. Three quarters are a bit per state and position, which bounds the
/// spans it searches (`Regex` gives longer ones to the PikeVM); a quarter is its stack, and a
/// search that outgrows it is the PikeVM's too. Zero: no backtracker.
backtrack: aegis.units.Bytes(usize) = .literal("256KiB"),
/// The one-pass DFA's table, built at compile and kept in the `Regex`: a pattern whose table is
/// larger has none, and its captures are the backtracker's or the PikeVM's.
onepass: aegis.units.Bytes(usize) = .literal("1MiB"),
/// A prefilter's table (Aho-Corasick over many literals), built at compile and kept in the
/// `Regex`: a pattern whose table is larger has none.
prefilter: aegis.units.Bytes(usize) = .literal("1MiB"),
/// Lookaround's stored rows (oracle.zig) in each `Cache`, within `cache`: one bit per stored row
/// per position of the haystack. A search whose rows would pass it is refused before it reads a
/// byte (`error.HaystackTooLong`), and `Regex.longestHaystack` says the limit up front. Each stored
/// row has a word at the least, whatever the limit, so an empty haystack is never refused.
oracle: aegis.units.Bytes(usize) = .literal("2MiB"),
/// The largest dense DFA built ahead.
dense_dfa: aegis.units.Bytes(usize) = .literal("2MiB"),
