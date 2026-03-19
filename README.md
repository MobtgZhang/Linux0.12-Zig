# Linux0.12-Zig

基于 **x86-64 UEFI** 启动的 Linux 0.12 风格实验内核，用 **Zig** 实现，模块划分与数据结构参考 [sky-big/Linux-0.12](https://github.com/sky-big/Linux-0.12)（中文注释版 Linux 0.12）。

## 设计要点

- **引导**：UEFI 下获取内存图 → `ExitBootServices` → 将 `BootInfo`（内存图）传入内核，无 BIOS/MBR。
- **内存**：物理页分配器根据 UEFI 内存图中 `EfiConventionalMemory` 初始化可用帧，低 4MB 保留。
- **进程**：`task_struct`、`TASK_RUNNING` 等与 `include/linux/sched.h` 对齐；调度初始化任务 0。
- **文件系统**：VFS 常量与结构（`BLOCK_SIZE`、`d_inode`、`m_inode`、`super_block`、`dir_entry` 等）与 `include/linux/fs.h` 一致，便于后续接 minix 与块设备。
- **初始化顺序**：与 `init/main.c` 一致：`mem_init` → `trap_init` → `sched_init` → `buffer_init` → `mount_root`。

## 构建

- **Zig** ≥ 0.15.2  
- 默认：`zig build` → `zig-out/bin/BOOTX64.efi`（Zig 自带 UEFI/PE，适合 QEMU + OVMF）

```bash
./run.sh help                 # 构建/运行说明
./run.sh build-release        # ReleaseFast，默认较少引导日志
./run.sh build-debug          # Debug，默认开启 UEFI + init 早期日志（`-Dboot-log`）
./run.sh run-debug            # 编译 Debug 并 QEMU+OVMF 启动

zig build -Doptimize=ReleaseFast
zig build -Doptimize=Debug
zig build -Doptimize=ReleaseFast -Dboot-log=true   # Release 也打详细引导日志
zig build qemu-uefi    # 需 mtools、qemu-system-x86_64、OVMF
```

### 引导代码（UEFI）

- **主路径（推荐）**：纯 Zig，`src/boot/uefi_main.zig` 仅作入口，逻辑在 `src/boot/uefi_boot.zig`（内存图、`ExitBootServices`、`kernel_main`）。
- **ExitBootServices 之后**：按 UEFI 规范不应再使用 `ConOut`；本项目在 Exit 后通过 **COM1 (0x3F8)** 输出，与 QEMU `-serial stdio` 一致。

## 目录

| 路径 | 说明 |
|------|------|
| `src/boot_info.zig` | 引导信息（UEFI 内存图描述） |
| `src/boot/uefi_main.zig` | UEFI 可执行入口（转发至 `uefi_boot.zig`） |
| `src/boot/uefi_boot.zig` | UEFI 引导核心：GetMemoryMap → ExitBootServices → kernel_main |
| `src/init/main.zig` | 内核入口，按 main.c 顺序调用各子系统 init |
| `src/mm/frame.zig` | 物理页分配，按 UEFI 内存图标记可用帧 |
| `src/kernel/sched.zig` | 任务 0 与 task_struct（与 sched.h 对齐） |
| `src/kernel/traps.zig` | 陷阱/IDT 占位（trap_init） |
| `src/fs/vfs.zig` | VFS 常量与结构（与 fs.h 对齐）、buffer_init/mount_root 占位 |
