const std = @import("std");
const linux012 = @import("linux012");
const options = @import("build_options");
const uefi = std.os.uefi;

const page_size = 4096;
const map_size = 64 * 1024;
const root_path = std.unicode.utf8ToUtf16LeStringLiteral("\\ROOT.IMG");

fn loadRoot(bs: *uefi.tables.BootServices) !?[]u8 {
    const image = try bs.handleProtocol(uefi.protocol.LoadedImage, uefi.handle) orelse return error.NoLoadedImage;
    const device = image.device_handle orelse return error.NoBootDevice;
    const fs = try bs.handleProtocol(uefi.protocol.SimpleFileSystem, device) orelse return error.NoBootFilesystem;
    const volume = try fs.openVolume();
    defer volume.close() catch {};
    const root = volume.open(root_path, .read, .{}) catch |err| switch (err) {
        error.NotFound => return null,
        else => return err,
    };
    defer root.close() catch {};

    const pages = try bs.allocatePages(.any, .loader_data, linux012.fs.vfs.max_image_size / page_size);
    errdefer bs.freePages(pages) catch {};
    const buffer: []u8 = std.mem.sliceAsBytes(pages);
    var total: usize = 0;
    while (total < buffer.len) {
        const count = try root.read(buffer[total..]);
        if (count == 0) break;
        total += count;
    }
    if (total == buffer.len) {
        var probe: [1]u8 = undefined;
        if (try root.read(&probe) != 0) return error.RootImageTooLarge;
    }
    if (total == 0) return error.EmptyRootImage;
    return buffer[0..total];
}

fn reportFailure(comptime message: []const u8) noreturn {
    if (uefi.system_table.con_out) |console| {
        _ = console.outputString(std.unicode.utf8ToUtf16LeStringLiteral(message ++ "\r\n")) catch {};
    }
    linux012.kernel.panic.halt();
}

fn readClock() u32 {
    const time, _ = uefi.system_table.runtime_services.getTime() catch return 0;
    if (time.year < 1970 or time.month < 1 or time.month > 12 or time.day == 0) return 0;
    var days: u64 = time.day - 1;
    for (1970..time.year) |year| days += if (std.time.epoch.isLeapYear(@intCast(year))) @as(u64, 366) else 365;
    for (1..time.month) |month| days += std.time.epoch.getDaysInMonth(time.year, @fromBackingInt(@intCast(month)));
    return @intCast(@min(std.math.maxInt(u32), ((days * 24 + time.hour) * 60 + time.minute) * 60 + time.second));
}

pub fn run() noreturn {
    const bs = uefi.system_table.boot_services orelse reportFailure("No UEFI boot services");
    const root = loadRoot(bs) catch reportFailure("UEFI could not load ROOT.IMG");
    const clock = readClock();
    const pages = bs.allocatePages(.any, .loader_data, map_size / page_size) catch reportFailure("UEFI memory map allocation failed");
    const buffer: []align(@alignOf(uefi.tables.MemoryDescriptor)) u8 = @alignCast(std.mem.sliceAsBytes(pages));
    const serial = linux012.kernel.serial;
    serial.init();
    if (options.boot_log) serial.write("[boot] exiting UEFI boot services\r\n");

    for (0..8) |_| {
        const map = bs.getMemoryMap(buffer) catch {
            serial.write("[boot] UEFI memory map read failed\r\n");
            linux012.kernel.panic.halt();
        };
        bs.exitBootServices(uefi.handle, map.info.key) catch |err| switch (err) {
            error.InvalidParameter => continue,
            else => break,
        };
        asm volatile ("cli; cld");
        serial.init();
        const info: linux012.boot_info.BootInfo = .{
            .memory_map = map.ptr,
            .memory_map_size = map.info.len * map.info.descriptor_size,
            .descriptor_stride = map.info.descriptor_size,
            .descriptor_count = map.info.len,
            .unix_seconds = clock,
        };
        linux012.init.main.kernel_main(&info, root);
    }
    serial.write("[boot] ExitBootServices failed\r\n");
    linux012.kernel.panic.halt();
}
