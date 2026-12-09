const console = @import("printk.zig");
const panic = @import("panic.zig");
const serial = @import("serial.zig");
const sched = @import("sched.zig");
const user_cpu = @import("user_cpu.zig");

const Frame = extern struct {
    rip: u64,
    cs: u64,
    rflags: u64,
    rsp: u64,
    ss: u64,
};

const Gate = extern struct {
    offset_low: u16,
    selector: u16,
    ist: u8 = 0,
    attributes: u8 = 0x8e,
    offset_middle: u16,
    offset_high: u32,
    reserved: u32 = 0,

    fn init(selector: u16, address: usize) Gate {
        return .{
            .offset_low = @truncate(address),
            .selector = selector,
            .offset_middle = @truncate(address >> 16),
            .offset_high = @truncate(address >> 32),
        };
    }
};

const timer_vector = 32;
var idt: [256]Gate align(16) = undefined;

fn exception(comptime vector: usize) usize {
    const handlers = struct {
        fn entry() callconv(.naked) void {
            asm volatile ((switch (vector) {
                    8, 10...14, 17, 21, 29, 30 => "pop %%r8\n",
                    else => "xor %%r8d, %%r8d\n",
                }) ++
                    \\cld
                    \\testb $3, 8(%%rsp)
                    \\jz 1f
                    \\mov %[vector], %%r9d
                    \\jmp linux012_user_fault
                    \\1: mov %[vector], %%ecx
                    \\mov %%rsp, %%rdx
                    \\and $-16, %%rsp
                    \\sub $40, %%rsp
                    \\jmp linux012_fault
                :
                : [vector] "i" (vector),
            );
        }
    };
    return @intFromPtr(&handlers.entry);
}

export fn linux012_fault(vector: usize, frame: *const Frame, code: u64) callconv(.winapi) noreturn {
    console.printk("trap {d}: rip=0x{x}, code=0x{x}\r\n", .{ vector, frame.rip, code });
    if (vector == 14) {
        const address = asm volatile ("mov %%cr2, %[address]"
            : [address] "=r" (-> u64),
        );
        console.printk("page fault at 0x{x}\r\n", .{address});
    }
    panic.panic("fatal CPU exception");
}

fn timer() callconv(.naked) void {
    asm volatile (
        \\incq linux012_jiffies(%%rip)
        \\push %%rax
        \\mov $0x20, %%al
        \\outb %%al, $0x20
        \\pop %%rax
        \\testb $3, 8(%%rsp)
        \\jnz linux012_user_timer
        \\iretq
    );
}

fn spurious() callconv(.naked) void {
    asm volatile ("iretq");
}

pub fn trapInit() void {
    const code_selector = asm volatile ("mov %%cs, %[selector]"
        : [selector] "=r" (-> u16),
    );
    for (&idt) |*gate| gate.* = Gate.init(code_selector, exception(255));
    inline for (0..32) |vector| idt[vector] = Gate.init(code_selector, exception(vector));
    idt[timer_vector] = Gate.init(code_selector, @intFromPtr(&timer));
    idt[0x27] = Gate.init(code_selector, @intFromPtr(&spurious));
    idt[0xff] = Gate.init(code_selector, @intFromPtr(&spurious));
    idt[0x80] = Gate.init(code_selector, @intFromPtr(&user_cpu.syscallEntry));
    idt[0x80].attributes = 0xee;

    const idtr = [2]u8{
        @truncate(@sizeOf(@TypeOf(idt)) - 1), @intCast((@sizeOf(@TypeOf(idt)) - 1) >> 8),
    } ++ @as([8]u8, @bitCast(@intFromPtr(&idt)));
    asm volatile ("lidt (%[address])"
        :
        : [address] "r" (&idtr),
    );
}

pub fn enableTimer() void {
    serial.out(0x20, 0x11);
    serial.out(0xa0, 0x11);
    serial.out(0x21, timer_vector);
    serial.out(0xa1, timer_vector + 8);
    serial.out(0x21, 4);
    serial.out(0xa1, 2);
    serial.out(0x21, 1);
    serial.out(0xa1, 1);
    serial.out(0x21, 0xfe);
    serial.out(0xa1, 0xff);

    const divisor = 1_193_182 / sched.HZ;
    serial.out(0x43, 0x36);
    serial.out(0x40, @truncate(divisor));
    serial.out(0x40, @truncate(divisor >> 8));
}
