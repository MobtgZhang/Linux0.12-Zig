//! x86_64 UEFI 应用入口：仅转发到 `uefi_boot.zig`（引导链全部为 Zig，无 C shim）。
const uefi_boot = @import("uefi_boot.zig");

pub fn main() noreturn {
    uefi_boot.run();
}
