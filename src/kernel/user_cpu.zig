const std = @import("std");
const syscall = @import("syscall.zig");
const memory = @import("../mm/user_space.zig");

pub const Context = extern struct {
    edi: u64 = 0,
    esi: u64 = 0,
    ebp: u64 = 0,
    edx: u64 = 0,
    ecx: u64 = 0,
    ebx: u64 = 0,
    eax: u64 = 0,
    eip: u64,
    cs: u64 = 0x23,
    flags: u64 = 0x202,
    esp: u64,
    ss: u64 = 0x1b,
};

pub const Fpu = [512]u8;
var tss: [104]u8 align(16) = @splat(0);
var stack: [64 * 1024]u8 align(16) = undefined;
var gdt = [7]u64{ 0, 0x00af9b000000ffff, 0x00cf93000000ffff, 0x00cff3000000ffff, 0x00cffb000000ffff, 0, 0 };
const gdt_pointer = extern struct { length: [2]u8, address: [8]u8 };
var initial_fpu: Fpu align(16) = @splat(0);

pub fn setUserBase(base: u32) void {
    const address: u64 = base;
    const segment_limit = memory.limit / 4096 - 1;
    const segment = (segment_limit & 0xffff) | ((segment_limit & 0xf0000) << 32) |
        ((address & 0xffffff) << 16) | ((address & 0xff000000) << 32) | 0x00c0000000000000;
    gdt[3] = segment | 0x0000f30000000000;
    gdt[4] = segment | 0x0000fb0000000000;
}

pub fn init() void {
    std.mem.writeInt(u64, tss[4..12], @intFromPtr(&stack) + stack.len, .little);
    std.mem.writeInt(u16, tss[102..104], tss.len, .little);
    const base = @intFromPtr(&tss);
    gdt[5] = (tss.len - 1) | ((base & 0x00ffffff) << 16) | 0x0000890000000000 | ((base & 0xff000000) << 32);
    gdt[6] = base >> 32;
    const gdtr: gdt_pointer = .{ .length = @bitCast(@as(u16, @sizeOf(@TypeOf(gdt)) - 1)), .address = @bitCast(@intFromPtr(&gdt)) };
    asm volatile (
        \\lgdt (%[gdtr])
        \\pushq $0x08
        \\lea 1f(%%rip), %%rax
        \\pushq %%rax
        \\lretq
        \\1:
        \\mov $0x10, %%ax
        \\mov %%ax, %%ss
        \\mov %%ax, %%ds
        \\mov %%ax, %%es
        \\xor %%eax, %%eax
        \\mov %%ax, %%fs
        \\mov %%ax, %%gs
        \\mov $0x28, %%ax
        \\ltr %%ax
        :
        : [gdtr] "r" (&gdtr),
        : .{ .rax = true, .memory = true });
    std.mem.writeInt(u16, initial_fpu[0..2], 0x037f, .little);
    std.mem.writeInt(u32, initial_fpu[24..28], 0x1f80, .little);
}

pub fn resetFpu(state: *align(16) Fpu) void {
    @memcpy(state, &initial_fpu);
}

pub fn restoreFpu(state: *align(16) const Fpu) void {
    asm volatile ("fxrstor (%[state])"
        :
        : [state] "r" (state),
        : .{ .memory = true });
}

const push_registers =
    \\push %%rax
    \\push %%rbx
    \\push %%rcx
    \\push %%rdx
    \\push %%rbp
    \\push %%rsi
    \\push %%rdi
    \\cld
    \\
;
const call_handler =
    \\mov %%rsp, %%rcx
    \\and $-16, %%rsp
    \\sub $544, %%rsp
    \\lea 32(%%rsp), %%r8
    \\fxsave (%%r8)
    \\call linux012_user_event
    \\mov %%rax, %%rsp
    \\jmp linux012_user_return
;

pub fn syscallEntry() callconv(.naked) void {
    asm volatile (push_registers ++ "xor %%edx, %%edx; xor %%r9d, %%r9d\n" ++ call_handler);
}

export fn linux012_user_timer() callconv(.naked) void {
    asm volatile (push_registers ++ "mov $1, %%edx; xor %%r9d, %%r9d\n" ++ call_handler);
}

export fn linux012_user_fault() callconv(.naked) void {
    asm volatile (push_registers ++ "lea 2(%%r9), %%edx; mov %%r8, %%r9\n" ++ call_handler);
}

export fn linux012_user_return() callconv(.naked) void {
    asm volatile (
        \\mov $0x1b, %%ax
        \\mov %%ax, %%ds
        \\mov %%ax, %%es
        \\xor %%eax, %%eax
        \\mov %%ax, %%fs
        \\mov %%ax, %%gs
        \\xor %%r8d, %%r8d
        \\xor %%r9d, %%r9d
        \\xor %%r10d, %%r10d
        \\xor %%r11d, %%r11d
        \\xor %%r12d, %%r12d
        \\xor %%r13d, %%r13d
        \\xor %%r14d, %%r14d
        \\xor %%r15d, %%r15d
        \\pop %%rdi
        \\pop %%rsi
        \\pop %%rbp
        \\pop %%rdx
        \\pop %%rcx
        \\pop %%rbx
        \\pop %%rax
        \\iretq
    );
}

pub fn enter(context: *const Context) noreturn {
    asm volatile (
        \\mov %[context], %%rsp
        \\jmp linux012_user_return
        :
        : [context] "r" (context),
        : .{ .memory = true });
    unreachable;
}

export fn linux012_user_event(context: *const Context, event: u32, state: *align(16) const Fpu, code: u64) callconv(.winapi) *const Context {
    const next = syscall.event(context, event, state, code);
    restoreFpu(next.state);
    return next.context;
}
