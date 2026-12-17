//! The memory a test's patterns take one after another, each in the pages the last one's left:
//! for the tests that compile a pattern or a set per case, or per pattern of a corpus. A cache
//! takes its engines' budgets when it is made (two megabytes each lazy DFA, by default) and a
//! safe build's allocator writes every block it hands out, so a test that compiled each through
//! the testing allocator moved tens of gigabytes through fresh memory in a run; under
//! ThreadSanitizer a process's memory follows that, not what is live (the V8 verdicts' 28 GB,
//! 3 GB at its peak), past what a hosted runner has. Tests only.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Reused = @This();

arena: std.heap.ArenaAllocator,

/// From `backing`: the testing allocator in a test that ends with its own `deinit`, the page
/// allocator in a check context, whose memory outlives each input the fuzzer checks alone.
pub fn init(backing: Allocator) Reused {
    return .{ .arena = .init(backing) };
}

pub fn deinit(r: *Reused) void {
    r.arena.deinit();
}

/// The next pattern's allocator: what the last one allocated is gone, its pages kept. Nothing
/// allocated before may be used after.
pub fn next(r: *Reused) Allocator {
    _ = r.arena.reset(.retain_capacity);
    return r.arena.allocator();
}
