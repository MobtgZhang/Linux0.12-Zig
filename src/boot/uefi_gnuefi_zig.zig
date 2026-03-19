//! 历史遗留：曾与 C 版 GNU-EFI shim + `tools/build_gnuefi_ld.sh` 配合使用，该链路已移除。
//! 当前引导仅用 `zig build` / `./run.sh`：`uefi_main.zig` → `uefi_boot.zig`（纯 Zig UEFI PE）。
const std = @import("std");

extern fn zig_console_out(s: [*:0]const u16) callconv(.c) void;

export fn zig_uefi_main() callconv(.{ .x86_64_win = .{} }) usize {
    zig_console_out(std.unicode.utf8ToUtf16LeStringLiteral(
        "GNU-UEFI ld path: Zig + libgnuefi\r\n",
    ));
    while (true) {
        asm volatile ("cli; hlt");
    }
}
