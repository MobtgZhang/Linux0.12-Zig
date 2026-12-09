const frame = @import("../mm/frame.zig");

const Task = struct {
    state: enum { running, sleeping } = .running,
    counter: u64 = 0,
    priority: u64 = 15,
    wake_at: u64 = 0,
    stack_pointer: usize = 0,
};

pub const HZ = 100;
pub const tick_us = 1_000_000 / HZ;
export var linux012_jiffies: u64 = 0;
pub var boot_time: u32 = 0;
var clock_adjustment: i64 = 0;

const max_tasks = 8;
const stack_pages = 4;
const Stack = [stack_pages * frame.PAGE_SIZE / @sizeOf(usize)]usize;
const Entry = *const fn () noreturn;
const ContextSwitch = *const fn (*usize, usize) callconv(.winapi) void;
const context_words = 10 * 2 + 8;
var tasks: [max_tasks]Task = @splat(.{});
var entries: [max_tasks - 1]Entry = undefined;
var task_count: usize = 1;
var current: usize = 0;
var last_switch: u64 = 0;

pub fn ticks() u64 {
    return @as(*const volatile u64, &linux012_jiffies).*;
}

pub fn wallTime() u32 {
    return @truncate(@as(u64, @bitCast(@divFloor(wallMicros(), 1_000_000))));
}

pub fn wallMicros() i64 {
    return @as(i64, boot_time) * 1_000_000 + @as(i64, @intCast(ticks())) * tick_us + clock_adjustment;
}

pub fn setWallTime(seconds: i32, microseconds: i32) void {
    const requested = @as(i64, seconds) * 1_000_000 + @divFloor(microseconds, tick_us) * tick_us;
    clock_adjustment = requested - @as(i64, boot_time) * 1_000_000 - @as(i64, @intCast(ticks())) * tick_us;
}

pub fn adjustWallTime(delta: i64) void {
    clock_adjustment += delta;
}

pub fn spawn(entry: Entry) error{ NoFreeTask, OutOfMemory }!void {
    if (task_count == tasks.len) return error.NoFreeTask;
    const index = task_count;
    const address = frame.allocContiguous(stack_pages) orelse return error.OutOfMemory;
    const stack: *align(frame.PAGE_SIZE) Stack = @ptrFromInt(address);
    entries[index - 1] = entry;
    const words = stack[stack.len - context_words - 6 ..];
    @memset(words, 0);
    words[context_words] = @intFromPtr(&startTask);
    tasks[index] = .{ .counter = 15, .stack_pointer = @intFromPtr(words.ptr) };
    task_count += 1;
}

fn startTask() callconv(.winapi) noreturn {
    asm volatile ("sti");
    entries[current - 1]();
}

pub fn sleepUntil(deadline: u64) void {
    asm volatile ("cli");
    if (ticks() < deadline) {
        tasks[current].wake_at = deadline;
        tasks[current].state = .sleeping;
        schedule();
    }
    asm volatile ("sti");
}

pub fn idle() noreturn {
    asm volatile ("cli");
    while (true) {
        asm volatile ("sti; hlt; cli");
        schedule();
    }
}

fn schedule() void {
    const now = ticks();
    tasks[current].counter -|= now -% last_switch;
    last_switch = now;

    for (tasks[1..task_count]) |*task| {
        if (task.state == .sleeping and now >= task.wake_at) task.state = .running;
    }
    var next: usize = 0;
    while (true) {
        var index = task_count;
        while (index > 1) {
            index -= 1;
            const task = &tasks[index];
            if (task.state == .running and (next == 0 or task.counter > tasks[next].counter)) next = index;
        }
        if (next == 0 or tasks[next].counter > 0) break;
        for (tasks[1..task_count]) |*task| task.counter = (task.counter >> 1) + task.priority;
    }

    if (next == current) return;
    const previous = current;
    current = next;
    const switchContext = @extern(ContextSwitch, .{ .name = "linux012_switch_context" });
    switchContext(&tasks[previous].stack_pointer, tasks[next].stack_pointer);
}

export fn linux012_switch_context() callconv(.naked) void {
    asm volatile (
        \\push %%rbp
        \\push %%rbx
        \\push %%rdi
        \\push %%rsi
        \\push %%r12
        \\push %%r13
        \\push %%r14
        \\push %%r15
        \\sub $160, %%rsp
        \\movdqu %%xmm6, 0(%%rsp)
        \\movdqu %%xmm7, 16(%%rsp)
        \\movdqu %%xmm8, 32(%%rsp)
        \\movdqu %%xmm9, 48(%%rsp)
        \\movdqu %%xmm10, 64(%%rsp)
        \\movdqu %%xmm11, 80(%%rsp)
        \\movdqu %%xmm12, 96(%%rsp)
        \\movdqu %%xmm13, 112(%%rsp)
        \\movdqu %%xmm14, 128(%%rsp)
        \\movdqu %%xmm15, 144(%%rsp)
        \\mov %%rsp, (%%rcx)
        \\mov %%rdx, %%rsp
        \\movdqu 0(%%rsp), %%xmm6
        \\movdqu 16(%%rsp), %%xmm7
        \\movdqu 32(%%rsp), %%xmm8
        \\movdqu 48(%%rsp), %%xmm9
        \\movdqu 64(%%rsp), %%xmm10
        \\movdqu 80(%%rsp), %%xmm11
        \\movdqu 96(%%rsp), %%xmm12
        \\movdqu 112(%%rsp), %%xmm13
        \\movdqu 128(%%rsp), %%xmm14
        \\movdqu 144(%%rsp), %%xmm15
        \\add $160, %%rsp
        \\pop %%r15
        \\pop %%r14
        \\pop %%r13
        \\pop %%r12
        \\pop %%rsi
        \\pop %%rdi
        \\pop %%rbx
        \\pop %%rbp
        \\retq
    );
}
