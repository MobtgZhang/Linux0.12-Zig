//! 内存管理相关类型（页大小、帧等）

pub const PAGE_SIZE: u64 = 4096;
pub const PAGE_SHIFT: u5 = 12;
pub const PAGE_MASK: u64 = PAGE_SIZE - 1;

pub const FRAME_SIZE: u64 = PAGE_SIZE;
