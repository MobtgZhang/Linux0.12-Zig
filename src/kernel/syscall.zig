//! 系统调用入口骨架（对应原 Linux 0.12 kernel/sys_call.s + sys.c）
//! 系统调用号与参数约定后续与 libc/用户态对齐。

pub const NR_syscalls: usize = 0; // 占位，后续增加 open/read/write/exit 等

/// 系统调用表：由陷阱处理程序根据号调用
pub const SyscallFn = *const fn (args: [6]u64) u64;
pub var syscall_table: [NR_syscalls]?SyscallFn = [_]?SyscallFn{null} ** NR_syscalls;

/// 默认未实现，返回 -1 (ENOSYS)
pub fn sys_ni_syscall(args: [6]u64) u64 {
    _ = args;
    return @as(u64, @bitCast(@as(i64, -1)));
}
