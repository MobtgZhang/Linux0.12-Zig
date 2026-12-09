const std = @import("std");

pub const BLOCK_SIZE = 1024;
pub const NAME_LEN = 14;
pub const ROOT_INO = 1;
const inode_size = 32;
const entry_size = 16;
const pointers_per_block = BLOCK_SIZE / 2;
const directory_mode: u16 = 0o040000;
const regular_mode: u16 = 0o100000;
const symlink_mode: u16 = 0o120000;
const fs_magic = 0x137f;

pub const max_image_size = 4 * 1024 * 1024;
pub const Error = error{
    InvalidFilesystem,
    InvalidInode,
    NotDirectory,
    NotRegularFile,
    NotFound,
    NameTooLong,
    ReadOnly,
    NoSpace,
    FileTooLarge,
    Exists,
    IsDirectory,
    DirectoryNotEmpty,
    TooManyLinks,
    InvalidName,
    SymlinkLoop,
    CrossDevice,
    Busy,
};

pub const Volume = enum(u16) { root = 0x0101, data = 0x0305 };

pub const Node = struct {
    volume: Volume = .root,
    number: u16 = ROOT_INO,

    pub fn eql(self: Node, other: Node) bool {
        return self.volume == other.volume and self.number == other.number;
    }
};

pub const InodeTimes = struct { access: u32 = 0, change: u32 = 0 };

pub const Inode = struct {
    volume: Volume = .root,
    number: u16,
    mode: u16,
    size: u32,
    uid: u16,
    gid: u8,
    links: u8,
    mtime: u32,
    times: InodeTimes = .{},
    zones: [9]u16,

    pub fn isDirectory(self: Inode) bool {
        return self.mode & 0o170000 == directory_mode;
    }

    pub fn isRegular(self: Inode) bool {
        return self.mode & 0o170000 == regular_mode;
    }

    pub fn isSymlink(self: Inode) bool {
        return self.mode & 0o170000 == symlink_mode;
    }

    pub fn node(self: Inode) Node {
        return .{ .volume = self.volume, .number = self.number };
    }
};

pub const DirEntry = struct {
    number: u16,
    name: [NAME_LEN]u8,

    pub fn basename(self: *const DirEntry) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }
};

pub const Minix = struct {
    volume: Volume = .root,
    image: []const u8,
    writable: ?[]u8 = null,
    inode_times: ?[]InodeTimes = null,
    inode_count: u16,
    inode_table: usize,
    zone_bitmap: usize,
    first_zone: u16,
    zone_count: u16,
    max_size: u32,

    pub fn mount(image: []const u8) Error!Minix {
        if (image.len < 2 * BLOCK_SIZE) return error.InvalidFilesystem;
        const superblock = image[BLOCK_SIZE..][0..BLOCK_SIZE];
        const inode_count = word(superblock, 0);
        const zone_count = word(superblock, 2);
        const imaps = word(superblock, 4);
        const zmaps = word(superblock, 6);
        const first_zone = word(superblock, 8);
        if (word(superblock, 16) != fs_magic or word(superblock, 10) != 0 or inode_count == 0 or
            imaps == 0 or imaps > 8 or zmaps == 0 or zmaps > 8 or
            zone_count <= first_zone or zone_count > image.len / BLOCK_SIZE) return error.InvalidFilesystem;
        const inode_table = (2 + @as(usize, imaps) + zmaps) * BLOCK_SIZE;
        if (inode_table + @as(usize, inode_count) * inode_size > @as(usize, first_zone) * BLOCK_SIZE or
            inode_count >= @as(usize, imaps) * BLOCK_SIZE * 8 or
            zone_count - first_zone >= @as(usize, zmaps) * BLOCK_SIZE * 8)
            return error.InvalidFilesystem;

        const fs: Minix = .{
            .image = image,
            .inode_count = inode_count,
            .inode_table = inode_table,
            .zone_bitmap = (2 + @as(usize, imaps)) * BLOCK_SIZE,
            .first_zone = first_zone,
            .zone_count = zone_count,
            .max_size = @min(std.mem.readInt(u32, superblock[12..16], .little), (7 + pointers_per_block + pointers_per_block * pointers_per_block) * BLOCK_SIZE),
        };
        const root = try fs.inode(ROOT_INO);
        if (!root.isDirectory() or root.size < 2 * entry_size) return error.InvalidFilesystem;
        const dot = try fs.nextEntry(root, 0) orelse return error.InvalidFilesystem;
        const dotdot = try fs.nextEntry(root, 1) orelse return error.InvalidFilesystem;
        if (dot.number != ROOT_INO or !std.mem.eql(u8, dot.basename(), ".") or
            dotdot.number != ROOT_INO or !std.mem.eql(u8, dotdot.basename(), "..")) return error.InvalidFilesystem;
        return fs;
    }

    pub fn mountWritable(image: []u8) Error!Minix {
        var fs = try mount(image);
        fs.writable = image;
        return fs;
    }

    fn inodeOffset(self: Minix, number: u16) usize {
        return self.inode_table + (@as(usize, number) - 1) * inode_size;
    }

    pub fn inode(self: Minix, number: u16) Error!Inode {
        if (number == 0 or number > self.inode_count) return error.InvalidInode;
        const raw = self.image[self.inodeOffset(number)..][0..inode_size];
        if (word(raw, 0) == 0) return error.InvalidInode;
        var result: Inode = .{
            .volume = self.volume,
            .number = number,
            .mode = word(raw, 0),
            .size = std.mem.readInt(u32, raw[4..8], .little),
            .uid = word(raw, 2),
            .mtime = std.mem.readInt(u32, raw[8..12], .little),
            .times = if (self.inode_times) |times| times[number - 1] else .{},
            .gid = raw[12],
            .links = raw[13],
            .zones = undefined,
        };
        for (&result.zones, 0..) |*zone, index| zone.* = word(raw, 14 + index * 2);
        return result;
    }

    fn block(self: Minix, zone: u16) Error!?[]const u8 {
        if (zone == 0) return null;
        if (zone < self.first_zone or zone >= self.zone_count) return error.InvalidFilesystem;
        return self.image[@as(usize, zone) * BLOCK_SIZE ..][0..BLOCK_SIZE];
    }

    fn pointer(self: Minix, zone: u16, index: usize) Error!u16 {
        const bytes = try self.block(zone) orelse return 0;
        return word(bytes, index * 2);
    }

    fn dataBlock(self: Minix, item: Inode, index: usize) Error!?[]const u8 {
        if (index < 7) return self.block(item.zones[index]);
        if (index < 7 + pointers_per_block) return self.block(try self.pointer(item.zones[7], index - 7));
        const indirect_index = index - 7 - pointers_per_block;
        if (indirect_index >= pointers_per_block * pointers_per_block) return error.InvalidFilesystem;
        const indirect = try self.pointer(item.zones[8], indirect_index / pointers_per_block);
        return self.block(try self.pointer(indirect, indirect_index % pointers_per_block));
    }

    pub fn read(self: Minix, item: Inode, offset: usize, dest: []u8) Error!usize {
        if (!item.isRegular() and !item.isDirectory()) return error.NotRegularFile;
        if (offset >= item.size) return 0;
        const length = @min(dest.len, item.size - offset);
        var copied: usize = 0;
        while (copied < length) {
            const position = offset + copied;
            const byte = position % BLOCK_SIZE;
            const size = @min(length - copied, BLOCK_SIZE - byte);
            const range = dest[copied..][0..size];
            if (try self.dataBlock(item, position / BLOCK_SIZE)) |data| {
                @memcpy(range, data[byte..][0..size]);
            } else {
                @memset(range, 0);
            }
            copied += size;
        }
        return copied;
    }

    pub fn nextEntry(self: Minix, dir: Inode, index: usize) Error!?DirEntry {
        if (!dir.isDirectory()) return error.NotDirectory;
        if (dir.size % entry_size != 0) return error.InvalidFilesystem;
        if (index >= dir.size / entry_size) return null;
        var bytes: [entry_size]u8 = undefined;
        _ = try self.read(dir, index * entry_size, &bytes);
        const number = word(&bytes, 0);
        if (number > self.inode_count) return error.InvalidInode;
        return .{ .number = number, .name = bytes[2..].* };
    }

    pub fn resolve(self: Minix, start: u16, path: []const u8) Error!Inode {
        return self.resolvePath(start, path, true, 0);
    }

    pub fn resolveEntry(self: Minix, start: u16, path: []const u8) Error!Inode {
        return self.resolvePath(start, path, false, 0);
    }

    fn resolvePath(self: Minix, start: u16, path: []const u8, follow: bool, depth: usize) Error!Inode {
        if (path.len == 0) return error.NotFound;
        if (depth == 8) return error.SymlinkLoop;
        const must_be_directory = path[path.len - 1] == '/';
        var result = try self.inode(if (path[0] == '/') ROOT_INO else start);
        var components = std.mem.tokenizeScalar(u8, path, '/');
        while (components.next()) |name| {
            const item = try self.lookup(result, name);
            result = if (item.isSymlink() and (follow or must_be_directory or components.peek() != null))
                try self.resolvePath(result.number, try self.linkTarget(item), true, depth + 1)
            else
                item;
        }
        if (must_be_directory and !result.isDirectory()) return error.NotDirectory;
        return result;
    }

    pub fn lookup(self: Minix, dir: Inode, name: []const u8) Error!Inode {
        if (name.len > NAME_LEN) return error.NameTooLong;
        var index: usize = 0;
        while (try self.nextEntry(dir, index)) |entry| : (index += 1) {
            if (entry.number != 0 and std.mem.eql(u8, entry.basename(), name)) return self.inode(entry.number);
        }
        return error.NotFound;
    }

    pub fn linkTarget(self: Minix, item: Inode) Error![]const u8 {
        if (!item.isSymlink()) return error.InvalidName;
        if (item.size >= BLOCK_SIZE) return error.InvalidFilesystem;
        const bytes = try self.block(item.zones[0]) orelse return error.InvalidFilesystem;
        if (bytes[item.size] != 0) return error.InvalidFilesystem;
        return bytes[0..item.size];
    }

    fn allocateBit(self: Minix, start: usize, limit: usize) Error!u16 {
        const image = self.writable orelse return error.ReadOnly;
        for (1..limit) |index| {
            const byte = &image[start + index / 8];
            const mask = bitmapMask(index);
            if (byte.* & mask != 0) continue;
            byte.* |= mask;
            return @intCast(index);
        }
        return error.NoSpace;
    }

    fn freeBit(image: []u8, start: usize, index: usize) void {
        image[start + index / 8] &= ~bitmapMask(index);
    }

    fn bitmapMask(index: usize) u8 {
        return @as(u8, 1) << @as(u3, @truncate(index));
    }

    fn ensureZone(self: Minix, image: []u8, slot: usize, indices: []const usize) Error!usize {
        var zone = word(image, slot);
        const allocated = zone == 0;
        if (allocated) {
            zone = try self.allocateBit(self.zone_bitmap, @as(usize, self.zone_count) - self.first_zone + 1) + (self.first_zone - 1);
            putWord(image, slot, zone);
        }
        _ = try self.block(zone);
        const offset = @as(usize, zone) * BLOCK_SIZE;
        if (allocated) @memset(image[offset..][0..BLOCK_SIZE], 0);
        errdefer if (allocated) {
            putWord(image, slot, 0);
            freeBit(image, self.zone_bitmap, zone - self.first_zone + 1);
        };
        if (indices.len == 0) return offset;
        return self.ensureZone(image, offset + indices[0] * 2, indices[1..]);
    }

    fn writeBlock(self: Minix, image: []u8, item: Inode, index: usize) Error!usize {
        const zones = self.inodeOffset(item.number) + 14;
        if (index < 7) return self.ensureZone(image, zones + index * 2, &.{});
        if (index < 7 + pointers_per_block) return self.ensureZone(image, zones + 14, &.{index - 7});
        const indirect = index - 7 - pointers_per_block;
        return self.ensureZone(image, zones + 16, &.{ indirect / pointers_per_block, indirect % pointers_per_block });
    }

    fn writeData(self: Minix, item: Inode, offset: usize, data: []const u8) Error!usize {
        const image = self.writable orelse return error.ReadOnly;
        if (data.len == 0) return 0;
        if (offset >= self.max_size) return error.FileTooLarge;
        const limit = @min(data.len, self.max_size - offset);
        var written: usize = 0;
        while (written < limit) {
            const position = offset + written;
            const block_offset = self.writeBlock(image, item, position / BLOCK_SIZE) catch |err| {
                if (written == 0) return err;
                break;
            };
            const byte = position % BLOCK_SIZE;
            const size = @min(BLOCK_SIZE - byte, limit - written);
            @memcpy(image[block_offset + byte ..][0..size], data[written..][0..size]);
            written += size;
        }
        if (offset + written > item.size) {
            std.mem.writeInt(u32, image[self.inodeOffset(item.number) + 4 ..][0..4], @intCast(offset + written), .little);
        }
        return written;
    }

    pub fn write(self: Minix, number: u16, offset: usize, data: []const u8) Error!usize {
        const item = try self.inode(number);
        if (!item.isRegular()) return error.NotRegularFile;
        return self.writeData(item, offset, data);
    }

    fn validateZone(self: Minix, zone: u16, depth: usize) Error!void {
        const block_data = try self.block(zone) orelse return;
        if (depth == 0) return;
        for (0..pointers_per_block) |index| try self.validateZone(word(block_data, index * 2), depth - 1);
    }

    fn freeZone(self: Minix, image: []u8, zone: u16, depth: usize) void {
        if (zone == 0) return;
        if (depth != 0) {
            const bytes = image[@as(usize, zone) * BLOCK_SIZE ..][0..BLOCK_SIZE];
            for (0..pointers_per_block) |index| self.freeZone(image, word(bytes, index * 2), depth - 1);
        }
        freeBit(image, self.zone_bitmap, zone - self.first_zone + 1);
    }

    fn clearData(self: Minix, image: []u8, item: Inode) Error!void {
        if (!item.isRegular() and !item.isDirectory() and !item.isSymlink()) return;
        for (item.zones, 0..) |zone, index| try self.validateZone(zone, index -| 6);
        for (item.zones, 0..) |zone, index| self.freeZone(image, zone, index -| 6);
        const raw = image[self.inodeOffset(item.number)..][0..inode_size];
        @memset(raw[4..8], 0);
        @memset(raw[14..], 0);
    }

    pub fn truncate(self: Minix, item: Inode) Error!void {
        const image = self.writable orelse return error.ReadOnly;
        if (!item.isRegular()) return error.NotRegularFile;
        try self.clearData(image, item);
    }

    fn recycle(self: Minix, image: []u8, item: Inode) Error!void {
        try self.clearData(image, item);
        if (self.inode_times) |times| times[item.number - 1] = .{};
        @memset(image[self.inodeOffset(item.number)..][0..inode_size], 0);
        freeBit(image, 2 * BLOCK_SIZE, item.number);
    }

    pub fn reap(self: Minix, number: u16) Error!void {
        const image = self.writable orelse return error.ReadOnly;
        const item = try self.inode(number);
        if (item.links == 0) try self.recycle(image, item);
    }

    const Parent = struct { dir: Inode, name: []const u8 };

    fn parent(self: Minix, start: u16, path_arg: []const u8, directory: bool) Error!Parent {
        const path = if (directory) std.mem.trimEnd(u8, path_arg, "/") else path_arg;
        const split = if (std.mem.lastIndexOfScalar(u8, path, '/')) |index| index + 1 else 0;
        const name = path[split..];
        if (name.len > NAME_LEN) return error.NameTooLong;
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidName;
        const dir = if (split == 0) try self.inode(start) else try self.resolve(start, path[0..split]);
        if (!dir.isDirectory()) return error.NotDirectory;
        return .{ .dir = dir, .name = name };
    }

    fn setEntry(self: Minix, dir: Inode, index: usize, entry: InitEntry) Error!void {
        var raw: [entry_size]u8 = @splat(0);
        makeEntry(&raw, 0, entry);
        if (self.max_size < (index + 1) * entry_size) return error.FileTooLarge;
        if (try self.writeData(dir, index * entry_size, &raw) != entry_size) return error.FileTooLarge;
    }

    fn insertEntry(self: Minix, target: Parent, number: u16) Error!void {
        var index: usize = 0;
        var free: ?usize = null;
        while (try self.nextEntry(target.dir, index)) |entry| : (index += 1) {
            if (entry.number == 0) {
                if (free == null) free = index;
            } else if (std.mem.eql(u8, entry.basename(), target.name)) return error.Exists;
        }
        try self.setEntry(target.dir, free orelse index, .{ number, target.name });
    }

    pub fn create(self: Minix, start: u16, path: []const u8, mode: u16, directory: bool) Error!Inode {
        return self.createNode(start, path, mode, if (directory) directory_mode else regular_mode, "", 0);
    }

    pub fn symlink(self: Minix, start: u16, path: []const u8, destination: []const u8, mode: u16) Error!Inode {
        if (destination.len == 0) return error.NotFound;
        if (destination.len >= BLOCK_SIZE) return error.NameTooLong;
        return self.createNode(start, path, mode, symlink_mode, destination, 0);
    }

    pub fn mknod(self: Minix, start: u16, path: []const u8, mode: u16, device: u16) Error!Inode {
        const kind = mode & 0o170000;
        switch (kind) {
            0, regular_mode => return self.create(start, path, mode, false),
            0o010000 => return self.createNode(start, path, mode, kind, "", 0),
            0o020000, 0o060000 => return self.createNode(start, path, mode, kind, "", device),
            else => return error.InvalidName,
        }
    }

    fn createNode(self: Minix, start: u16, path: []const u8, mode: u16, kind: u16, data: []const u8, device: u16) Error!Inode {
        const image = self.writable orelse return error.ReadOnly;
        const directory = kind == directory_mode;
        const target = try self.parent(start, path, directory);
        if (directory and target.dir.links == 255) return error.TooManyLinks;
        const number = try self.allocateBit(2 * BLOCK_SIZE, @as(usize, self.inode_count) + 1);
        const raw = image[self.inodeOffset(number)..][0..inode_size];
        @memset(raw, 0);
        putWord(raw, 0, (mode & 0o7777) | kind);
        putWord(raw, 14, device);
        raw[13] = if (directory) 2 else 1;
        const item = try self.inode(number);
        errdefer self.recycle(image, self.inode(number) catch unreachable) catch unreachable;
        if (directory) {
            var entries: [2 * entry_size]u8 = @splat(0);
            makeEntry(&entries, 0, .{ number, "." });
            makeEntry(&entries, 1, .{ target.dir.number, ".." });
            if (self.max_size < entries.len) return error.FileTooLarge;
            _ = try self.writeData(item, 0, &entries);
        } else if (data.len != 0) {
            if (self.max_size < data.len) return error.FileTooLarge;
            _ = try self.writeData(item, 0, data);
        }
        try self.insertEntry(target, number);
        if (directory) image[self.inodeOffset(target.dir.number) + 13] += 1;
        return self.inode(number);
    }

    pub fn link(self: Minix, start: u16, item: Inode, path: []const u8) Error!void {
        const image = self.writable orelse return error.ReadOnly;
        if (item.isDirectory()) return error.IsDirectory;
        if (item.links == 255) return error.TooManyLinks;
        try self.insertEntry(try self.parent(start, path, false), item.number);
        image[self.inodeOffset(item.number) + 13] += 1;
    }

    pub fn chmod(self: Minix, item: Inode, mode: u16) Error!void {
        const image = self.writable orelse return error.ReadOnly;
        putWord(image, self.inodeOffset(item.number), (item.mode & 0o170000) | (mode & 0o7777));
    }

    pub fn chown(self: Minix, item: Inode, uid: u16, gid: u8) Error!void {
        const image = self.writable orelse return error.ReadOnly;
        const raw = image[self.inodeOffset(item.number)..][0..inode_size];
        putWord(raw, 2, uid);
        raw[12] = gid;
    }

    pub fn setMtime(self: Minix, number: u16, seconds: u32) Error!void {
        const image = self.writable orelse return error.ReadOnly;
        std.mem.writeInt(u32, image[self.inodeOffset(number) + 8 ..][0..4], seconds, .little);
    }

    pub fn touch(self: Minix, number: u16, access: ?u32, change: ?u32) void {
        const times = self.inode_times orelse return;
        const entry = &times[number - 1];
        if (access) |value| entry.access = value;
        if (change) |value| entry.change = value;
    }

    pub fn remove(self: Minix, start: u16, path: []const u8, directory: bool) Error!u16 {
        const image = self.writable orelse return error.ReadOnly;
        const target = try self.parent(start, path, directory);
        var index: usize = 0;
        while (try self.nextEntry(target.dir, index)) |entry| : (index += 1) {
            if (entry.number == 0 or !std.mem.eql(u8, entry.basename(), target.name)) continue;
            const item = try self.inode(entry.number);
            if (directory != item.isDirectory()) return if (directory) error.NotDirectory else error.IsDirectory;
            if (item.links == 0 or item.number == ROOT_INO) return error.InvalidFilesystem;
            if (directory) {
                var child: usize = 2;
                while (try self.nextEntry(item, child)) |member| : (child += 1) {
                    if (member.number != 0) return error.DirectoryNotEmpty;
                }
                if (target.dir.links < 2) return error.InvalidFilesystem;
            }
            try self.setEntry(target.dir, index, .{ 0, "" });
            image[self.inodeOffset(item.number) + 13] = if (directory) 0 else item.links - 1;
            if (directory) image[self.inodeOffset(target.dir.number) + 13] -= 1;
            return item.number;
        }
        return error.NotFound;
    }
};

fn word(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn putWord(bytes: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

const default_blocks = 16;
var default_image: [1440 * BLOCK_SIZE]u8 = undefined;

pub fn defaultRoot(shell: []const u8) Error!Minix {
    makeImage(&default_image, 480);
    const fs = try Minix.mountWritable(&default_image);
    _ = try fs.create(ROOT_INO, "/bin", 0o755, true);
    _ = try fs.create(ROOT_INO, "/usr/bin", 0o755, true);
    _ = try fs.create(ROOT_INO, "/dev", 0o755, true);
    _ = try fs.create(ROOT_INO, "/mnt", 0o755, true);
    _ = try fs.mknod(ROOT_INO, "/dev/hdb", 0o060600, @backingInt(Volume.data));
    _ = try fs.mknod(ROOT_INO, "/dev/fd0", 0o060600, 0x021c);
    _ = try fs.mknod(ROOT_INO, "/dev/ram", 0o060600, @backingInt(Volume.root));
    _ = try fs.mknod(ROOT_INO, "/dev/null", 0o020666, 0x0103);
    _ = try fs.mknod(ROOT_INO, "/dev/tty", 0o020666, 0x0500);
    _ = try fs.mknod(ROOT_INO, "/dev/ttyS0", 0o020600, 0x0440);
    _ = try installExecutable(fs, "/bin/sh", shell);
    const item = try installExecutable(fs, "/bin/help", shell);
    const Command = @import("../user/commands.zig").Command;
    for (std.enums.values(Command)) |command| {
        if (!command.install()) continue;
        const name = @tagName(command);
        var buffer: [24]u8 = undefined;
        const bin = std.fmt.bufPrint(&buffer, "/bin/{s}", .{name}) catch unreachable;
        if (command != .help) try fs.link(ROOT_INO, try fs.inode(item.number), bin);
        const usr_bin = std.fmt.bufPrint(&buffer, "/usr/bin/{s}", .{name}) catch unreachable;
        try fs.link(ROOT_INO, try fs.inode(item.number), usr_bin);
    }
    return fs;
}

fn installExecutable(fs: Minix, path: []const u8, shell: []const u8) Error!Inode {
    const item = try fs.create(ROOT_INO, path, 0o755, false);
    var header: [BLOCK_SIZE]u8 = @splat(0);
    putWord(&header, 0, 0o413);
    std.mem.writeInt(u32, header[4..8], @intCast(shell.len), .little);
    if (try fs.write(item.number, 0, &header) != header.len or
        try fs.write(item.number, header.len, shell) != shell.len) return error.NoSpace;
    return fs.inode(item.number);
}

fn makeDefaultImage(bytes: []u8) void {
    makeImage(bytes, 32);
}

fn makeImage(bytes: []u8, inodes: u16) void {
    @memset(bytes, 0);
    const superblock = bytes[BLOCK_SIZE..][0..BLOCK_SIZE];
    const first_zone = 4 + (std.math.divCeil(u16, inodes, BLOCK_SIZE / inode_size) catch unreachable);
    const fields = [_]u16{ inodes, @intCast(bytes.len / BLOCK_SIZE), 1, 1, first_zone, 0 };
    for (fields, 0..) |value, index| putWord(superblock, index * 2, value);
    const max_blocks = 7 + pointers_per_block + pointers_per_block * pointers_per_block;
    std.mem.writeInt(u32, superblock[12..16], max_blocks * BLOCK_SIZE, .little);
    putWord(superblock, 16, fs_magic);
    putWord(superblock, 18, 1);
    setBitmap(bytes[2 * BLOCK_SIZE ..][0..BLOCK_SIZE], 7, @as(usize, inodes) + 1);
    setBitmap(bytes[3 * BLOCK_SIZE ..][0..BLOCK_SIZE], 7, 1 + fields[1] - fields[4]);

    makeDirectory(bytes, 1, 1, &.{ .{ 2, "etc" }, .{ 3, "tmp" }, .{ 4, "usr" } }, 5);
    makeDirectory(bytes, 2, 1, &.{.{ 5, "rc" }}, 2);
    makeDirectory(bytes, 3, 1, &.{}, 2);
    makeDirectory(bytes, 4, 1, &.{.{ 6, "root" }}, 3);
    makeDirectory(bytes, 6, 4, &.{}, 2);
    const rc = "echo Linux 0.12-Zig\necho Minix V1 root mounted\n";
    makeInode(bytes, 5, regular_mode | 0o644, rc.len, 1);
    @memcpy(bytes[(@as(usize, first_zone) + 4) * BLOCK_SIZE ..][0..rc.len], rc);
}

fn setBitmap(bitmap: []u8, used: usize, end: usize) void {
    for (0..bitmap.len * 8) |index| {
        if (index < used or index >= end) bitmap[index / 8] |= @as(u8, 1) << @as(u3, @truncate(index));
    }
}

const InitEntry = struct { u16, []const u8 };

fn makeDirectory(image: []u8, number: u16, parent: u16, entries: []const InitEntry, links: u8) void {
    const zone = image[@as(usize, inodeZone(image, number)) * BLOCK_SIZE ..][0..BLOCK_SIZE];
    makeInode(image, number, directory_mode | 0o755, @intCast((entries.len + 2) * entry_size), links);
    makeEntry(zone, 0, .{ number, "." });
    makeEntry(zone, 1, .{ parent, ".." });
    for (entries, 2..) |entry, index| makeEntry(zone, index, entry);
}

fn inodeZone(image: []const u8, number: u16) u16 {
    return word(image, BLOCK_SIZE + 8) + number - 1;
}

fn makeInode(image: []u8, number: u16, mode: u16, size: u32, links: u8) void {
    const raw = image[4 * BLOCK_SIZE + (@as(usize, number) - 1) * inode_size ..][0..inode_size];
    putWord(raw, 0, mode);
    std.mem.writeInt(u32, raw[4..8], size, .little);
    raw[13] = links;
    putWord(raw, 14, inodeZone(image, number));
}

fn makeEntry(zone: []u8, index: usize, entry: InitEntry) void {
    const raw = zone[index * entry_size ..][0..entry_size];
    putWord(raw, 0, entry[0]);
    @memcpy(raw[2..][0..entry[1].len], entry[1]);
}

test "mount the default image and resolve directory entries" {
    var image: [default_blocks * BLOCK_SIZE]u8 = undefined;
    makeDefaultImage(&image);
    const fs = try Minix.mount(&image);
    const home = try fs.resolve(ROOT_INO, "/usr/root");
    const rc = try fs.resolve(home.number, "../../etc//rc");
    var data: [64]u8 = undefined;
    const size = try fs.read(rc, 5, &data);
    try std.testing.expectEqualStrings("Linux 0.12-Zig\necho Minix V1 root mounted\n", data[0..size]);
    try std.testing.expectError(error.NotDirectory, fs.resolve(ROOT_INO, "/etc/rc/"));
    try std.testing.expectError(error.NotFound, fs.resolve(ROOT_INO, "/missing"));
}

test "reject corrupt superblocks and data zone references" {
    var image: [default_blocks * BLOCK_SIZE]u8 = undefined;
    makeDefaultImage(&image);
    try std.testing.expectError(error.InvalidFilesystem, Minix.mount(image[0..BLOCK_SIZE]));
    putWord(&image, BLOCK_SIZE + 16, 0);
    try std.testing.expectError(error.InvalidFilesystem, Minix.mount(&image));
    putWord(&image, BLOCK_SIZE + 16, fs_magic);
    putWord(&image, 4 * BLOCK_SIZE + 14, 4);
    try std.testing.expectError(error.InvalidFilesystem, Minix.mount(&image));
}

test "read a double indirect zone and sparse blocks" {
    var image: [default_blocks * BLOCK_SIZE]u8 = undefined;
    makeDefaultImage(&image);
    const raw_inode = image[4 * BLOCK_SIZE + 4 * inode_size ..][0..inode_size];
    const offset = (7 + pointers_per_block) * BLOCK_SIZE;
    std.mem.writeInt(u32, raw_inode[4..8], offset + 5, .little);
    putWord(raw_inode, 30, 11);
    putWord(&image, 11 * BLOCK_SIZE, 12);
    putWord(&image, 12 * BLOCK_SIZE, 13);
    @memcpy(image[13 * BLOCK_SIZE ..][0..5], "Minix");
    const fs = try Minix.mount(&image);
    const item = try fs.inode(5);
    var buffer: [7]u8 = undefined;
    try std.testing.expectEqual(buffer.len, try fs.read(item, offset - 2, &buffer));
    try std.testing.expectEqualStrings("\x00\x00Minix", &buffer);
}

test "write sparse data and release indirect zones after the final link closes" {
    var image: [default_blocks * BLOCK_SIZE]u8 = undefined;
    makeDefaultImage(&image);
    const fs = try Minix.mountWritable(&image);
    const item = try fs.create(ROOT_INO, "/tmp/file", 0o600, false);
    const offset = (7 + pointers_per_block) * BLOCK_SIZE;
    try std.testing.expectEqual(@as(usize, 5), try fs.write(item.number, offset, "Minix"));
    try fs.link(ROOT_INO, try fs.inode(item.number), "/tmp/link");
    try std.testing.expectEqual(item.number, try fs.remove(ROOT_INO, "/tmp/file", false));
    try std.testing.expectEqual(@as(u8, 1), (try fs.resolve(ROOT_INO, "/tmp/link")).links);
    try std.testing.expectEqual(item.number, try fs.remove(ROOT_INO, "/tmp/link", false));
    var bytes: [7]u8 = undefined;
    try std.testing.expectEqual(bytes.len, try fs.read(try fs.inode(item.number), offset - 2, &bytes));
    try std.testing.expectEqualStrings("\x00\x00Minix", &bytes);
    try fs.reap(item.number);
    try std.testing.expectError(error.InvalidInode, fs.inode(item.number));
    try std.testing.expectEqual(@as(u8, 0x7f), image[3 * BLOCK_SIZE]);
}

test "failed double indirect allocation leaves available zones reusable" {
    var image: [default_blocks * BLOCK_SIZE]u8 = undefined;
    makeDefaultImage(&image);
    const fs = try Minix.mountWritable(&image);
    const item = try fs.create(ROOT_INO, "/tmp/file", 0o600, false);
    const data: [3 * BLOCK_SIZE]u8 = @splat('x');
    try std.testing.expectEqual(data.len, try fs.write(item.number, 0, &data));
    const before = try fs.inode(item.number);
    try std.testing.expectError(error.NoSpace, fs.write(item.number, (7 + pointers_per_block) * BLOCK_SIZE, "x"));
    try std.testing.expectEqualDeep(before, try fs.inode(item.number));
    try std.testing.expectEqual(@as(usize, 2 * BLOCK_SIZE), try fs.write(item.number, data.len, &data));
    try fs.truncate(try fs.inode(item.number));
    try std.testing.expectEqual(@as(u8, 0x7f), image[3 * BLOCK_SIZE]);
}

test "resolve relative symbolic links and reject cycles and nonempty directory removal" {
    var image: [default_blocks * BLOCK_SIZE]u8 = undefined;
    makeDefaultImage(&image);
    const fs = try Minix.mountWritable(&image);
    const dir = try fs.create(ROOT_INO, "/tmp/new/", 0o755, true);
    const link = try fs.symlink(ROOT_INO, "/tmp/new/etc", "../../etc", 0o777);
    try std.testing.expectEqualStrings("../../etc", try fs.linkTarget(try fs.resolveEntry(ROOT_INO, "/tmp/new/etc")));
    try std.testing.expectEqual(@as(u16, 5), (try fs.resolve(ROOT_INO, "/tmp/new/etc/rc")).number);
    try std.testing.expectError(error.DirectoryNotEmpty, fs.remove(ROOT_INO, "/tmp/new", true));
    try std.testing.expectEqual(link.number, try fs.remove(ROOT_INO, "/tmp/new/etc", false));
    try fs.reap(link.number);
    try std.testing.expectEqual(dir.number, try fs.remove(ROOT_INO, "/tmp/new/", true));
    try fs.reap(dir.number);
    _ = try fs.symlink(ROOT_INO, "/tmp/cycle", "cycle", 0o777);
    try std.testing.expectError(error.SymlinkLoop, fs.resolve(ROOT_INO, "/tmp/cycle"));
}

test "resolve mount boundaries and preserve volume identity for equal inode numbers" {
    const Namespace = @import("namespace.zig").Namespace;
    var root_image: [default_blocks * BLOCK_SIZE]u8 = undefined;
    var data_image: [default_blocks * BLOCK_SIZE]u8 = undefined;
    makeDefaultImage(&root_image);
    makeDefaultImage(&data_image);
    const root = try Minix.mountWritable(&root_image);
    var data = try Minix.mountWritable(&data_image);
    data.volume = .data;
    const point = try root.resolve(ROOT_INO, "/tmp");
    const link_inode = try data.symlink(ROOT_INO, "up", "../etc/rc", 0o777);
    var namespace: Namespace = .{ .root = root, .data = .{ .fs = data, .point = point.node() } };
    const mounted_root = try namespace.resolve(.{}, "/tmp", true);
    try std.testing.expectEqual(Volume.data, mounted_root.volume);
    try std.testing.expectEqual(Volume.root, (try namespace.resolve(.{ .cwd = mounted_root.node() }, "..", true)).volume);
    try std.testing.expect((try namespace.resolve(.{}, "/tmp/up", false)).node().eql(link_inode.node()));
    const root_rc = try namespace.resolve(.{}, "/tmp/up", true);
    const data_rc = try namespace.resolve(.{}, "/tmp/etc/rc", true);
    const confined: Namespace.Path = .{ .root = mounted_root.node(), .cwd = mounted_root.node() };
    try std.testing.expect((try namespace.resolve(confined, "/..", true)).node().eql(mounted_root.node()));
    try std.testing.expect((try namespace.resolve(confined, "/up", true)).node().eql(data_rc.node()));
    try std.testing.expectEqual(Volume.root, root_rc.volume);
    try std.testing.expectEqual(root_rc.number, data_rc.number);
    try std.testing.expect(!root_rc.node().eql(data_rc.node()));
    namespace.data = null;
    try std.testing.expect((try namespace.resolve(.{}, "/tmp", true)).node().eql(point.node()));
}
