//! Compiled patterns' identities. Each `Regex` and `Set` takes one when it is compiled, and what is
//! made for it (a cache, a match) carries the same: what belongs to another is told apart in every
//! build, whatever shape the two share and wherever they lie in memory.
const aegis = @import("aegis");
const expect = @import("shakedown").expect;

/// An identity, as the cell holds it.
const Serial = enum(u64) { _ };

/// Not every 32-bit target has an atomic of 64 bits: where the target's word is shorter than an
/// identity, the count is behind a lock.
var next: Count(@bitSizeOf(usize) >= @bitSizeOf(Serial)) = .{};

/// An identity no other compiled pattern or set of the process has.
pub fn take() u64 {
    return next.take();
}

/// The identities given so far: one atomic, or a count held for one addition at a time.
fn Count(comptime atomic: bool) type {
    return struct {
        cell: if (atomic) aegis.Atomic(Serial) else aegis.Guarded(Serial) = .init(@fromBackingInt(0)),

        fn take(c: *@This()) u64 {
            return if (atomic) c.exchange() else c.locked();
        }

        fn exchange(c: *@This()) u64 {
            var seen = c.cell.load(.monotonic);
            while (c.cell.cmpxchgWeak(seen, after(seen), .monotonic, .monotonic)) |now| seen = now;
            return @backingInt(seen);
        }

        fn locked(c: *@This()) u64 {
            var guard = c.cell.acquire();
            defer guard.deinit();
            const taken = guard.value().*;
            guard.value().* = after(taken);
            return @backingInt(taken);
        }
    };
}

fn after(serial: Serial) Serial {
    return @fromBackingInt(@backingInt(serial) +% 1);
}

test "each identity is taken once, by an atomic or behind a lock" {
    var locked: Count(false) = .{};
    for (0..3) |want| try expect.equal(@as(u64, want), locked.take());
    if (@bitSizeOf(usize) < @bitSizeOf(Serial)) return;
    var atomic: Count(true) = .{};
    for (0..3) |want| try expect.equal(@as(u64, want), atomic.take());
}
