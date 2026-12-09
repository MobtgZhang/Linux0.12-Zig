const sched = @import("sched.zig");
const port = 0x3f8;

pub fn out(address: u16, byte: u8) void {
    asm volatile ("outb %[byte], %[address]"
        :
        : [byte] "{al}" (byte),
          [address] "{dx}" (address),
    );
}

pub fn in(address: u16) u8 {
    return asm volatile ("inb %[address], %[byte]"
        : [byte] "={al}" (-> u8),
        : [address] "{dx}" (address),
    );
}

pub fn init() void {
    out(port + 1, 0);
    out(port + 3, 0x80);
    out(port, 1);
    out(port + 1, 0);
    out(port + 3, 0x03);
    out(port + 2, 0xc7);
    out(port + 4, 0x0b);
}

pub fn read() u8 {
    while (in(port + 5) & 1 == 0) sched.sleepUntil(sched.ticks() +% 1);
    return in(port);
}

pub fn poll() ?u8 {
    return if (in(port + 5) & 1 == 0) null else in(port);
}

pub fn write(bytes: []const u8) void {
    for (bytes) |byte| writeByte(byte);
}

pub fn writeByte(byte: u8) void {
    while (in(port + 5) & 0x20 == 0) asm volatile ("pause");
    out(port, byte);
}
