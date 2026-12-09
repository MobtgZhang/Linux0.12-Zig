//! Linux0.12-Zig：生成可在 QEMU+OVMF 下启动的 x86_64 UEFI 映像（Zig 自带 UEFI/PE）。

const std = @import("std");
const Optimize = enum { Debug, ReleaseSafe, ReleaseFast, ReleaseSmall };

pub fn build(b: *std.Build) void {
    const mode = b.option(Optimize, "optimize", "Optimization mode") orelse .Debug;
    const optimize: std.builtin.OptimizeMode = switch (mode) {
        .Debug => std.builtin.OptimizeMode.Debug,
        .ReleaseSafe => std.builtin.OptimizeMode.ReleaseSafe,
        .ReleaseFast => std.builtin.OptimizeMode.ReleaseFast,
        .ReleaseSmall => std.builtin.OptimizeMode.ReleaseSmall,
    };

    // Debug 默认开；Release 默认关；可随时 `-Dboot-log=true|false` 覆盖。
    const boot_log = b.option(bool, "boot-log", "UEFI/内核早期详细日志（Debug 构建默认开启）") orelse (mode == .Debug);

    const build_opts = b.addOptions();
    build_opts.addOption(bool, "boot_log", boot_log);
    // 只 createModule 一次，避免 boot 与 linux012 子模块各生成一份 options 导致冲突
    const build_opts_mod = build_opts.createModule();

    const uefi_query = std.Target.Query.parse(.{ .arch_os_abi = "x86_64-uefi" }) catch unreachable;
    const uefi_target = b.resolveTargetQuery(uefi_query);
    const user_query = std.Target.Query.parse(.{ .arch_os_abi = "x86-freestanding-none", .cpu_features = "i386" }) catch unreachable;
    const shell = b.addExecutable(.{
        .name = "shell",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/shell.zig"),
            .target = b.resolveTargetQuery(user_query),
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .pic = false,
        }),
    });
    shell.setLinkerScript(b.path("src/user/shell.ld"));
    const shell_text = shell.addObjCopy(.{ .format = .binary, .only_section = ".text" });

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = uefi_target,
        .optimize = optimize,
        .single_threaded = true,
    });
    root_mod.addImport("build_options", build_opts_mod);
    root_mod.addAnonymousImport("builtin_shell", .{ .root_source_file = shell_text.getOutput() });

    const boot_mod = b.createModule(.{
        .root_source_file = b.path("src/boot/uefi_main.zig"),
        .target = uefi_target,
        .optimize = optimize,
        .single_threaded = true,
    });
    boot_mod.addImport("linux012", root_mod);
    boot_mod.addImport("build_options", build_opts_mod);

    const bootx64 = b.addExecutable(.{
        .name = "BOOTX64",
        .root_module = boot_mod,
    });
    const Subsystem = @TypeOf(bootx64.subsystem.?);
    bootx64.subsystem = if (@hasField(Subsystem, "efi_application")) .efi_application else .EfiApplication;

    b.installArtifact(bootx64);
}
