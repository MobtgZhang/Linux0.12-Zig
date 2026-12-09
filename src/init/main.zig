const kernel = @import("../kernel/root.zig");
const frame = @import("../mm/frame.zig");
const vfs = @import("../fs/vfs.zig");
const BootInfo = @import("../boot_info.zig").BootInfo;
const serial = @import("../kernel/serial.zig");
const monitor = @import("monitor.zig");
const user_cpu = @import("../kernel/user_cpu.zig");
const ata = @import("../kernel/ata.zig");
const swap = @import("../mm/swap.zig");
const options = @import("build_options");
var root: vfs.Minix = undefined;

pub fn kernel_main(boot_info: *const BootInfo, root_image: ?[]u8) noreturn {
    kernel.printk.output_callback = serial.write;
    kernel.sched.boot_time = boot_info.unix_seconds;
    frame.init(boot_info);
    if (options.boot_log) kernel.printk.printk("[init] {d} free physical pages\r\n", .{frame.freeCount()});
    user_cpu.init();
    kernel.traps.trapInit();
    kernel.traps.enableTimer();
    const image = root_image orelse (ata.load(.master) catch |err| {
        kernel.printk.printk("[init] ATA root disk: {s}\r\n", .{@errorName(err)});
        kernel.panic.panic("cannot read root disk");
    });
    root = (if (image) |bytes| vfs.Minix.mountWritable(bytes) else vfs.defaultRoot(@embedFile("builtin_shell"))) catch |err| {
        kernel.printk.printk("[init] mount root failed: {s}\r\n", .{@errorName(err)});
        kernel.panic.panic("cannot mount Minix V1 root");
    };
    if (options.boot_log) kernel.printk.printk("[init] mounted Minix V1 ({d} inodes, {d} blocks)\r\n", .{ root.inode_count, root.zone_count });
    if (swap.init()) |pages| {
        if (pages) |count| kernel.printk.printk("[init] swap enabled ({d} pages)\r\n", .{count});
    } else |err| kernel.printk.printk("[init] swap disk: {s}\r\n", .{@errorName(err)});
    if (kernel.syscall.prepare(root, boot_info)) |_| {
        if (options.boot_log) kernel.printk.printk("[init] entering i386 user mode\r\n", .{});
        kernel.syscall.start();
    } else |err| {
        if (err != error.NotFound or options.boot_log) kernel.printk.printk("[init] using kernel console: {s}\r\n", .{@errorName(err)});
    }
    kernel.sched.spawn(startMonitor) catch kernel.panic.panic("cannot start console task");
    kernel.sched.idle();
}

fn startMonitor() noreturn {
    monitor.run(root);
}
