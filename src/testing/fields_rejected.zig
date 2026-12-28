//! Compile-error fixtures: structs a match's groups are not read into. What each case is refused
//! with is in build.zig.
const spectra = @import("spectra");
const options = @import("rejection_options");

export fn rejected() usize {
    return switch (options.case) {
        0 => @sizeOf(spectra.Fields(u8, null)),
        1 => @sizeOf(spectra.Fields(struct { u8 }, null)),
        2 => @sizeOf(spectra.Fields(struct { a: u8 }, "(b)")),
        3 => @sizeOf(spectra.Fields(struct { a: void }, null)),
        else => unreachable,
    };
}
