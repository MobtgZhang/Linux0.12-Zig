//! UEFI 引导核心逻辑（纯 Zig，由 `uefi_main.zig` 的 `main` 调用）。
//! 对应传统 Linux 0.12 的 bootsect + setup + head：取内存图 → ExitBootServices → 进入内核。
//!
//! 注意：ExitBootServices 成功后，固件会使 ConOut 等 Boot 期协议失效（见 UEFI 规范及 Zig
//! `BootServices` 注释）。此后不得再调用 `SimpleTextOutput`，否则易崩溃。QEMU `-serial stdio`
//! 映射到 ISA COM1 (0x3F8)，Exit 之后用 8250 轮询发送供调试。

const std = @import("std");
const linux012 = @import("linux012");
const build_options = @import("build_options");
const uefi = std.os.uefi;

var uefi_con: ?*uefi.protocol.SimpleTextOutput = null;
/// true 表示已 ExitBootServices，控制台输出改走 COM1
var use_serial_console: bool = false;

/// ExitBootServices 后仍可用的引导信息（内存图在 AllocatePages 的缓冲区中）
var boot_info: linux012.boot_info.BootInfo = undefined;

fn outb(port: u16, value: u8) void {
    asm volatile ("outb %[v], %[p]"
        :
        : [v] "{al}" (value),
          [p] "{dx}" (port),
    );
}

fn inb(port: u16) u8 {
    return asm volatile ("inb %[p], %[v]"
        : [v] "={al}" (-> u8),
        : [p] "{dx}" (port),
    );
}

/// QEMU `-serial stdio` 常用 COM1；仅发送 ASCII，忽略非 UTF-8 续字节
fn writeCom1(s: []const u8) void {
    const com_data: u16 = 0x3F8;
    const com_lsr: u16 = 0x3FD;
    for (s) |c| {
        if (c == '\n') writeCom1Byte(com_data, com_lsr, '\r');
        writeCom1Byte(com_data, com_lsr, c);
    }
}

fn writeCom1Byte(com_data: u16, com_lsr: u16, c: u8) void {
    var spins: u32 = 0;
    while ((inb(com_lsr) & 0x20) == 0) {
        spins +%= 1;
        if (spins > 10_000_000) break;
    }
    outb(com_data, c);
}

fn logMsg(comptime fmt: []const u8, args: anytype) void {
    if (!build_options.boot_log) return;
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    if (use_serial_console)
        writeCom1(s)
    else
        outputToUefi(s);
}

fn outputToUefi(s: []const u8) void {
    const con = uefi_con orelse return;
    var buf: [512]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(buf[0..], s) catch return;
    if (len > 0) {
        var with_null: [513]u16 = undefined;
        for (buf[0..len], 0..) |c, i| with_null[i] = c;
        with_null[len] = 0;
        const sentinel_ptr: [*:0]const u16 = @ptrCast(&with_null);
        _ = con.outputString(sentinel_ptr) catch {};
    }
}

/// 传给内核的 printk 回调：Exit 前 UEFI 文本，Exit 后 COM1
fn kernelConsole(s: []const u8) void {
    if (use_serial_console)
        writeCom1(s)
    else
        outputToUefi(s);
}

/// 由 `uefi_main.zig` 的入口调用；依赖 Zig UEFI 启动代码已设置 `uefi.handle` / `uefi.system_table`。
pub fn run() noreturn {
    const st = uefi.system_table;
    const con = st.con_out orelse hang();
    const bs = st.boot_services orelse {
        outputToUefi("No BootServices\r\n");
        hang();
    };

    con.clearScreen() catch {};
    con.reset(false) catch {};
    uefi_con = con;

    logMsg("[boot] Linux0.12-Zig UEFI (Zig), boot_log={}\r\n", .{build_options.boot_log});

    const info0 = bs.getMemoryMapInfo() catch {
        outputToUefi("getMemoryMapInfo failed\r\n");
        hang();
    };
    const desc_sz = info0.descriptor_size;
    if (desc_sz == 0) {
        outputToUefi("invalid descriptor_size\r\n");
        hang();
    }
    var buf_size: usize = (info0.len * 2 +% 128) *% desc_sz;
    if (buf_size < (info0.len +% 8) *% desc_sz)
        buf_size = (info0.len +% 128) *% desc_sz;

    logMsg("[boot] map entries≈{}, desc_size={}, mmap_buf={} B\r\n", .{ info0.len, desc_sz, buf_size });

    const page_size: usize = 4096;
    const num_pages = (buf_size + page_size - 1) / page_size;
    const pages = bs.allocatePages(.any, .loader_data, num_pages) catch {
        outputToUefi("allocatePages for memory map failed\r\n");
        hang();
    };
    const page_bytes: usize = pages.len * page_size;
    const raw_mmap: [*]align(page_size) u8 = @ptrCast(pages.ptr);
    const mmap_buf: []align(@alignOf(uefi.tables.MemoryDescriptor)) u8 = @alignCast(raw_mmap[0..page_bytes]);

    logMsg("[boot] allocatePages OK, {} pages\r\n", .{num_pages});

    const max_ebs_attempts: u32 = 64;
    var slice: uefi.tables.MemoryMapSlice = undefined;
    var attempt: u32 = 0;
    while (attempt < max_ebs_attempts) : (attempt += 1) {
        slice = bs.getMemoryMap(mmap_buf) catch |err| {
            if (build_options.boot_log)
                logMsg("[boot] getMemoryMap err: {s}\r\n", .{@errorName(err)});
            outputToUefi("getMemoryMap failed\r\n");
            hang();
        };
        bs.exitBootServices(uefi.handle, slice.info.key) catch {
            continue;
        };
        break;
    } else {
        outputToUefi("exitBootServices failed (retries exhausted)\r\n");
        hang();
    }

    // 此后禁止 ConOut；内核 printk 走串口
    uefi_con = null;
    use_serial_console = true;
    logMsg("[boot] ExitBootServices OK, entering kernel_main\r\n", .{});

    boot_info = .{
        .memory_map = slice.ptr,
        .memory_map_size = slice.info.len * slice.info.descriptor_size,
        .descriptor_stride = slice.info.descriptor_size,
        .descriptor_count = slice.info.len,
    };

    linux012.init.main.kernel_main(kernelConsole, &boot_info);
}

fn hang() noreturn {
    while (true) {
        asm volatile ("cli; hlt");
    }
}
