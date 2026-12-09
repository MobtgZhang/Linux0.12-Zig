//! 内核打印（对应原 Linux 0.12 kernel/printk.c）
//! 由 init 将输出回调连接到内核串口。

const std = @import("std");

pub var output_callback: ?*const fn ([]const u8) void = null;

const PRINTK_BUF_SIZE = 512;

pub fn printk(comptime fmt: []const u8, args: anytype) void {
    var buf: [PRINTK_BUF_SIZE]u8 = undefined;
    const out = std.fmt.bufPrint(&buf, fmt, args) catch return;
    printkRaw(out);
}

pub fn printkRaw(bytes: []const u8) void {
    if (output_callback) |cb| {
        cb(bytes);
    }
}
