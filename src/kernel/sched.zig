//! 进程调度（对应原 Linux 0.12 kernel/sched.c + include/linux/sched.h）
//! 任务状态与 task_struct 核心字段与 Linux 0.12 一致，x86_64 下无 TSS/LDT。

/// 系统时钟滴答频率 (100Hz)，对应 HZ
pub const HZ: u32 = 100;

/// 进程状态（对应 TASK_RUNNING 等）
pub const TaskState = enum(i64) {
    running = 0,
    interruptible = 1,
    uninterruptible = 2,
    zombie = 3,
    stopped = 4,
};

/// 任务控制块（对应 task_struct 核心字段，与 sched.h 对齐）
pub const TaskStruct = struct {
    state: i64 = 0,
    counter: i64 = 0,
    priority: i64 = 0,
    signal: i64 = 0,
    blocked: i64 = 0,
    exit_code: i32 = 0,
    pid: i64 = 0,
    pgrp: i64 = 0,
    session: i64 = 0,
    leader: i64 = 0,
    kernel_stack: u64 = 0,
};

/// 当前运行的任务（对应 current 宏）
pub var current: ?*TaskStruct = null;

/// 空闲任务（任务 0，对应 FIRST_TASK）
var idle_task: TaskStruct = .{
    .state = @intFromEnum(TaskState.running),
    .pid = 0,
    .counter = 0,
    .priority = 0,
};

/// 调度初始化（对应 sched_init()）：加载任务 0 为当前任务
pub fn schedInit() void {
    idle_task.state = @intFromEnum(TaskState.running);
    idle_task.counter = 0;
    idle_task.priority = 0;
    current = &idle_task;
}
