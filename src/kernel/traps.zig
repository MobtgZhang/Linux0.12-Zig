//! 异常/陷阱与 IDT 骨架（对应原 Linux 0.12 kernel/traps.c）
//! x86_64 下需设置 IDT，此处先声明接口，实际加载由 init/asm 完成。

const printk = @import("printk.zig");
const panic = @import("panic.zig");

/// 陷阱/中断初始化（对应 trap_init()）；当前为占位，后续可加载 IDT
pub fn trapInit() void {
    _ = printk;
}

/// 除零等故障处理（占位）
pub fn handleDivideError() noreturn {
    printk.printk(" trap: divide error\r\n", .{});
    panic.halt();
}

/// 断点
pub fn handleDebug() void {
    printk.printk(" trap: debug\r\n", .{});
}

/// 通用保护 fault
pub fn handleGpFault() noreturn {
    printk.printk(" trap: general protection fault\r\n", .{});
    panic.halt();
}

/// 页 fault（后续可在此做按需分页）
pub fn handlePageFault(fault_addr: u64, error_code: u64) noreturn {
    printk.printk(" trap: page fault at 0x{x}, code 0x{x}\r\n", .{ fault_addr, error_code });
    panic.halt();
}
