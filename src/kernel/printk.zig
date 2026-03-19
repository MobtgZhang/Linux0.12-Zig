//! 内核打印（对应原 Linux 0.12 kernel/printk.c）
//! 通过 init 设置的 output_callback 输出到 UEFI 控制台或其它后端。

const std = @import("std");

/// 由 init 在启动时设置（如 UEFI ConOut）
pub var output_callback: ?*const fn ([]const u8) void = null;

const PRINTK_BUF_SIZE = 512;
var printk_buf: [PRINTK_BUF_SIZE]u8 = undefined;

/// 简单格式化并输出：支持 %s %d %u %x %c %%
pub fn printk(comptime fmt: []const u8, args: anytype) void {
    var buf: [PRINTK_BUF_SIZE]u8 = undefined;
    const out = std.fmt.bufPrint(&buf, fmt, args) catch return;
    if (output_callback) |cb| {
        cb(out);
    }
}

/// 直接输出字节（供 callback 内部转 UTF-16 等）
pub fn printkRaw(bytes: []const u8) void {
    if (output_callback) |cb| {
        cb(bytes);
    }
}
