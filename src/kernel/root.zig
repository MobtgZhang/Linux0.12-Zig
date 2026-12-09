//! 原 Linux 0.12 kernel/ 逻辑用 Zig（x86_64 长模式）实现

pub const printk = @import("printk.zig");
pub const panic = @import("panic.zig");
pub const sched = @import("sched.zig");
pub const serial = @import("serial.zig");
pub const syscall = @import("syscall.zig");
pub const traps = @import("traps.zig"); // trap_init, 异常/IDT
