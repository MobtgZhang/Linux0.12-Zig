const std = @import("std");
const vfs = @import("../fs/vfs.zig");
const io = @import("serial.zig");

const sector_size = 512;
const busy = 0x80;
const ready = 0x40;
const drq = 0x08;
const failure = 0x21;

pub const Error = error{ DiskIO, InvalidDisk };
pub const Drive = enum {
    master,
    slave,
    swap,

    fn base(self: Drive) u16 {
        return if (self == .swap) 0x168 else 0x1e8;
    }

    fn control(self: Drive) u16 {
        return if (self == .swap) 0x36e else 0x3ee;
    }

    fn command(self: Drive) u16 {
        return self.base() + 7;
    }

    fn select(self: Drive, flags: u8) void {
        io.out(self.base() + 6, flags | (@as(u8, @intFromBool(self == .slave)) << 4));
        self.delay();
    }

    fn delay(self: Drive) void {
        for (0..4) |_| _ = io.in(self.control());
    }

    fn wait(self: Drive, mask: u8, expected: u8, check_error: bool) Error!void {
        for (0..1_000_000) |_| {
            const status = io.in(self.command());
            if (status == 0 or status == 0xff) return error.DiskIO;
            if (status & busy == 0) {
                if (check_error and status & failure != 0) return error.DiskIO;
                if (status & mask == expected) return;
            }
            asm volatile ("pause");
        }
        return error.DiskIO;
    }
};
const Image = struct {
    data: [vfs.max_image_size]u8 = undefined,
    saved: [vfs.max_image_size]u8 = undefined,
    length: usize = 0,
    sectors: u32 = 0,
    pending_flush: bool = false,
};
var images: [2]Image = @splat(.{});

fn readWord(drive: Drive) u16 {
    return asm volatile ("inw %%dx, %%ax"
        : [value] "={ax}" (-> u16),
        : [port] "{dx}" (drive.base()),
    );
}

fn writeWord(drive: Drive, value: u16) void {
    asm volatile ("outw %%ax, %%dx"
        :
        : [value] "{ax}" (value),
          [port] "{dx}" (drive.base()),
    );
}

fn startSector(drive: Drive, number: u32, operation: u8) Error!void {
    const base = drive.base();
    drive.select(0xe0 | (@as(u8, @truncate(number >> 24)) & 0x0f));
    try drive.wait(ready | drq, ready, false);
    io.out(base + 2, 1);
    io.out(base + 3, @truncate(number));
    io.out(base + 4, @truncate(number >> 8));
    io.out(base + 5, @truncate(number >> 16));
    io.out(drive.command(), operation);
    drive.delay();
    try drive.wait(drq, drq, true);
}

fn readSector(drive: Drive, number: u32, bytes: *[sector_size]u8) Error!void {
    try startSector(drive, number, 0x20);
    for (0..sector_size / 2) |index| std.mem.writeInt(u16, bytes[index * 2 ..][0..2], readWord(drive), .little);
    drive.delay();
    try drive.wait(drq, 0, true);
}

fn writeSector(drive: Drive, number: u32, bytes: *const [sector_size]u8) Error!void {
    try startSector(drive, number, 0x30);
    for (0..sector_size / 2) |index| writeWord(drive, std.mem.readInt(u16, bytes[index * 2 ..][0..2], .little));
    drive.delay();
    try drive.wait(drq, 0, true);
}

pub fn capacity(drive: Drive) Error!?u32 {
    const base = drive.base();
    const command = drive.command();
    io.out(drive.control(), 2);
    drive.select(0xa0);
    for (2..6) |register| io.out(base + @as(u16, @intCast(register)), 0);
    io.out(command, 0xec);
    drive.delay();
    const status = io.in(command);
    if (status == 0 or status == 0xff) return null;
    try drive.wait(busy, 0, false);
    if (io.in(command) & failure != 0) {
        if (io.in(base + 1) == 4 and io.in(base + 4) == 0 and io.in(base + 5) == 0) return null;
        return error.InvalidDisk;
    }
    try drive.wait(drq, drq, true);
    var identify: [256]u16 = undefined;
    for (&identify) |*value| value.* = readWord(drive);
    drive.delay();
    try drive.wait(drq, 0, true);
    if (identify[49] & (1 << 9) == 0) return error.InvalidDisk;
    return (@as(u32, identify[61]) << 16) | identify[60];
}

pub const page_size = 4096;
const sectors_per_page = page_size / sector_size;

pub fn readPage(drive: Drive, page: u16, bytes: *[page_size]u8) Error!void {
    for (0..sectors_per_page) |index| {
        try readSector(drive, @as(u32, page) * sectors_per_page + @as(u32, @intCast(index)), bytes[index * sector_size ..][0..sector_size]);
    }
}

pub fn writePage(drive: Drive, page: u16, bytes: *const [page_size]u8) Error!void {
    for (0..sectors_per_page) |index| {
        try writeSector(drive, @as(u32, page) * sectors_per_page + @as(u32, @intCast(index)), bytes[index * sector_size ..][0..sector_size]);
    }
}

pub fn hasRootImage() bool {
    return images[@backingInt(Drive.master)].length != 0;
}

pub fn rawSize(drive: Drive) Error!?u64 {
    if (drive == .swap) return error.InvalidDisk;
    const image = &images[@backingInt(drive)];
    if (image.sectors == 0) image.sectors = try capacity(drive) orelse return null;
    return @as(u64, @min(image.sectors, 1 << 28)) * sector_size;
}

pub fn transfer(comptime writing: bool, drive: Drive, position: u32, bytes: if (writing) []const u8 else []u8) Error!usize {
    const size = @min(try rawSize(drive) orelse return error.DiskIO, std.math.maxInt(u32));
    if (position >= size) return error.DiskIO;
    const length = @min(bytes.len, size - position);
    const image = &images[@backingInt(drive)];
    var transferred: usize = 0;
    while (transferred < length) {
        const offset = position + transferred;
        const remaining = bytes[transferred..length];
        const count = if (offset < image.length) cached: {
            const cached_length = @min(remaining.len, image.length - offset);
            const cached_bytes = image.data[offset..][0..cached_length];
            if (writing) @memcpy(cached_bytes, remaining[0..cached_length]) else @memcpy(remaining[0..cached_length], cached_bytes);
            break :cached cached_length;
        } else transferSector(writing, drive, offset, remaining) catch |err| {
            if (transferred == 0) return err;
            break;
        };
        if (writing and offset >= image.length) image.pending_flush = true;
        transferred += count;
    }
    return transferred;
}

fn transferSector(comptime writing: bool, drive: Drive, offset: usize, bytes: if (writing) []const u8 else []u8) Error!usize {
    const number: u32 = @intCast(offset / sector_size);
    const start = offset % sector_size;
    const length = @min(bytes.len, sector_size - start);
    var sector: [sector_size]u8 = undefined;
    if (!writing or length != sector_size) try readSector(drive, number, &sector);
    if (writing) {
        @memcpy(sector[start..][0..length], bytes[0..length]);
        try writeSector(drive, number, &sector);
    } else {
        @memcpy(bytes[0..length], sector[start..][0..length]);
    }
    return length;
}

pub fn load(drive: Drive) Error!?[]u8 {
    if (drive == .swap) return error.InvalidDisk;
    const image = &images[@backingInt(drive)];
    if (image.length != 0) return image.data[0..image.length];
    const disk_size = try rawSize(drive) orelse return null;
    const super_sector = vfs.BLOCK_SIZE / sector_size;
    if (disk_size / sector_size <= super_sector) return error.InvalidDisk;
    try readSector(drive, super_sector, image.data[vfs.BLOCK_SIZE..][0..sector_size]);
    const zones = std.mem.readInt(u16, image.data[vfs.BLOCK_SIZE + 2 ..][0..2], .little);
    const size = @as(usize, zones) * vfs.BLOCK_SIZE;
    if (size <= vfs.BLOCK_SIZE or size > image.data.len or size > disk_size) return error.InvalidDisk;
    for (0..size / sector_size) |index| {
        if (index != super_sector) try readSector(drive, @intCast(index), image.data[index * sector_size ..][0..sector_size]);
    }
    @memcpy(image.saved[0..size], image.data[0..size]);
    image.length = size;
    return image.data[0..size];
}

pub fn sync() Error!void {
    try syncDrive(.master);
    try syncDrive(.slave);
}

pub fn unload(drive: Drive) Error!void {
    try syncDrive(drive);
    images[@backingInt(drive)].length = 0;
}

fn syncDrive(drive: Drive) Error!void {
    const image = &images[@backingInt(drive)];
    for (0..image.length / sector_size) |index| {
        const offset = index * sector_size;
        const bytes = image.data[offset..][0..sector_size];
        if (std.mem.eql(u8, bytes, image.saved[offset..][0..sector_size])) continue;
        try writeSector(drive, @intCast(index), bytes);
        @memcpy(image.saved[offset..][0..sector_size], bytes);
        image.pending_flush = true;
    }
    if (image.pending_flush) {
        drive.select(0xe0);
        try drive.wait(ready | drq, ready, false);
        io.out(drive.command(), 0xe7);
        drive.delay();
        try drive.wait(drq, 0, true);
        image.pending_flush = false;
    }
}
