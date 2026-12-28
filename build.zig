const std = @import("std");

/// What a project that depends on spectra builds: the `spectra` module.
/// The tests, checks and gate are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    _ = spectraModule(b, b, target, optimize);
}

fn spectraModule(b: *std.Build, p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const module = b.addModule("spectra", .{ .root_source_file = p.path("src/spectra.zig"), .target = target, .optimize = optimize });
    addSourceImports(b, p, module, target, optimize);
    return module;
}

/// What spectra's sources import: aegis, xenoglyph, ladar, and the prefilter kernels that need
/// instructions beyond the target's baseline, each a module of its own built with them (Zig sets
/// CPU features per module), entered only where ladar says the CPU has them. `kernels_teddy` is
/// the scan they share, generic and inline, so each compiles it with its own instructions.
fn addSourceImports(b: *std.Build, p: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    const aegis = p.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    module.addImport("aegis", aegis);
    module.addImport("xenoglyph", p.dependency("xenoglyph", .{ .target = target, .optimize = optimize }).module("xenoglyph"));
    module.addImport("ladar", p.dependency("ladar", .{ .target = target, .optimize = optimize }).module("ladar"));
    const teddy = b.createModule(.{
        .root_source_file = p.path("src/kernels/teddy.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "aegis", .module = aegis }},
    });
    module.addImport("kernels_teddy", teddy);
    const Kernel = struct { name: []const u8, source: []const u8, features: std.Target.Cpu.Feature.Set };
    const kernels: []const Kernel = switch (target.result.cpu.arch) {
        .aarch64 => comptime &.{
            .{ .name = "kernels_arm_neon", .source = "arm_neon", .features = std.Target.aarch64.featureSet(&.{.neon}) },
        },
        .x86_64 => comptime &.{
            .{ .name = "kernels_x86_ssse3", .source = "x86_ssse3", .features = std.Target.x86.featureSet(&.{.ssse3}) },
            .{ .name = "kernels_x86_avx2", .source = "x86_avx2", .features = std.Target.x86.featureSet(&.{.avx2}) },
        },
        else => &.{},
    };
    for (kernels) |k| {
        var query = std.Target.Query.fromTarget(&target.result);
        query.cpu_features_sub.removeFeatureSet(k.features);
        query.cpu_features_add.addFeatureSet(k.features);
        const kernel = b.createModule(.{
            .root_source_file = p.path(b.fmt("src/kernels/{s}.zig", .{k.source})),
            .target = b.resolveTargetQuery(query),
            .optimize = optimize,
            .imports = &.{.{ .name = "kernels_teddy", .module = teddy }},
        });
        module.addImport(k.name, kernel);
    }
}

/// spectra's development: its tests and checks under preflight's gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const package = b.dependency("spectra", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const filters = if (test_filter) |filter| &.{filter} else &.{};
    const teddy_avx2 = b.option(bool, "teddy-avx2", "The Teddy on AVX2 job's build: the tests take the Teddy test that fails unless the AVX2 kernel runs") orelse false;
    // A failed assertion ends its process, so the suite sees one in a program of its own.
    const mistakes = b.addExecutable(.{
        .name = "spectra-mistakes",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/mistakes.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "spectra", .module = package.module("spectra") }},
        }),
    });
    const tests = b.addTest(.{ .name = "spectra-tests", .filters = filters, .root_module = testModule(b, p, mistakes.getEmittedBin(), target, optimize, false) });
    const check = b.step("check", "Compile the tests without running them");
    const test_step = b.step("test", "Run the tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    check.dependOn(&tests.step);
    // A struct a match's groups cannot be read into does not compile, and says why.
    if (test_filter == null or std.mem.find(u8, "fields", test_filter.?) != null) {
        for (fields_rejections, 0..) |message, case| {
            const rejection_options = b.addOptions();
            rejection_options.addOption(usize, "case", case);
            const rejected = b.addObject(.{
                .name = b.fmt("fields-rejected-{d}", .{case}),
                .root_module = b.createModule(.{
                    .root_source_file = p.path("src/testing/fields_rejected.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "spectra", .module = package.module("spectra") }},
                }),
            });
            rejected.root_module.addOptions("rejection_options", rejection_options);
            rejected.expect_errors = .{ .contains = message };
            test_step.dependOn(&rejected.step);
            check.dependOn(&rejected.step);
        }
    }
    // The README's examples, run as part of the tests.
    const example = b.addExecutable(.{
        .name = "usage",
        .root_module = b.createModule(.{ .root_source_file = p.path("examples/usage.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "spectra", .module = package.module("spectra") }} }),
    });
    const examples = b.step("examples", "Build and run the usage example");
    examples.dependOn(&b.addRunArtifact(example).step);
    test_step.dependOn(examples);
    check.dependOn(&example.step);
    b.getInstallStep().dependOn(&tests.step);
    // The release tier's "Teddy on AVX2" job (ci/workflow.json, `-Dteddy-avx2=true`): the Teddy
    // test alone, ReleaseFast (LLVM, so ladar reports what the CPU has), required to run the AVX2
    // kernel, its line naming the kernel in the job's log. A CPU without AVX2 fails it: it never
    // passes on SSSE3. It joins the tests before addCi, so preflight's runner runs it.
    const teddy_step = b.step("teddy-avx2", "Run the Teddy test on this CPU's AVX2 kernel, ReleaseFast (-Dteddy-avx2=true); fails where the CPU has no AVX2");
    if (teddy_avx2) {
        const teddy = b.addTest(.{ .name = "teddy-avx2", .filters = &.{"Teddy runs on the widest kernel"}, .root_module = testModule(b, p, mistakes.getEmittedBin(), target, .fast, true) });
        const teddy_run = b.addRunArtifact(teddy);
        test_step.dependOn(&teddy_run.step);
        teddy_step.dependOn(&teddy_run.step);
    } else teddy_step.dependOn(&b.addFail("teddy-avx2 is the Teddy on AVX2 job's build: run it with -Dteddy-avx2=true").step);
    // A project that depends on spectra by path, with aegis, xenoglyph and ladar to fetch: the
    // build a consumer gets.
    tools.preflight.addConsumerCheck(b, p, .{ .package = "spectra", .program = p.path("ci/consumer.zig") });
    // The release tier runs every property under Zig's fuzzer (each shakedown property is a
    // fuzz target: the parsers, translation, compilation and every engine against its oracle)
    // and the suite with safety on.
    tools.preflight.addCi(b, p, .{
        .tests = test_step,
        .hardened = .{ .fuzz_step = "test", .tsan_step = "test" },
        // The benchmark rows (bench/main.zig): CI compiles them; timings are the running machine's.
        .bench = .{
            .programs = &.{.{ .name = "bench", .source = "bench/main.zig" }},
            .imports = tools.preflight.Bench.importsFrom(benchImports),
            .target = target,
            .optimize = optimize,
        },
    });
}

/// What each case of src/testing/fields_rejected.zig is refused with.
const fields_rejections = [_][]const u8{
    "a match is read into a struct, not u8",
    "a match is read into a struct with names, not struct { u8 }",
    "field 'a': no group of the pattern has its name",
    "field 'a': a group is not read as void without a `parse` of its own",
};

/// The tests' module. `mistakes` is the program the suite runs to see a caller's mistake stopped.
/// `require_avx2` is the "Teddy on AVX2" job's: its Teddy test fails unless the AVX2 kernel runs.
fn testModule(b: *std.Build, p: *std.Build, mistakes: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, require_avx2: bool) *std.Build.Module {
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    const strand = b.dependency("strand", .{ .target = target, .optimize = optimize });
    const job = b.addOptions();
    job.addOption(bool, "require_avx2", require_avx2);
    const programs = b.addOptions();
    programs.addOptionPath("mistakes", mistakes);
    const module = b.createModule(.{
        .root_source_file = p.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "shakedown", .module = shakedown.module("shakedown") },
            .{ .name = "strand", .module = strand.module("strand") },
            .{ .name = "regex_suite", .module = regexSuite(b, p) },
            .{ .name = "v8_verdicts", .module = embedded(b, p, "testdata/v8/matches.json") },
            .{ .name = "v8_replace", .module = embedded(b, p, "testdata/v8/replace.json") },
            .{ .name = "teddy_job", .module = job.createModule() },
            .{ .name = "test_programs", .module = programs.createModule() },
        },
    });
    addSourceImports(b, p, module, target, optimize);
    return module;
}

/// spectra again, in the mode a benchmark builds in: an imported module keeps its own mode, so a
/// ReleaseFast benchmark over the Debug module would time the Debug module.
fn benchImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const p = b.dependency("spectra", .{ .target = target, .optimize = optimize }).builder;
    const module = b.createModule(.{ .root_source_file = p.path("src/spectra.zig"), .target = target, .optimize = optimize });
    addSourceImports(b, p, module, target, optimize);
    return b.allocator.dupe(std.Build.Module.Import, &.{.{ .name = "spectra", .module = module }}) catch @panic("OOM");
}

/// regex's own test suite: the files regex 1.13.1 loads, its testdata vendored in testdata/regex.
const regex_suite = [_][]const u8{
    "anchored",        "bytes",                 "crazy",        "crlf",               "earliest",
    "empty",           "expensive",             "flags",        "iter",               "leftmost-all",
    "line-terminator", "misc",                  "multiline",    "no-unicode",         "overlapping",
    "regression",      "set",                   "substring",    "unicode",            "utf8",
    "word-boundary",   "word-boundary-special", "fowler/basic", "fowler/nullsubexpr", "fowler/repetition",
};

/// A module that embeds each file of regex's suite: `files`, its names and bytes.
fn regexSuite(b: *std.Build, p: *std.Build) *std.Build.Module {
    const files = b.addWriteFiles();
    var source: std.ArrayList(u8) = .empty;
    source.appendSlice(b.allocator, "pub const files = [_]struct { name: []const u8, bytes: []const u8 }{\n") catch @panic("out of memory");
    for (regex_suite) |name| {
        _ = files.addCopyFile(p.path(b.fmt("testdata/regex/{s}.toml", .{name})), b.fmt("{s}.toml", .{name}));
        source.appendSlice(b.allocator, b.fmt("    .{{ .name = \"{s}\", .bytes = @embedFile(\"{s}.toml\") }},\n", .{ name, name })) catch @panic("out of memory");
    }
    source.appendSlice(b.allocator, "};\n") catch @panic("out of memory");
    return b.createModule(.{ .root_source_file = files.add("regex_suite.zig", source.items) });
}

/// A module whose `bytes` are one file's.
fn embedded(b: *std.Build, p: *std.Build, path: []const u8) *std.Build.Module {
    const files = b.addWriteFiles();
    _ = files.addCopyFile(p.path(path), "data");
    return b.createModule(.{ .root_source_file = files.add("embedded.zig", "pub const bytes = @embedFile(\"data\");\n") });
}
