const std = @import("std");
const types = @import("types.zig");
const boot = @import("../boot_info.zig");

pub const PAGE_SIZE = types.PAGE_SIZE;
pub const FRAME_SIZE = types.FRAME_SIZE;
pub const PAGE_SHIFT = types.PAGE_SHIFT;

const first_frame = (4 * 1024 * 1024) / PAGE_SIZE;
pub const MAX_PHYS_FRAMES = (4 * 1024 * 1024 * 1024) / PAGE_SIZE;
const bits_per_word = @bitSizeOf(u64);
const Bitmap = [MAX_PHYS_FRAMES / bits_per_word]u64;
var managed: Bitmap = undefined;
var available: Bitmap = undefined;

fn mask(index: usize) u64 {
    return @as(u64, 1) << @as(u6, @truncate(index));
}

pub fn init(info: *const boot.BootInfo) void {
    @memset(&managed, 0);
    @memset(&available, 0);
    if (info.descriptor_stride < @sizeOf(boot.MemoryDescriptor)) return;
    const count = @min(info.descriptor_count, info.memory_map_size / info.descriptor_stride);
    for (0..count) |index| {
        const desc = info.memory_map[index * info.descriptor_stride ..][0..40];
        if (std.mem.readInt(u32, desc[0..4], .little) != @backingInt(boot.EfiMemoryType.conventional)) continue;
        const start = std.mem.readInt(u64, desc[8..16], .little);
        if (start % PAGE_SIZE != 0) continue;
        const base = start / PAGE_SIZE;
        const pages = std.mem.readInt(u64, desc[24..32], .little);
        const end = @min(MAX_PHYS_FRAMES, base +| pages);
        var page: usize = @max(first_frame, base);
        while (page < end) : (page += 1) managed[page / bits_per_word] |= mask(page);
    }
    @memcpy(&available, &managed);
}

pub fn freeCount() usize {
    var count: usize = 0;
    for (&available) |*word| count += @popCount(word.*);
    return count;
}

pub fn alloc() ?u64 {
    for (available[first_frame / bits_per_word ..], first_frame / bits_per_word..) |*word, index| {
        if (word.* == 0) continue;
        const page = index * bits_per_word + @ctz(word.*);
        word.* &= word.* - 1;
        return @as(u64, page) * PAGE_SIZE;
    }
    return null;
}

pub fn allocContiguous(count: usize) ?u64 {
    if (count == 0 or count > MAX_PHYS_FRAMES - first_frame) return null;
    var begin: usize = first_frame;
    var page = begin;
    while (page < MAX_PHYS_FRAMES) : (page += 1) {
        if (available[page / bits_per_word] & mask(page) == 0) {
            begin = page + 1;
        } else if (page - begin + 1 == count) {
            for (begin..page + 1) |allocated| available[allocated / bits_per_word] &= ~mask(allocated);
            return @as(u64, begin) * PAGE_SIZE;
        }
    }
    return null;
}

pub fn free(phys: u64) bool {
    if (phys % PAGE_SIZE != 0 or phys / PAGE_SIZE >= MAX_PHYS_FRAMES) return false;
    const page: usize = @intCast(phys / PAGE_SIZE);
    const index = page / bits_per_word;
    const bit = mask(page);
    if (managed[index] & bit == 0 or available[index] & bit != 0) return false;
    available[index] |= bit;
    return true;
}

test "allocate only aligned conventional RAM, reject invalid frees and reuse freed frames" {
    const stride = 48;
    var map: [3 * stride]u8 = @splat(0);
    std.mem.writeInt(u32, map[0..4], @backingInt(boot.EfiMemoryType.conventional), .little);
    std.mem.writeInt(u64, map[8..16], (first_frame - 1) * PAGE_SIZE, .little);
    std.mem.writeInt(u64, map[24..32], 2, .little);
    std.mem.writeInt(u32, map[stride..][0..4], @backingInt(boot.EfiMemoryType.loader_data), .little);
    std.mem.writeInt(u64, map[stride..][8..16], (first_frame + 1) * PAGE_SIZE, .little);
    std.mem.writeInt(u64, map[stride..][24..32], 1, .little);
    std.mem.writeInt(u32, map[2 * stride ..][0..4], @backingInt(boot.EfiMemoryType.conventional), .little);
    std.mem.writeInt(u64, map[2 * stride ..][8..16], (MAX_PHYS_FRAMES - 1) * PAGE_SIZE, .little);
    std.mem.writeInt(u64, map[2 * stride ..][24..32], 2, .little);
    init(&.{ .memory_map = &map, .memory_map_size = map.len, .descriptor_stride = stride, .descriptor_count = 4 });
    try std.testing.expectEqual(2, freeCount());
    try std.testing.expectEqual(null, allocContiguous(2));
    const first = alloc().?;
    try std.testing.expectEqual(first_frame * PAGE_SIZE, first);
    try std.testing.expectEqual((MAX_PHYS_FRAMES - 1) * PAGE_SIZE, alloc().?);
    try std.testing.expectEqual(null, alloc());
    try std.testing.expect(!free(first + 1));
    try std.testing.expect(!free(first + PAGE_SIZE));
    try std.testing.expect(!free(first - PAGE_SIZE));
    try std.testing.expect(free(first));
    try std.testing.expect(!free(first));
    try std.testing.expectEqual(first, alloc().?);

    std.mem.writeInt(u64, map[24..32], 3, .little);
    init(&.{ .memory_map = &map, .memory_map_size = stride, .descriptor_stride = stride, .descriptor_count = 1 });
    try std.testing.expectEqual(first, allocContiguous(2).?);
    try std.testing.expectEqual(0, freeCount());
}
