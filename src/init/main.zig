//! 内核入口与早期初始化（对应原 Linux 0.12 init/main.c，x86_64 版）
//! 初始化顺序参考 main.c：mem_init → trap_init → sched_init → buffer_init → mount_root 等。

const kernel = @import("../kernel/root.zig");
const mm = @import("../mm/root.zig");
const fs = @import("../fs/root.zig");
const boot_info_type = @import("../boot_info.zig");
const build_options = @import("build_options");

/// 控制台输出回调：接收 UTF-8 字节并输出（由 UEFI 层实现并传入）
pub const ConsoleOutputFn = *const fn ([]const u8) void;

/// 内核主入口：由 UEFI 在 ExitBootServices 后调用；boot_info 为 UEFI 内存图等
pub fn kernel_main(console_output: ConsoleOutputFn, boot_info_opt: ?*const boot_info_type.BootInfo) noreturn {
    kernel.printk.output_callback = console_output;

    if (build_options.boot_log) {
        kernel.printk.printk("[init] kernel_main: boot_info {s}\r\n", .{
            if (boot_info_opt) |_| "present" else "null",
        });
    }

    // 对应 main.c：mem_init(main_memory_start, memory_end)
    mm.frame.init(boot_info_opt);
    // 对应 trap_init()
    kernel.traps.trapInit();
    // 对应 sched_init()
    kernel.sched.schedInit();
    // 对应 buffer_init(buffer_memory_end)；此处为占位，仅建结构
    fs.vfs.bufferInit();
    // 对应 mount_root()
    fs.vfs.mountRoot();

    kernel.printk.printk("Linux 0.12-Zig (x86_64 UEFI): init done.\r\n", .{});
    kernel.printk.printk("  mm ok, sched ok, vfs ok. Idle; halting.\r\n", .{});

    kernel.panic.halt();
}
