//! 物理页帧分配器（对应原 Linux 0.12 mm/memory.c 的物理页管理）
//! 若传入 UEFI BootInfo，则仅将 EfiConventionalMemory 且高于保留区的页标记为可用。

const types = @import("types.zig");
const boot_info = @import("../boot_info.zig");

pub const PAGE_SIZE = types.PAGE_SIZE;
pub const FRAME_SIZE = types.FRAME_SIZE;
pub const PAGE_SHIFT = types.PAGE_SHIFT;

/// 低于此物理地址的页保留给内核/固件，不参与分配（4MB）
const RESERVE_PHYS_END: u64 = 4 * 1024 * 1024;

/// 最大管理的物理帧数（1M 帧 = 4GB）
pub const MAX_PHYS_FRAMES: usize = 1024 * 1024;

/// 位图：每 bit 表示一帧是否已分配（1=已用，0=可用）
var bitmap: [MAX_PHYS_FRAMES / 8]u8 = [_]u8{0} ** (MAX_PHYS_FRAMES / 8);

/// 初始化：若无 boot_info 则清空位图；若有则根据 UEFI 内存图将可用区域置为 0（未分配）
pub fn init(boot_info_opt: ?*const boot_info.BootInfo) void {
    for (&bitmap) |*b| b.* = 0xFF; // 先全部视为已用
    if (boot_info_opt) |bi| {
        var i: usize = 0;
        while (i < bi.descriptor_count) : (i += 1) {
            const base = bi.memory_map + i * bi.descriptor_stride;
            var type_val: u32 = 0;
            var phys_start: u64 = 0;
            var num_pages: u64 = 0;
            @memcpy(@as(*[4]u8, @ptrCast(&type_val)), base[0..4]);
            @memcpy(@as(*[8]u8, @ptrCast(&phys_start)), base[8..16]);
            @memcpy(@as(*[8]u8, @ptrCast(&num_pages)), base[24..32]);
            if (type_val != @intFromEnum(boot_info.EfiMemoryType.conventional)) continue;
            var page: u64 = 0;
            while (page < num_pages) : (page += 1) {
                const phys = phys_start + page * PAGE_SIZE;
                if (phys >= RESERVE_PHYS_END) {
                    free(phys);
                }
            }
        }
    } else {
        for (&bitmap) |*b| b.* = 0; // 无内存图时全部视为可用（兼容旧行为）
    }
}

/// 分配一帧，返回物理地址；无可用帧返回 null
pub fn alloc() ?u64 {
    var i: usize = RESERVE_PHYS_END / PAGE_SIZE;
    while (i < MAX_PHYS_FRAMES) : (i += 1) {
        const byte_idx = i / 8;
        const bit_idx: u3 = @intCast(i % 8);
        if ((bitmap[byte_idx] & (@as(u8, 1) << bit_idx)) == 0) {
            bitmap[byte_idx] |= @as(u8, 1) << bit_idx;
            return @as(u64, i) * PAGE_SIZE;
        }
    }
    return null;
}

/// 释放指定物理地址对应的帧
pub fn free(phys: u64) void {
    const frame_idx = phys / PAGE_SIZE;
    if (frame_idx >= MAX_PHYS_FRAMES) return;
    const byte_idx = frame_idx / 8;
    const bit_idx: u3 = @intCast(frame_idx % 8);
    bitmap[byte_idx] &= ~(@as(u8, 1) << bit_idx);
}