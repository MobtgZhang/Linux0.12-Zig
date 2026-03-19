//! Linux0.12-Zig：生成可在 QEMU+OVMF 下启动的 x86_64 UEFI 映像（Zig 自带 UEFI/PE）。

const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    // Debug 默认开；Release 默认关；可随时 `-Dboot-log=true|false` 覆盖。
    const boot_log = b.option(bool, "boot-log", "UEFI/内核早期详细日志（Debug 构建默认开启）") orelse (optimize == .Debug);

    const build_opts = b.addOptions();
    build_opts.addOption(bool, "boot_log", boot_log);
    // 只 createModule 一次，避免 boot 与 linux012 子模块各生成一份 options 导致冲突
    const build_opts_mod = build_opts.createModule();

    const uefi_query = std.Target.Query.parse(.{ .arch_os_abi = "x86_64-uefi" }) catch unreachable;
    const uefi_target = b.resolveTargetQuery(uefi_query);

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = uefi_target,
        .optimize = optimize,
        .single_threaded = true,
    });
    root_mod.addImport("build_options", build_opts_mod);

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
    bootx64.subsystem = .EfiApplication;

    b.installArtifact(bootx64);

    const qemu = b.step("qemu-uefi", "QEMU + OVMF 启动 BOOTX64.EFI");
    const run_qemu = b.addSystemCommand(&.{b.pathFromRoot("tools/run_uefi_qemu.sh")});
    run_qemu.step.dependOn(b.getInstallStep());
    qemu.dependOn(&run_qemu.step);
}
