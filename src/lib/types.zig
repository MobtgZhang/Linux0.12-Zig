//! 内核常用类型（与 Linux 0.12 语义对应）

pub const size_t = usize;
pub const ssize_t = isize;

/// 物理地址（可随架构扩展）
pub const phys_addr_t = u64;
/// 虚拟地址
pub const virt_addr_t = u64;

pub const NULL = @as(?*anyopaque, @ptrFromInt(0));
