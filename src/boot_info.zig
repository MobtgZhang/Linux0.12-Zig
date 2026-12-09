//! 引导信息：由 UEFI 层在 ExitBootServices 前填充，供内核初始化物理内存等使用。
//! 对应原 Linux 0.12 中 setup 阶段写入的物理参数（如 0x90002 扩展内存等），
//! x86-64 UEFI 下改为传递 UEFI 内存图。

/// UEFI 内存类型（仅列内核需关心的）
pub const EfiMemoryType = enum(u32) {
    reserved = 0,
    loader_code = 1,
    loader_data = 2,
    boot_services_code = 3,
    boot_services_data = 4,
    runtime_services_code = 5,
    runtime_services_data = 6,
    conventional = 7, // 可供 OS 使用的可用内存
    unusable = 8,
    acpi_reclaim = 9,
    acpi_nvs = 10,
    mmio = 11,
    mmio_port_space = 12,
    pal_code = 13,
    persistent_memory = 14,
    _,
};

/// 单条 UEFI 内存描述符（最小布局，实际 stride 由固件决定）
pub const MemoryDescriptor = extern struct {
    type: EfiMemoryType,
    physical_start: u64,
    virtual_start: u64,
    number_of_pages: u64,
    attribute: u64,
};

/// 引导阶段传给内核的信息（在调用 ExitBootServices 前填充）
pub const BootInfo = struct {
    /// 内存图缓冲区基址（只读，描述符按 descriptor_stride 连续存放）
    memory_map: [*]const u8,
    /// 内存图总字节数
    memory_map_size: usize,
    /// 每条描述符的步长（≥ @sizeOf(MemoryDescriptor)）
    descriptor_stride: usize,
    /// 描述符条数
    descriptor_count: usize,
    unix_seconds: u32 = 0,
};
