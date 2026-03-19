//! 内核恐慌（对应原 Linux 0.12 kernel/panic.c）

const printk = @import("printk.zig");

pub fn panic(msg: []const u8) noreturn {
    printk.printk("Kernel panic: {s}\r\n", .{msg});
    halt();
}

pub fn halt() noreturn {
    while (true) {
        asm volatile ("cli; hlt");
    }
}
