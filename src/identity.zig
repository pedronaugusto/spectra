//! Compiled patterns' identities. Each `Regex` and `Set` takes one when it is compiled, and what is
//! made for it (a cache, a match) carries the same: what belongs to another is told apart in every
//! build, whatever shape the two share and wherever they lie in memory.
const aegis = @import("aegis");

/// An identity, as the atomic cell holds it.
const Serial = enum(u64) { _ };

var next: aegis.Atomic(Serial) = .init(@fromBackingInt(0));

/// An identity no other compiled pattern or set of the process has.
pub fn take() u64 {
    var seen = next.load(.monotonic);
    while (next.cmpxchgWeak(seen, @fromBackingInt(@backingInt(seen) +% 1), .monotonic, .monotonic)) |now| seen = now;
    return @backingInt(seen);
}
