const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    root_module.addCSourceFile(.{
        .file = b.path("src/pw_bridge.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra" },
    });
    root_module.linkSystemLibrary("libpipewire-0.3", .{});
    root_module.linkSystemLibrary("libsystemd", .{});

    const exe = b.addExecutable(.{
        .name = "easy-record",
        .root_module = root_module,
    });
    b.installArtifact(exe);

    // `zig build install-user` puts the binary on PATH; -Ddest=... overrides the target path.
    const dest = b.option([]const u8, "dest", "install destination (default: $HOME/.local/bin/easy-record)");
    const install_user = if (dest) |d| blk: {
        const cmd = b.addSystemCommand(&.{ "install", "-Dm755" });
        cmd.addArtifactArg(exe);
        cmd.addArg(d);
        break :blk cmd;
    } else blk: {
        // $HOME has to be expanded by the shell itself; an argument string would stay literal.
        const cmd = b.addSystemCommand(&.{ "sh", "-c", "install -Dm755 \"$1\" \"$HOME/.local/bin/easy-record\"", "install" });
        cmd.addArtifactArg(exe);
        break :blk cmd;
    };
    install_user.has_side_effects = true;
    const install_user_step = b.step("install-user", "Install easy-record to ~/.local/bin");
    install_user_step.dependOn(&install_user.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run easy-record");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
