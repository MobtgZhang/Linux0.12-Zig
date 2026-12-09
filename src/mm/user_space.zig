const std = @import("std");
const frame = @import("frame.zig");
const swap = @import("swap.zig");
const vfs = @import("../fs/vfs.zig");
const BootInfo = @import("../boot_info.zig").BootInfo;

pub const limit = 64 * 1024 * 1024;
pub const library_size = 4 * 1024 * 1024;
pub const stack_top = limit - library_size;
pub const stack_size = 128 * 1024;
pub const Error = error{ OutOfMemory, InvalidProgram, InvalidPointer, UnsupportedPaging } || vfs.Error || @import("../kernel/ata.zig").Error;
const page_size = frame.PAGE_SIZE;
const entries_per_table = 512;
const Table = [entries_per_table]u64;
const group_size = entries_per_table * page_size;
const physical_mask: u64 = 0x000f_ffff_ffff_f000;
const present = 1;
const writable = 2;
const user = 4;
const copy_on_write = 1 << 9;
const file_backed = 1 << 10;
const directory_size = 1 << 30;
const alias_base = 1 << 39;
const alias_slots = 64;
var root: u64 = 0;
var user_directory_entry: *u64 = undefined;
var user_base: u32 = 0;
var aliases: *Table = undefined;
var references: [frame.MAX_PHYS_FRAMES]u8 = @splat(0);
var directories: [alias_slots]u64 = @splat(0);
var reclaim_cursor: usize = 0;
var pin_words: [frame.MAX_PHYS_FRAMES / 64]u64 = @splat(0);
var pinned_indices: [pin_words.len]u16 = undefined;
var pinned_count: usize = 0;
const Backings = struct { executable: Space.Image, library: ?Space.Image = null };
var backings: [alias_slots]Backings = undefined;

fn findUserDirectory(info: *const BootInfo) ?u32 {
    if (info.descriptor_stride < 40) return null;
    const count = @min(info.descriptor_count, info.memory_map_size / info.descriptor_stride);
    for (1..4) |index| {
        const base = index * directory_size;
        for (0..count) |descriptor| {
            const bytes = info.memory_map[descriptor * info.descriptor_stride ..][0..40];
            const start = std.mem.readInt(u64, bytes[8..16], .little);
            const pages = std.mem.readInt(u64, bytes[24..32], .little);
            if (pages != 0 and start < base + directory_size and start +| (pages *| page_size) > base) break;
        } else return @intCast(base);
    }
    return null;
}

pub fn init(info: *const BootInfo) Error!u32 {
    if (root != 0) return user_base;
    const base = findUserDirectory(info) orelse return error.UnsupportedPaging;
    const old_root = asm volatile ("mov %%cr3, %[root]"
        : [root] "=r" (-> u64),
    ) & physical_mask;
    const old_pml4 = table(old_root);
    if (old_pml4[0] & present == 0) return error.UnsupportedPaging;
    const old_pdpt = table(old_pml4[0]);
    const pages = frame.allocContiguous(3) orelse return error.OutOfMemory;
    const pml4 = table(pages);
    const pdpt = table(pages + page_size);
    @memcpy(pml4, old_pml4);
    @memcpy(pdpt, old_pdpt);
    pml4[0] = (pages + page_size) | present | writable | user;
    for (pdpt) |*entry| entry.* &= ~@as(u64, user);
    for (pml4[1..]) |*entry| entry.* &= ~@as(u64, user);
    user_directory_entry = &pdpt[base / directory_size];
    aliases = table(pages + 2 * page_size);
    @memset(aliases, 0);
    pml4[1] = (pages + 2 * page_size) | present | writable;
    root = pages;
    user_base = base;
    reload();
    return base;
}

fn table(value: u64) *Table {
    return @ptrFromInt(value & physical_mask);
}

fn reload() void {
    asm volatile ("mov %[root], %%cr3"
        :
        : [root] "r" (root),
        : .{ .memory = true });
}

fn invalidate(address: usize) void {
    asm volatile ("invlpg (%[address])"
        :
        : [address] "r" (address),
        : .{ .memory = true });
}

fn pageBytes(physical: u64) *[page_size]u8 {
    return @ptrFromInt(physical & physical_mask);
}

fn pin(physical: u64) void {
    const index = physical / page_size;
    const word = index / 64;
    if (pin_words[word] == 0) {
        pinned_indices[pinned_count] = @intCast(word);
        pinned_count += 1;
    }
    pin_words[word] |= @as(u64, 1) << @as(u6, @truncate(index));
}

pub fn clearPins() void {
    for (pinned_indices[0..pinned_count]) |word| pin_words[word] = 0;
    pinned_count = 0;
}

fn reclaim(excluded: u64) bool {
    const pages_per_space = limit / page_size;
    const total = alias_slots * pages_per_space;
    var scanned: usize = 0;
    while (scanned < total) {
        const slot = reclaim_cursor / pages_per_space;
        const index = reclaim_cursor % pages_per_space;
        const directory = directories[slot];
        const entry = if (directory != 0) Space.pageEntry(directory, index) else null;
        const step = if (directory == 0) pages_per_space - index else if (entry == null) entries_per_table - index % entries_per_table else 1;
        reclaim_cursor = (reclaim_cursor + step) % total;
        scanned += step;
        const pte = entry orelse continue;
        if (pte.* & present == 0) continue;
        const physical = pte.* & physical_mask;
        const number = physical / page_size;
        if (physical == excluded or pin_words[number / 64] & (@as(u64, 1) << @as(u6, @truncate(number))) != 0) continue;
        const shared = references[number] != 1;
        if (pte.* & file_backed != 0) {
            pte.* = 0;
        } else {
            if (shared) continue;
            const swap_slot = swap.save(pageBytes(physical)) orelse continue;
            pte.* = @as(u64, swap_slot) << 1;
        }
        Space.pageEntry(aliases[slot], index).?.* = 0;
        invalidate(alias_base + slot * directory_size + index * page_size);
        if (user_directory_entry.* & physical_mask == directory) invalidate(@as(usize, user_base) + index * page_size);
        dropPage(physical);
        if (!shared) return true;
    }
    return false;
}

fn allocateFrame(excluded: u64) Error!u64 {
    if (frame.alloc()) |physical| return physical;
    if (reclaim(excluded)) return frame.alloc() orelse unreachable;
    return error.OutOfMemory;
}

fn allocatePage(excluded: u64) Error!u64 {
    const physical = try allocateFrame(excluded);
    references[physical / page_size] = 1;
    @memset(pageBytes(physical), 0);
    return physical;
}

fn dropPage(physical: u64) void {
    const count = &references[physical / page_size];
    count.* -= 1;
    if (count.* == 0) _ = frame.free(physical);
}

pub const Space = struct {
    pub const Image = struct {
        fs: vfs.Minix,
        inode: vfs.Inode,
        offset: u32,
        size: u32,

        fn eql(self: Image, other: Image) bool {
            return self.inode.node().eql(other.inode.node()) and self.offset == other.offset and self.size == other.size;
        }
    };

    memory: []align(page_size) u8,
    pages: u64,
    slot: usize,
    text_end: u32,
    data_end: u32,
    initial_end: u32,
    program_break: u32,

    pub fn create(text_size: u32, image_size: u32, image: Image) Error!Space {
        if (text_size == 0 or text_size > image_size or image_size > stack_top - stack_size) return error.InvalidProgram;
        return empty(text_size, image_size, image);
    }

    fn empty(text_size: u32, image_size: u32, image: Image) Error!Space {
        for (aliases[0..alias_slots], 0..) |*entry, slot| {
            if (entry.* != 0) continue;
            const pages = try allocateFrame(0);
            errdefer _ = frame.free(pages);
            const kernel_pages = try allocateFrame(0);
            @memset(table(pages), 0);
            @memset(table(kernel_pages), 0);
            entry.* = kernel_pages | present | writable;
            directories[slot] = pages;
            backings[slot] = .{ .executable = image };
            const memory: *align(page_size) [limit]u8 = @ptrFromInt(alias_base + slot * directory_size);
            return .{
                .memory = memory,
                .pages = pages,
                .slot = slot,
                .text_end = text_size,
                .data_end = std.mem.alignForward(u32, image_size, page_size),
                .initial_end = image_size,
                .program_break = image_size,
            };
        }
        return error.OutOfMemory;
    }

    pub fn executable(self: Space) Image {
        return backings[self.slot].executable;
    }

    pub fn library(self: Space) ?Image {
        return backings[self.slot].library;
    }

    pub fn setLibrary(self: Space, image: ?Image) void {
        self.clearRange(stack_top / group_size, limit / group_size);
        backings[self.slot].library = image;
    }

    fn pageEntry(directory: u64, index: usize) ?*u64 {
        const pointer = table(directory)[index / entries_per_table];
        if (pointer & present == 0) return null;
        return &table(pointer)[index % entries_per_table];
    }

    fn entryAt(self: Space, index: usize) u64 {
        return if (pageEntry(self.pages, index)) |entry| entry.* else 0;
    }

    fn ensureTables(self: Space, group: usize) Error!void {
        const user_pointer = &table(self.pages)[group];
        if (user_pointer.* & present != 0) return;
        const alias_pointer = &table(aliases[self.slot])[group];
        const user_table = try allocateFrame(0);
        errdefer _ = frame.free(user_table);
        const alias_table = try allocateFrame(0);
        @memset(table(user_table), 0);
        @memset(table(alias_table), 0);
        user_pointer.* = user_table | present | writable | user;
        alias_pointer.* = alias_table | present | writable;
    }

    fn map(self: Space, index: usize, physical: u64, flags: u64) void {
        pageEntry(self.pages, index).?.* = physical | present | user | flags;
        pageEntry(aliases[self.slot], index).?.* = physical | present | writable | (flags & file_backed);
        self.invalidatePage(index);
    }

    fn invalidatePage(self: Space, index: usize) void {
        invalidate(@intFromPtr(self.memory.ptr) + index * page_size);
        if (user_directory_entry.* & physical_mask == self.pages) invalidate(@as(usize, user_base) + index * page_size);
    }

    fn unmap(self: Space, index: usize) void {
        const entry = pageEntry(self.pages, index) orelse return;
        if (entry.* & present == 0) {
            if (entry.* != 0) swap.release(@intCast(entry.* >> 1));
            entry.* = 0;
            return;
        }
        const physical = entry.* & physical_mask;
        entry.* = 0;
        pageEntry(aliases[self.slot], index).?.* = 0;
        self.invalidatePage(index);
        dropPage(physical);
    }

    fn clearRange(self: Space, start: usize, end: usize) void {
        for (start..end) |group| {
            const user_pointer = &table(self.pages)[group];
            if (user_pointer.* & present == 0) continue;
            for (group * entries_per_table..(group + 1) * entries_per_table) |index| self.unmap(index);
            const alias_pointer = &table(aliases[self.slot])[group];
            const user_table = user_pointer.* & physical_mask;
            const alias_table = alias_pointer.* & physical_mask;
            user_pointer.* = 0;
            alias_pointer.* = 0;
            reload();
            _ = frame.free(user_table);
            _ = frame.free(alias_table);
        }
    }

    pub fn destroy(self: Space) void {
        self.clearRange(0, limit / group_size);
        const kernel_pages = aliases[self.slot] & physical_mask;
        aliases[self.slot] = 0;
        directories[self.slot] = 0;
        if (user_directory_entry.* & physical_mask == self.pages) user_directory_entry.* = 0;
        reload();
        _ = frame.free(kernel_pages);
        _ = frame.free(self.pages);
    }

    pub fn clone(self: Space) Error!Space {
        var child = try empty(self.text_end, self.program_break, self.executable());
        errdefer child.destroy();
        defer reload();
        child.initial_end = self.initial_end;
        backings[child.slot].library = self.library();
        for (table(self.pages)[0 .. limit / group_size], 0..) |pointer, group| {
            if (pointer & present == 0) continue;
            try child.ensureTables(group);
            for (table(pointer), 0..) |*entry, offset| {
                const index = group * entries_per_table + offset;
                if (entry.* & present == 0) {
                    if (entry.* != 0) {
                        swap.retain(@intCast(entry.* >> 1));
                        pageEntry(child.pages, index).?.* = entry.*;
                    }
                    continue;
                }
                const physical = entry.* & physical_mask;
                if (entry.* & writable != 0) entry.* = (entry.* & ~@as(u64, writable)) | copy_on_write;
                child.map(index, physical, entry.* & (copy_on_write | file_backed));
                references[physical / page_size] += 1;
            }
        }
        return child;
    }

    pub fn fault(self: Space, linear: u64, protection: bool, write: bool) Error!bool {
        if (linear < user_base or linear - user_base >= limit) return false;
        const address = linear - user_base;
        if (!protection) return self.loadPage(address, write);
        return write and try self.writeFault(address / page_size);
    }

    fn writeFault(self: Space, index: usize) Error!bool {
        const entry = self.entryAt(index);
        if (entry & copy_on_write == 0) return false;
        const old_page = entry & physical_mask;
        if (references[old_page / page_size] == 1) {
            self.map(index, old_page, writable);
        } else {
            const new_page = try allocatePage(old_page);
            @memcpy(pageBytes(new_page), pageBytes(old_page));
            self.map(index, new_page, writable);
            dropPage(old_page);
        }
        return true;
    }

    fn regionEnd(self: Space, address: u64) u32 {
        if (address >= stack_top - stack_size) return limit;
        return self.data_end;
    }

    fn sharedPage(self: Space, index: usize, image: Image) ?u64 {
        for (aliases[0..alias_slots], 0..) |alias, slot| {
            if (alias & present == 0 or slot == self.slot) continue;
            const other = if (index * page_size >= stack_top) backings[slot].library orelse continue else backings[slot].executable;
            if (!image.eql(other)) continue;
            const alias_entry = pageEntry(alias, index) orelse continue;
            if (alias_entry.* & present != 0 and alias_entry.* & file_backed != 0) return alias_entry.* & physical_mask;
        }
        return null;
    }

    fn loadPage(self: Space, address: u64, write: bool) Error!bool {
        if (address >= self.regionEnd(address)) return false;
        const index = address / page_size;
        const offset = index * page_size;
        const text_page = index < self.text_end / page_size;
        if (write and text_page) return false;
        const entry = self.entryAt(index);
        if (entry & present != 0) return true;
        try self.ensureTables(index / entries_per_table);
        if (entry != 0) {
            const slot: u16 = @intCast(entry >> 1);
            const physical = try allocatePage(0);
            errdefer dropPage(physical);
            try swap.read(slot, pageBytes(physical));
            self.map(index, physical, writable);
            swap.release(slot);
            return true;
        }
        const image_offset = if (offset >= stack_top) offset - stack_top else offset;
        const candidate = if (offset >= stack_top) self.library() else self.executable();
        const image = if (candidate) |item| if (image_offset < item.size) item else null else null;
        const flags = if (write or image == null) writable else file_backed | (if (text_page) @as(u64, 0) else copy_on_write);
        if (!write) if (image) |item| {
            if (self.sharedPage(index, item)) |physical| {
                self.map(index, physical, flags);
                references[physical / page_size] += 1;
                return true;
            }
        };
        const physical = try allocatePage(0);
        errdefer dropPage(physical);
        if (image) |item| {
            const length = @min(page_size, item.size - image_offset);
            const read_length = try item.fs.read(item.inode, item.offset + image_offset, pageBytes(physical)[0..length]);
            if (read_length != length) return error.InvalidProgram;
        }
        self.map(index, physical, flags);
        return true;
    }

    pub fn setBreak(self: *Space, address: u32) u32 {
        if (address < self.initial_end or address > stack_top - stack_size) return self.program_break;
        const end = std.mem.alignForward(u32, address, page_size);
        if (address > self.program_break and self.program_break < self.data_end and
            self.entryAt(self.program_break / page_size) != 0)
        {
            if (!(self.loadPage(self.program_break, true) catch return self.program_break)) return self.program_break;
            _ = self.writeFault(self.program_break / page_size) catch return self.program_break;
            @memset(self.memory[self.program_break..@min(address, self.data_end)], 0);
        }
        if (end < self.data_end) for (end / page_size..self.data_end / page_size) |index| self.unmap(index);
        self.data_end = end;
        self.program_break = address;
        return address;
    }

    pub fn activate(self: Space) void {
        if (user_directory_entry.* & physical_mask == self.pages) return;
        user_directory_entry.* = self.pages | present | writable | user;
        reload();
    }

    pub fn bytes(self: Space, address: u32, size: u32, write: bool) Error![]u8 {
        const region_end = self.regionEnd(address);
        if (address >= region_end or size > region_end - address) return error.InvalidPointer;
        const end = address + size;
        if (size != 0) {
            const first = address / page_size;
            const last = (end - 1) / page_size;
            for (first..last + 1) |index| {
                if (!try self.loadPage(index * page_size, write)) return error.InvalidPointer;
                if (write) _ = try self.writeFault(index);
                pin(self.entryAt(index) & physical_mask);
            }
        }
        return self.memory[address..end];
    }

    pub fn string(self: Space, address: u32) Error![]const u8 {
        if (address == 0) return error.InvalidPointer;
        const end = self.regionEnd(address);
        if (address >= end) return error.InvalidPointer;
        const maximum = @min(end, address + 4096);
        var cursor = address;
        while (cursor < maximum) {
            const next = @min(maximum, std.mem.alignForward(u32, cursor + 1, page_size));
            const chunk = try self.bytes(cursor, next - cursor, false);
            if (std.mem.indexOfScalar(u8, chunk, 0)) |length| return self.memory[address .. cursor + length];
            cursor = next;
        }
        return error.InvalidPointer;
    }
};

test "user directory avoids all firmware memory ranges below 4 GiB" {
    const stride = 48;
    var map: [3 * stride]u8 = @splat(0);
    const info: BootInfo = .{
        .memory_map = &map,
        .memory_map_size = map.len,
        .descriptor_stride = stride,
        .descriptor_count = 3,
    };
    std.mem.writeInt(u64, map[8..16], directory_size - page_size, .little);
    std.mem.writeInt(u64, map[24..32], 2, .little);
    std.mem.writeInt(u64, map[stride + 8 ..][0..8], 3 * directory_size - page_size, .little);
    std.mem.writeInt(u64, map[stride + 24 ..][0..8], 1, .little);
    try std.testing.expectEqual(@as(?u32, 3 * directory_size), findUserDirectory(&info));
    std.mem.writeInt(u64, map[2 * stride + 8 ..][0..8], 4 * directory_size - page_size, .little);
    std.mem.writeInt(u64, map[2 * stride + 24 ..][0..8], 1, .little);
    try std.testing.expectEqual(null, findUserDirectory(&info));
}

test "file page sharing requires a clean page with matching volume and file range" {
    var alias_roots: Table align(page_size) = @splat(0);
    var other_directory: Table align(page_size) = @splat(0);
    var other_pages: Table align(page_size) = @splat(0);
    const physical = 8 * page_size;
    const image: Space.Image = .{
        .fs = undefined,
        .inode = .{ .number = 2, .mode = 0o100755, .size = 5120, .uid = 0, .gid = 0, .links = 1, .mtime = 0, .zones = @splat(0) },
        .offset = 1024,
        .size = 4096,
    };
    const space: Space = .{ .slot = 0, .memory = undefined, .pages = undefined, .text_end = 0, .data_end = 0, .initial_end = 0, .program_break = 0 };
    aliases = &alias_roots;
    defer aliases = undefined;
    alias_roots[1] = @intFromPtr(&other_directory) | present;
    other_directory[0] = @intFromPtr(&other_pages) | present;
    backings[1] = .{ .executable = image, .library = image };
    other_pages[0] = physical | present | file_backed;
    try std.testing.expectEqual(@as(?u64, physical), space.sharedPage(0, image));
    var different = image;
    different.inode.volume = .data;
    try std.testing.expectEqual(null, space.sharedPage(0, different));
    different = image;
    different.size -= 1;
    try std.testing.expectEqual(null, space.sharedPage(0, different));
    other_pages[0] = physical | present | writable;
    try std.testing.expectEqual(null, space.sharedPage(0, image));
    other_directory[stack_top / group_size] = @intFromPtr(&other_pages) | present;
    other_pages[0] = physical | present | file_backed;
    try std.testing.expectEqual(@as(?u64, physical), space.sharedPage(stack_top / page_size, image));
    backings[1].library = null;
    try std.testing.expectEqual(null, space.sharedPage(stack_top / page_size, image));
}
