//! x86_64 四级页表（PML4 / PDPT / PD / PT）
//! 对应原 Linux 0.12 mm/ 中的分页概念，适配长模式。

const types = @import("types.zig");

pub const PAGE_SIZE = types.PAGE_SIZE;
pub const PAGE_SHIFT = types.PAGE_SHIFT;

/// 页表项标志（x86_64 长模式）
pub const Present: u64 = 1 << 0;
pub const Write: u64 = 1 << 1;
pub const User: u64 = 1 << 2;
pub const PWT: u64 = 1 << 3;
pub const PCD: u64 = 1 << 4;
pub const Accessed: u64 = 1 << 5;
pub const Dirty: u64 = 1 << 6;
pub const Huge: u64 = 1 << 7;
pub const Global: u64 = 1 << 8;
pub const NoExecute: u64 = 1 << 63;

/// 四级页表项（12 位偏移，52 位以下为物理页帧号）
pub const PageTableEntry = bitpack struct(u64) {
    present: bool = false,
    writable: bool = false,
    user: bool = false,
    pwt: bool = false,
    pcd: bool = false,
    accessed: bool = false,
    dirty: bool = false,
    huge: bool = false,
    global: bool = false,
    _reserved: u4 = 0,
    frame: u40 = 0,
    _reserved2: u11 = 0,
    no_execute: bool = false,

    pub fn setFrame(self: *PageTableEntry, phys: u64) void {
        self.frame = @intCast(phys >> PAGE_SHIFT);
    }
    pub fn getFrame(self: PageTableEntry) u64 {
        return @as(u64, self.frame) << PAGE_SHIFT;
    }
    pub fn setFlags(self: *PageTableEntry, flags: u64) void {
        self.present = (flags & Present) != 0;
        self.writable = (flags & Write) != 0;
        self.user = (flags & User) != 0;
        self.no_execute = (flags & NoExecute) != 0;
    }
};

/// 每级 512 项
pub const ENTRY_COUNT: usize = 512;

pub const PageTable = [ENTRY_COUNT]PageTableEntry;

/// 虚拟地址拆分为四级索引与偏移
pub fn pageIndexes(virt: u64) struct { pml4: u9, pdpt: u9, pd: u9, pt: u9, offset: u12 } {
    return .{
        .pml4 = @intCast((virt >> 39) & 0x1FF),
        .pdpt = @intCast((virt >> 30) & 0x1FF),
        .pd = @intCast((virt >> 21) & 0x1FF),
        .pt = @intCast((virt >> 12) & 0x1FF),
        .offset = @intCast(virt & 0xFFF),
    };
}
