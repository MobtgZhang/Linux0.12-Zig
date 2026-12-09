//! 包根：按原 Linux 0.12 目录含义划分子模块（均为 Zig，目标 x86_64 长模式 / UEFI 引导）。
//! 参考：https://github.com/sky-big/Linux-0.12
//!
//! - `boot/` — UEFI 阶段（获取内存图、ExitBootServices 后进入内核）
//! - `kernel/`、`mm/`、`fs/`、`lib/`、`init/` — 内核本体

pub const boot_info = @import("boot_info.zig");
pub const kernel = @import("kernel/root.zig");
pub const mm = @import("mm/root.zig");
pub const fs = @import("fs/root.zig");
pub const lib = @import("lib/root.zig");
pub const init = @import("init/root.zig");

test {
    _ = fs.vfs;
    _ = mm.frame;
    _ = @import("mm/user_space.zig");
    _ = @import("mm/swap.zig");
    _ = @import("fs/aout.zig");
    _ = @import("user/syntax.zig");
    _ = @import("user/glob.zig");
    _ = @import("kernel/terminal.zig");
}
