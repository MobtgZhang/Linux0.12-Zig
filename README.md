# Linux 0.12-Zig

以本地 `Linux0.12` 的 C 源码为参考，用 Zig 移植 Linux 0.12 的内核和用户态。内核使用 x86-64 UEFI 引导，在 CPU 兼容模式中运行 i386 用户程序。参考项目使用 IA32 UEFI，两个项目需要各自架构的 OVMF 固件。

## 构建与运行

构建需要 GNU Make、Zig 和 `mtools`。本项目使用 Zig 官方开发版 `0.18.0-dev.1708+99ab0934a`，版本来自 2026 年 12 月 9 日查询的[官方发布索引](https://ziglang.org/download/)。下载对应宿主架构的压缩包，按发布索引核验 SHA-256 后解压。Makefile 按 `ZIG`、`.zig-toolchain/zig`、`PATH` 的顺序选择编译器。

启动需要 `qemu-system-x86_64` 和一对 x86-64 OVMF 固件文件。Zig 直接生成 `BOOTX64.efi`，无需 GNU-EFI。`make build` 只编译 EFI 程序，可省去 `mtools`。

```sh
make              # 构建 Release EFI 和 ESP 镜像
make build ZIG=/path/to/zig
make run          # 构建 Release 并进入 QEMU 串口控制台
make debug        # 构建 Debug 镜像
make run-debug    # 构建并启动 Debug，显示引导日志
make test         # 运行文件系统、内存和可执行文件格式测试
make test-qemu    # 在 QEMU 中验证 Zig 内置根盘
make test-qemu-reference  # 加测 C 根盘、i386 系统调用和 ATA 持久化
make clean        # 清理 zig-out 和 .zig-cache
make help         # 查看目标
```

Release 和 Debug 产物分别位于 `zig-out/release/` 和 `zig-out/debug/`，各含 `bin/BOOTX64.efi` 和 `esp.img`。默认根盘内置 Zig 编写的 i386 `/bin/sh`，先执行 `/etc/rc`，再进入串口登录。输入 `help` 查看内置命令。输入 `shutdown` 关闭来宾，或先按 `Ctrl+A` 再按 `x` 退出 QEMU。

```sh
make run OVMF_CODE=/path/to/OVMF_CODE_4M.fd OVMF_VARS=/path/to/OVMF_VARS_4M.fd
make run BOOT_LOG=true
make qemu-uefi-debug QEMU_FLAGS=-no-reboot
```

QEMU 回归测试需要 Python 3。`make test-qemu-reference` 还需要参考项目的 i386 用户态构建工具，以及可生成 i386 目标的 GNU `as`、`objcopy`。默认使用 `../Linux0.12`，也可设定 `REFERENCE_DIR`。测试由 Zig 内核分别运行 Zig 内置根盘和 C 项目生成的根盘，覆盖脚本、管道、路径权限、i386 系统调用、ATA 跨启动持久化和换页压力。换页测试检查交换盘确实收到页面写入，并验证用户程序读回的页内容。可用 `make BUILD_TYPE=debug test-qemu-reference` 在 Debug 构建中重复验证。

## 根盘与数据盘

镜像使用 Minix V1 格式，包含 1 KiB 数据块、14 字节文件名和 `0x137f` 魔数。每张盘支持最多 4 MiB 的文件系统，文件系统从镜像起始位置开始。可从相邻的 C 参考项目构建根盘和空的数据盘：

```sh
images=$(mktemp -d)
make -C ../Linux0.12 BUILD_DIR="$images" "$images/root.img"
python3 ../Linux0.12/tools/mkroot.py --empty "$images/data.img"
```

| 启动参数 | 行为 |
| --- | --- |
| 无 | 使用内置可写 RAM 根盘，重启后恢复初始内容。 |
| `ROOT_IMAGE=路径` | 将根盘放入 ESP，由 UEFI 加载到可写 RAM。关机时修改随 RAM 内容一起丢弃。 |
| `ROOT_DISK=路径` | 将可写根盘作为 ATA 主设备接入，写回宿主镜像。 |
| `DATA_DISK=路径` | 将数据盘作为 ATA 从设备接入，可与内置根盘或任一外置根盘一起使用。 |
| `SWAP_DISK=路径` | 将 Linux 0.12 交换盘接入独立 ATA 控制器，可与根盘和数据盘同时使用。 |

`ROOT_IMAGE` 和 `ROOT_DISK` 只能设置一个。ATA 镜像的变更在 `sync`、来宾正常关机和重启时写回。卸载数据盘也会写回数据盘的变更。

```sh
make run DATA_DISK="$images/data.img"
make run ROOT_DISK="$images/root.img" DATA_DISK="$images/data.img"
```

在默认 Zig shell 中运行：

```sh
mount /dev/hdb /mnt
echo hello > /mnt/note
umount /dev/hdb
mount -r /dev/hdb /mnt
cat /mnt/note
umount /dev/hdb
```

参考 C 根盘的 `/dev/fd0` 可用于挂载同一 ATA 数据盘，保留参考 shell 的 `mount /dev/fd0 /mnt` 和 `df /dev/fd0` 用法。参考根盘中的 i386 ZMAGIC a.out `/bin/sh` 和已覆盖其系统调用的工具可直接运行。

`SWAP_DISK` 使用可写的原始镜像，第一页是 4 KiB 位图，末尾带 `SWAP-SPACE` 签名。可用支持版本 0 的 `mkswap` 准备该镜像。启动时串口会报告有效的交换页数。`QEMU_MEMORY` 可设置来宾内存，默认 `128M`。

```sh
make run SWAP_DISK="$images/swap.img" QEMU_MEMORY=96M
```

内置 shell 支持按路径或 `PATH` 执行命令、管道、单引号和双引号、变量展开、通配符、Tab 补全、输入与输出重定向、`&&` 和 `||`、脚本文件及 `-c`。内核识别一层 `#!`，并将可选的解释器参数作为一个参数传递。

## 与 C 参考实现的对应

| C 参考代码 | Zig 实现 |
| --- | --- |
| `boot/uefi/loader.c` | `src/boot/uefi_boot.zig` 加载根盘、移交 UEFI 内存图，并退出引导服务。 |
| `mm/memory.c` | `src/mm/frame.zig` 管理物理页，`src/mm/user_space.zig` 提供 64 MiB i386 逻辑地址空间、堆与文件按需分页、跨进程干净页共享和写时复制。 |
| `mm/swap.c` | `src/mm/swap.zig` 加载 Linux 0.12 交换位图。内存不足时，`src/mm/user_space.zig` 回收可重读的文件页并将独占的私有页换出，处理缺页换入、`fork` 与进程退出后的槽位回收。 |
| `kernel/traps.c`、`kernel/sched.c`、`kernel/system_call.s` | `src/kernel/traps.zig` 安装异常表并启用 100 Hz PIT。`src/kernel/syscall.zig` 处理用户态抢占、i386 `int 0x80`、`fork`、`execve`、`waitpid`、管道和信号。 |
| `kernel/signal.c`、`kernel/exit.c`、`kernel/chr_drv/tty_io.c` | `src/kernel/syscall.zig` 支持串口前后台进程组、终端控制字符、后台 I/O 的 `SIGTTIN` 和 `SIGTTOU`，以及孤儿进程组的 `SIGHUP` 和 `SIGCONT`。QEMU 探针验证后台写入在屏蔽、忽略和捕获 `SIGTTOU` 时的返回值，以及默认停止后转入前台并重试的行为。 |
| `fs/super.c`、`fs/inode.c`、`fs/namei.c` | `src/fs/vfs.zig` 实现 Minix V1 读写，支持稀疏文件、两级间接块、目录、链接和设备节点。`src/fs/namespace.zig` 支持跨挂载点解析、每进程根目录及路径权限。Minix V1 镜像保存 `mtime`，`atime` 和 `ctime` 随内存中的挂载实例维护。 |
| `fs/block_dev.c`、`kernel/blk_drv/hd.c` | `src/kernel/ata.zig` 通过 ATA PIO 驱动根盘和数据盘，支持设备节点读写，包括未对齐的部分扇区写入。原始设备访问会共享已加载的 Minix 数据。 |
| `init/main.c`、`fs/exec.c`、`user/shell.c` | `src/init/main.zig` 启动来宾，`src/fs/aout.zig` 加载 i386 a.out，`src/kernel/syscall.zig` 的 `uselib` 在逻辑地址 `0x03c00000` 映射库并在 `execve` 后保留库关联，`src/user/shell.zig` 提供内置串口 shell。 |

## 兼容范围

- Zig 内核使用 x86-64 UEFI、长模式页表和硬件浮点。C 内核走 IA32 UEFI 和 i386 分段，带有浮点软件模拟。Zig 版仍缺 VGA 虚拟控制台、键盘、PTY、物理软驱，以及 C 版分区和块请求队列行为。`/dev/fd0` 是 ATA 数据盘的兼容设备名。
- 还有 TTY 行规程、信号重启、进程会话边界和用户工具选项需要逐项对照。`rename`、`ustat` 等在本地 C 参考源码中也返回 `ENOSYS`。Zig 启动路径承担 `setup` 系统调用的初始化职责。Zig 版要求 root 执行 `chroot` 和挂载，C 参考的相应入口缺少同样的检查。
- `test-qemu-reference` 覆盖的是 C 用户态和磁盘镜像在 Zig 内核上的运行。要对照启动 C 内核，需另备 IA32 OVMF 固件。
