const std = @import("std");
const ata = @import("../kernel/ata.zig");

const signature = "SWAP-SPACE";
const signature_offset = ata.page_size - signature.len;
const max_slots = signature_offset * 8;
const Bitmap = [ata.page_size]u8;
var bitmap: Bitmap = @splat(0);
var references: [max_slots]u8 = @splat(0);
var slot_limit: usize = 0;
var next_slot: usize = 1;

fn mask(slot: usize) u8 {
    return @as(u8, 1) << @as(u3, @truncate(slot));
}

fn validSlots(header: *Bitmap, pages: usize) ata.Error!usize {
    if (pages < 25 or !std.mem.eql(u8, header[signature_offset..], signature)) return error.InvalidDisk;
    @memset(header[signature_offset..], 0);
    if (header[0] & 1 != 0) return error.InvalidDisk;
    const limit = @min(pages, max_slots);
    for (limit..max_slots) |slot| if (header[slot / 8] & mask(slot) != 0) return error.InvalidDisk;
    var count: usize = 0;
    for (header[0..signature_offset]) |byte| count += @popCount(byte);
    if (count == 0) return error.InvalidDisk;
    return count;
}

pub fn init() ata.Error!?usize {
    const sectors = try ata.capacity(.swap) orelse return null;
    const pages = sectors / (ata.page_size / 512);
    try ata.readPage(.swap, 0, &bitmap);
    const count = try validSlots(&bitmap, pages);
    slot_limit = @min(pages, max_slots);
    return count;
}

pub fn save(bytes: *const [ata.page_size]u8) ?u16 {
    if (slot_limit == 0) return null;
    for (1..slot_limit) |_| {
        const slot = next_slot;
        next_slot = if (slot + 1 == slot_limit) 1 else slot + 1;
        const bit = mask(slot);
        if (bitmap[slot / 8] & bit == 0) continue;
        ata.writePage(.swap, @intCast(slot), bytes) catch return null;
        bitmap[slot / 8] &= ~bit;
        references[slot] = 1;
        return @intCast(slot);
    }
    return null;
}

pub fn read(slot: u16, bytes: *[ata.page_size]u8) ata.Error!void {
    try ata.readPage(.swap, slot, bytes);
}

pub fn retain(slot: u16) void {
    references[slot] += 1;
}

pub fn release(slot: u16) void {
    references[slot] -= 1;
    if (references[slot] == 0) bitmap[slot / 8] |= mask(slot);
}

test "Linux 0.12 swap bitmap validates the signature and device bounds" {
    var header: Bitmap = @splat(0);
    @memcpy(header[signature_offset..], signature);
    header[0] = 0b1010;
    try std.testing.expectEqual(2, try validSlots(&header, 25));
    try std.testing.expectError(error.InvalidDisk, validSlots(&header, 25));
    @memcpy(header[signature_offset..], signature);
    header[3] = 0b10;
    try std.testing.expectError(error.InvalidDisk, validSlots(&header, 25));
    @memcpy(header[signature_offset..], signature);
    header[3] = 0;
    header[0] |= 1;
    try std.testing.expectError(error.InvalidDisk, validSlots(&header, 25));
}
