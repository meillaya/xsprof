const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Host CLI: scenario parsing, smolvm lifecycle, evidence, decision.
    const core_mod = b.addModule("xsprof", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "xsprof", .module = core_mod },
        },
    });
    if (target.result.os.tag == .linux) {
        exe_mod.link_libc = true;
        core_mod.link_libc = true;
    }
    const exe = b.addExecutable(.{ .name = "xsprof", .root_module = exe_mod });
    b.installArtifact(exe);

    // Guest-side static binaries mounted into the microVM.
    const guest_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .musl,
    });
    const guest_mod = b.createModule(.{
        .root_source_file = b.path("src/guest.zig"),
        .target = guest_target,
        .optimize = .ReleaseSafe,
    });
    const guest_exe = b.addExecutable(.{ .name = "xsprof-guest", .root_module = guest_mod });
    b.installArtifact(guest_exe);
    const guest_step = b.step("guest", "Build the static lab guest agent");
    guest_step.dependOn(&guest_exe.step);

    const workload_mod = b.createModule(.{
        .root_source_file = b.path("src/workload.zig"),
        .target = guest_target,
        .optimize = .ReleaseSafe,
    });
    const workload_exe = b.addExecutable(.{ .name = "xsprof-workload", .root_module = workload_mod });
    b.installArtifact(workload_exe);
    const workload_step = b.step("workload", "Build the static workload runner");
    workload_step.dependOn(&workload_exe.step);

    const run_step = b.step("run", "Run xsprof");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // Unit tests for the host product modules.
    const mod_tests = b.addTest(.{ .root_module = core_mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // The workload runner is Linux-only; its measurement loop is host-tested
    // on a Linux build host (a one-second run).
    var workload_tests_step: ?*std.Build.Step.Run = null;
    if (b.graph.host.result.os.tag == .linux) {
        const workload_test_mod = b.createModule(.{
            .root_source_file = b.path("src/workload.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        });
        const workload_tests = b.addTest(.{ .root_module = workload_test_mod });
        workload_tests_step = b.addRunArtifact(workload_tests);
    }

    // Schema-conformance root for the committed scenario contract.
    const schema_core_mod = b.createModule(.{
        .root_source_file = b.path("src/core/schema.zig"),
        .target = target,
        .optimize = optimize,
    });
    const schema_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/schema.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "xsprof-schema", .module = schema_core_mod },
        },
    });
    const schema_tests = b.addTest(.{ .root_module = schema_test_mod });
    const run_schema_tests = b.addRunArtifact(schema_tests);

    const test_step = b.step("test", "Run unit, schema, and workload tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_schema_tests.step);
    if (workload_tests_step) |run_workload_tests| test_step.dependOn(&run_workload_tests.step);

    const fmt = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("build.zig.zon"),
            b.path("src"),
            b.path("tests"),
            b.path("tools"),
        },
        .check = true,
    });
    const fmt_step = b.step("fmt-check", "Check Zig formatting");
    fmt_step.dependOn(&fmt.step);

    const lines = b.addSystemCommand(&.{ "sh", "qa/lines.sh" });
    const lines_step = b.step("lines", "Enforce the source responsibility limit");
    lines_step.dependOn(&lines.step);

    const script_syntax = b.addSystemCommand(&.{ "sh", "qa/script_syntax.sh" });
    const script_syntax_step = b.step("script-syntax", "Syntax-check every tracked shell script");
    script_syntax_step.dependOn(&script_syntax.step);

    const no_mutation = b.addSystemCommand(&.{ "sh", "qa/no_host_mutation.sh" });
    const no_mutation_step = b.step("no-host-mutation", "Host code never mutates the scheduler or /proc/sys");
    no_mutation_step.dependOn(&no_mutation.step);

    const repo_size = b.addSystemCommand(&.{ "sh", "qa/repo_size.sh" });
    const repo_size_step = b.step("repo-size", "Enforce tracked-tree size budgets");
    repo_size_step.dependOn(&repo_size.step);

    const version_sync = b.addSystemCommand(&.{ "sh", "qa/version_sync.sh" });
    const version_sync_step = b.step("version-sync", "Versions agree across manifest, runtime, changelog, and README");
    version_sync_step.dependOn(&version_sync.step);

    const cli_smoke = b.addSystemCommand(&.{ "sh", "qa/cli_smoke.sh" });
    cli_smoke.step.dependOn(b.getInstallStep());
    const cli_smoke_step = b.step("cli-smoke", "Deterministic CLI help/usage/refusal behavior");
    cli_smoke_step.dependOn(&cli_smoke.step);

    const check = b.step("check", "Fast local gate: format, limits, contracts, tests");
    check.dependOn(&fmt.step);
    check.dependOn(&version_sync.step);
    check.dependOn(&lines.step);
    check.dependOn(&script_syntax.step);
    check.dependOn(&no_mutation.step);
    check.dependOn(&repo_size.step);
    check.dependOn(&cli_smoke.step);
    check.dependOn(&run_mod_tests.step);
    check.dependOn(&run_schema_tests.step);
    if (workload_tests_step) |run_workload_tests| check.dependOn(&run_workload_tests.step);

    const check_ci = b.step("check-ci", "Full CI gate: check plus documentation links");
    check_ci.dependOn(check);
    const docs_links = b.addSystemCommand(&.{ "sh", "qa/docs_links.sh" });
    const docs_links_step = b.step("docs-links", "Check relative links in tracked markdown");
    docs_links_step.dependOn(&docs_links.step);
    check_ci.dependOn(&docs_links.step);

    // Host-only real gate: KVM, smolvm, both kernel builds. Never in CI.
    // Host-only: needs a CONFIG_SCHED_CLASS_EXT=y kernel and a matching
    // scheduler binary supplied through the environment. Never in CI.
    const sched_ext_smoke = b.addSystemCommand(&.{ "sh", "qa/sched_ext_smoke.sh" });
    sched_ext_smoke.step.dependOn(b.getInstallStep());
    const sched_ext_smoke_step = b.step("sched-ext-smoke", "KVM sched_ext arm gate (needs supplied artifacts)");
    sched_ext_smoke_step.dependOn(&sched_ext_smoke.step);

    // Host-only: proves `xsprof bisect` locates a known regression commit.
    const bisect_demo = b.addSystemCommand(&.{ "sh", "qa/bisect_demo.sh" });
    bisect_demo.step.dependOn(b.getInstallStep());
    const bisect_demo_step = b.step("bisect-demo", "KVM gate: bisect locates a known regression");
    bisect_demo_step.dependOn(&bisect_demo.step);

    // Host-only: records a benchmark result and leaves its evidence behind.
    const benchmark = b.addSystemCommand(&.{ "sh", "qa/benchmark.sh" });
    benchmark.step.dependOn(b.getInstallStep());
    const benchmark_step = b.step("benchmark", "KVM: run a benchmark scenario and keep its evidence");
    benchmark_step.dependOn(&benchmark.step);

    const lab_smoke = b.addSystemCommand(&.{ "sh", "qa/lab_smoke.sh" });
    lab_smoke.step.dependOn(b.getInstallStep());
    const lab_smoke_step = b.step("lab-smoke", "KVM-only two-arm A/B host gate");
    lab_smoke_step.dependOn(&lab_smoke.step);
}
