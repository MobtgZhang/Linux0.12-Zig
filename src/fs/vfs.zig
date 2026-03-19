//! 虚拟文件系统（对应原 Linux 0.12 include/linux/fs.h + fs/*.c）
//! 常量与结构按 Linux 0.12 定义，便于后续接 minix 文件系统与块设备。

// ---------- 常量（与 fs.h 一致）----------
pub const NAME_LEN = 14;
pub const ROOT_INO: u16 = 1;
pub const BLOCK_SIZE: u32 = 1024;
pub const BLOCK_SIZE_BITS: u5 = 10;
pub const SUPER_MAGIC: u16 = 0x137F;
pub const NR_OPEN = 20;
pub const NR_INODE = 64;
pub const NR_FILE = 64;
pub const NR_SUPER = 8;

/// 文件类型与权限位（对应 i_mode 高 4 位）
pub const FileType = enum(u8) {
    unknown = 0,
    regular = 1,
    directory = 2,
    char_device = 3,
    block_device = 4,
    fifo = 5,
};

/// 磁盘 inode（对应 struct d_inode）
pub const DInode = struct {
    i_mode: u16 = 0,
    i_uid: u16 = 0,
    i_size: u32 = 0,
    i_time: u32 = 0,
    i_gid: u8 = 0,
    i_nlinks: u8 = 0,
    i_zone: [9]u16 = [_]u16{0} ** 9,
};

/// 内存 inode（对应 struct m_inode，核心字段）
pub const MInode = struct {
    i_mode: u16 = 0,
    i_uid: u16 = 0,
    i_size: u32 = 0,
    i_mtime: u32 = 0,
    i_gid: u8 = 0,
    i_nlinks: u8 = 0,
    i_zone: [9]u16 = [_]u16{0} ** 9,
    i_dev: u16 = 0,
    i_num: u16 = 0,
    i_count: u16 = 0,
    i_dirt: u8 = 0,
    i_pipe: u8 = 0,
    i_mount: u8 = 0,
};

/// 目录项（对应 struct dir_entry）
pub const DirEntry = struct {
    inode: u16 = 0,
    name: [NAME_LEN]u8 = [_]u8{0} ** NAME_LEN,
};

/// 缓冲块头（对应 struct buffer_head，此处仅占位）
pub const BufferHead = struct {
    b_blocknr: u32 = 0,
    b_dev: u16 = 0,
    b_uptodate: u8 = 0,
    b_dirt: u8 = 0,
    b_count: u8 = 0,
    b_lock: u8 = 0,
};

/// 超级块（对应 struct super_block，核心字段）
pub const SuperBlock = struct {
    s_ninodes: u16 = 0,
    s_nzones: u16 = 0,
    s_imap_blocks: u16 = 0,
    s_zmap_blocks: u16 = 0,
    s_firstdatazone: u16 = 0,
    s_log_zone_size: u16 = 0,
    s_max_size: u32 = 0,
    s_magic: u16 = 0,
    s_dev: u16 = 0,
};

/// 缓冲管理初始化（对应 buffer_init(buffer_memory_end)；当前占位）
pub fn bufferInit() void {}

/// 挂载根文件系统（对应 mount_root()）；当前为占位，后续接 get_super + 根 inode
pub fn mountRoot() void {
    _ = SuperBlock{};
}
