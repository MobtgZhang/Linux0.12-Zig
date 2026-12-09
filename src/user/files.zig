const std = @import("std");
const io = @import("io.zig");
const Command = @import("commands.zig").Command;
const Stat = io.Stat;
const directory = 0o040000;
const regular = 0o100000;
const symlink = 0o120000;

fn failed(path: []const u8, result: i32) i32 {
    if (result >= 0) return 0;
    io.report(path, result);
    return 1;
}

fn join(buffer: []u8, base: []const u8, name: []const u8) ?[]const u8 {
    const slash = if (std.mem.endsWith(u8, base, "/")) "" else "/";
    return std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ base, slash, name }) catch null;
}

fn entryName(entry: *const [16]u8) ?[]const u8 {
    if (std.mem.readInt(u16, entry[0..2], .little) == 0) return null;
    return std.mem.sliceTo(entry[2..], 0);
}

fn kindName(kind: u16) []const u8 {
    return switch (kind) {
        directory => "directory",
        regular => "regular file",
        symlink => "symbolic link",
        0o020000 => "character device",
        0o060000 => "block device",
        0o010000 => "FIFO",
        else => "special file",
    };
}

fn modeText(mode: u16) [10]u8 {
    var text: [10]u8 = "----------".*;
    text[0] = switch (mode & 0o170000) {
        directory => 'd',
        symlink => 'l',
        0o020000 => 'c',
        0o060000 => 'b',
        0o010000 => 'p',
        else => '-',
    };
    for ("rwxrwxrwx", 0..) |char, index| {
        if (mode & (@as(u16, 0o400) >> @as(u4, @intCast(index))) != 0) text[index + 1] = char;
    }
    for ([_]usize{ 3, 6, 9 }, 0..) |index, bit| {
        if (mode & (@as(u16, 0o4000) >> @as(u4, @intCast(bit))) != 0) {
            const flag: u8 = if (bit == 2) 't' else 's';
            text[index] = if (text[index] == 'x') flag else std.ascii.toUpper(flag);
        }
    }
    return text;
}

const ListFlags = bitpack struct { all: bool = false, long: bool = false, inode: bool = false };

fn listEntry(name: []const u8, path: []const u8, info: Stat, flags: ListFlags) void {
    if (flags.inode) {
        io.number(info.field(2));
        io.write(1, " ");
    }
    if (flags.long) {
        var buffer: [80]u8 = undefined;
        const mode = modeText(info.mode());
        const text = std.fmt.bufPrint(&buffer, "{s} {d} {d} {d} {d} ", .{ &mode, info.raw[6], info.field(8), info.field(10), info.word(16) }) catch unreachable;
        io.write(1, text);
    }
    io.write(1, name);
    if (flags.long and info.kind() == symlink) {
        var target: [1024]u8 = undefined;
        const count = io.pathCall(.readlink, path, @intFromPtr(&target), target.len);
        if (count >= 0) {
            io.write(1, " -> ");
            io.write(1, target[0..@intCast(count)]);
        }
    }
    io.write(1, "\n");
}

fn list(path: []const u8, flags: ListFlags) i32 {
    var info: Stat = .{};
    const status = info.path(path, false);
    if (status < 0) return failed(path, status);
    if (info.kind() != directory) {
        listEntry(path, path, info, flags);
        return 0;
    }
    const opened = io.pathCall(.open, path, 0, 0);
    if (opened < 0) return failed(path, opened);
    const fd: usize = @intCast(opened);
    defer io.close(fd);
    var status_code: i32 = 0;
    while (true) {
        var entry: [16]u8 = undefined;
        const count = io.readFull(fd, &entry);
        if (count == 0) return status_code;
        if (count != entry.len) return failed(path, if (count < 0) count else -5);
        const name = entryName(&entry) orelse continue;
        if (!flags.all and std.mem.startsWith(u8, name, ".")) continue;
        var child_path: [512]u8 = undefined;
        const child = join(&child_path, path, name) orelse {
            status_code = failed(path, -36);
            continue;
        };
        const result = info.path(child, false);
        if (result < 0) status_code = failed(child, result) else listEntry(name, child, info, flags);
    }
}

fn ls(args: io.Args) i32 {
    var flags: ListFlags = .{};
    var start: usize = 0;
    for (args) |arg| {
        const option = std.mem.span(arg.?);
        if (option.len < 2 or option[0] != '-') break;
        start += 1;
        if (io.equal(option, "--")) break;
        for (option[1..]) |char| switch (char) {
            'a' => flags.all = true,
            'l' => flags.long = true,
            'i' => flags.inode = true,
            else => return -22,
        };
    }
    if (start == args.len) return list(".", flags);
    var status: i32 = 0;
    for (args[start..], 0..) |arg, index| {
        const path = std.mem.span(arg.?);
        if (args.len - start > 1) {
            if (index != 0) io.write(1, "\n");
            io.write(1, path);
            io.write(1, ":\n");
        }
        status |= list(path, flags);
    }
    return status;
}

fn mkdirPath(path: []const u8, parents: bool) i32 {
    if (!parents) return io.pathCall(.mkdir, path, 0o777, 0);
    if (path.len == 0) return -2;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |component| {
        const end = @intFromPtr(component.ptr) - @intFromPtr(path.ptr) + component.len;
        const prefix = path[0..end];
        const result = io.pathCall(.mkdir, prefix, 0o777, 0);
        if (result == -17 or result == -22) {
            var info: Stat = .{};
            if (info.path(prefix, true) == 0 and info.kind() == directory) continue;
        }
        if (result < 0) return result;
    }
    return 0;
}

fn remove(path: []const u8, recursive: bool, force: bool, device: ?u16, depth: usize) i32 {
    if (depth == 32) return failed(path, -36);
    const clean = std.mem.trimEnd(u8, path, "/");
    if (clean.len == 0) return failed(path, -22);
    var info: Stat = .{};
    const status = info.path(clean, false);
    if (status < 0) return if (force and status == -2) 0 else failed(path, status);
    if (device) |expected| if (info.field(0) != expected) return failed(path, -16);
    if (info.kind() != directory) {
        if (clean.len != path.len) return failed(path, -20);
        return failed(path, io.pathCall(.unlink, path, 0, 0));
    }
    if (!recursive) return failed(path, -21);

    const name = std.fs.path.basename(clean);
    if (io.equal(name, ".") or io.equal(name, "..")) return failed(path, -22);
    if (device == null) {
        var parent: Stat = .{};
        const parent_result = parent.path(std.fs.path.dirname(clean) orelse ".", true);
        if (parent_result < 0) return failed(path, parent_result);
        if (parent.field(0) != info.field(0)) return failed(path, -16);
    }
    const opened = io.pathCall(.open, clean, 0, 0);
    if (opened < 0) return failed(path, opened);
    const fd: usize = @intCast(opened);
    var open_directory = true;
    defer if (open_directory) io.close(fd);
    var result: i32 = 0;
    while (true) {
        var entry: [16]u8 = undefined;
        const count = io.readFull(fd, &entry);
        if (count == 0) break;
        if (count != entry.len) return failed(path, if (count < 0) count else -5);
        const child_name = entryName(&entry) orelse continue;
        if (io.equal(child_name, ".") or io.equal(child_name, "..")) continue;
        var buffer: [512]u8 = undefined;
        const child = join(&buffer, clean, child_name) orelse return failed(path, -36);
        result |= remove(child, true, force, info.field(0), depth + 1);
    }
    if (result != 0) return result;
    io.close(fd);
    open_directory = false;
    return failed(path, io.pathCall(.rmdir, clean, 0, 0));
}

fn removeArgs(args: io.Args) i32 {
    var recursive = false;
    var force = false;
    var start: usize = 0;
    for (args) |arg| {
        const option = std.mem.span(arg.?);
        if (option.len < 2 or option[0] != '-') break;
        start += 1;
        if (io.equal(option, "--")) break;
        for (option[1..]) |char| switch (char) {
            'f' => force = true,
            'r' => recursive = true,
            else => return -22,
        };
    }
    if (start == args.len and !force) return -22;
    var result: i32 = 0;
    for (args[start..]) |arg| result |= remove(std.mem.span(arg.?), recursive, force, null, 0);
    return result;
}

fn twoPaths(number: io.Syscall, source: []const u8, destination: []const u8) i32 {
    var target: [512]u8 = undefined;
    if (destination.len >= target.len) return -36;
    @memcpy(target[0..destination.len], destination);
    target[destination.len] = 0;
    if (number == .symlink) {
        var text: [1024]u8 = undefined;
        if (source.len >= text.len) return -36;
        @memcpy(text[0..source.len], source);
        text[source.len] = 0;
        return io.call(.symlink, @intFromPtr(&text), @intFromPtr(&target), 0);
    }
    return io.pathCall(number, source, @intFromPtr(&target), 0);
}

fn copy(source: []const u8, destination: []const u8) i32 {
    var info: Stat = .{};
    var status = info.path(source, true);
    if (status < 0) return failed(source, status);
    if (info.kind() != regular) return failed(source, -22);
    const opened = io.pathCall(.open, source, 0, 0);
    if (opened < 0) return failed(source, opened);
    const input: usize = @intCast(opened);
    defer io.close(input);
    status = info.file(input);
    if (status < 0) return failed(source, status);
    var target: Stat = .{};
    if (target.path(destination, true) == 0) {
        if (info.same(target) or target.kind() != regular) return failed(destination, -22);
    }
    const created = io.pathCall(.open, destination, 0o1101, info.mode() & 0o777);
    if (created < 0) return failed(destination, created);
    const output: usize = @intCast(created);
    defer io.close(output);
    return failed(destination, io.streamCopy(input, output));
}

fn move(source: []const u8, destination: []const u8) i32 {
    var info: Stat = .{};
    const status = info.path(source, false);
    if (status < 0) return failed(source, status);
    if (info.kind() == directory) return failed(source, -21);
    const linked = if (info.kind() == symlink) blk: {
        var target: [1024]u8 = undefined;
        const length = io.pathCall(.readlink, source, @intFromPtr(&target), target.len);
        if (length < 0) return failed(source, length);
        break :blk twoPaths(.symlink, target[0..@intCast(length)], destination);
    } else twoPaths(.link, source, destination);
    if (linked < 0) return failed(destination, linked);
    const removed = io.pathCall(.unlink, source, 0, 0);
    if (removed < 0) {
        _ = io.pathCall(.unlink, destination, 0, 0);
        return failed(source, removed);
    }
    return 0;
}

fn transfer(command: Command, args: io.Args) i32 {
    const symbolic = command == .ln and args.len != 0 and io.equal(std.mem.span(args[0].?), "-s");
    const names = args[@intFromBool(symbolic)..];
    if (names.len < 2) return -22;
    const destination = std.mem.span(names[names.len - 1].?);
    var info: Stat = .{};
    const target_is_dir = info.path(destination, true) == 0 and info.kind() == directory;
    if (names.len > 2 and !target_is_dir) return failed(destination, -20);
    var status: i32 = 0;
    for (names[0 .. names.len - 1]) |arg| {
        const source = std.mem.span(arg.?);
        const name = std.fs.path.basename(std.mem.trimEnd(u8, source, "/"));
        var buffer: [512]u8 = undefined;
        const target = if (target_is_dir) join(&buffer, destination, name) orelse return failed(destination, -36) else destination;
        status |= switch (command) {
            .cp => copy(source, target),
            .mv => move(source, target),
            .ln => failed(target, twoPaths(if (symbolic) .symlink else .link, source, target)),
            else => unreachable,
        };
    }
    return status;
}

fn ownership(command: Command, args: io.Args) i32 {
    if (args.len < 2) return -22;
    const owner = std.mem.span(args[0].?);
    const colon = std.mem.indexOfScalar(u8, owner, ':');
    const uid = if (command == .chown) std.fmt.parseInt(u16, owner[0 .. colon orelse owner.len], 10) catch return -22 else null;
    const group_text = if (command == .chgrp) owner else if (colon) |index| owner[index + 1 ..] else null;
    const gid = if (group_text) |text| std.fmt.parseInt(u8, text, 10) catch return -22 else null;
    var status: i32 = 0;
    for (args[1..]) |arg| {
        const path = std.mem.span(arg.?);
        var info: Stat = .{};
        const result = info.path(path, true);
        status |= failed(path, if (result < 0) result else io.pathCall(.chown, path, uid orelse info.field(8), gid orelse info.raw[10]));
    }
    return status;
}

fn classify(path: []const u8, info: Stat, description: *[]const u8) i32 {
    description.* = kindName(info.kind());
    if (info.kind() != regular) return 0;
    const opened = io.pathCall(.open, path, 0, 0);
    if (opened < 0) return opened;
    const fd: usize = @intCast(opened);
    defer io.close(fd);
    var buffer: [512]u8 = undefined;
    const count = io.readFull(fd, &buffer);
    if (count < 0) return count;
    const bytes = buffer[0..@intCast(count)];
    description.* = if (count == 0) "empty" else if (count >= 32 and std.mem.startsWith(u8, bytes, "\x0b\x01\x00\x00"))
        "ZMAGIC a.out executable"
    else if (count >= 20 and std.mem.startsWith(u8, bytes, "\x7fELF")) switch (bytes[4]) {
        1 => "ELF 32-bit",
        2 => "ELF 64-bit",
        else => "ELF",
    } else if (std.mem.startsWith(u8, bytes, "#!")) "interpreter script" else "text";
    if (io.equal(description.*, "text")) {
        for (bytes) |byte| if ((byte < ' ' and (byte < '\t' or byte > '\r')) or byte == 127) {
            description.* = "binary data";
            break;
        };
    }
    return 0;
}

fn describe(command: Command, path: []const u8) i32 {
    var info: Stat = .{};
    const result = info.path(path, false);
    if (result < 0) return failed(path, result);
    if (command == .file) {
        var description: []const u8 = undefined;
        const classified = classify(path, info, &description);
        if (classified < 0) return failed(path, classified);
        io.write(1, path);
        io.write(1, ": ");
        io.write(1, description);
        io.write(1, "\n");
        return 0;
    }
    var buffer: [150]u8 = undefined;
    const mode = modeText(info.mode());
    const details = std.fmt.bufPrint(&buffer, ": {s} {s} inode={d} links={d} uid={d} gid={d} size={d} mtime={d}\n", .{
        kindName(info.kind()), &mode, info.field(2), info.raw[6], info.field(8), info.field(10), info.word(16), info.word(24),
    }) catch unreachable;
    io.write(1, path);
    io.write(1, details);
    return 0;
}

fn usedBits(fd: usize, blocks: u16, bits: u32) i32 {
    var remaining = bits;
    var total: i32 = 0;
    for (0..blocks) |_| {
        var bitmap: [1024]u8 = undefined;
        if (io.readFull(fd, &bitmap) != bitmap.len) return -5;
        const count = @min(remaining, bitmap.len * 8);
        for (0..count / 8) |index| total += @popCount(bitmap[index]);
        if (count % 8 != 0) {
            const mask = (@as(u8, 1) << @as(u3, @intCast(count % 8))) - 1;
            total += @popCount(bitmap[count / 8] & mask);
        }
        remaining -= count;
    }
    return if (remaining == 0 and total > 0) total - 1 else -22;
}

fn diskUsage(path: []const u8) i32 {
    var info: Stat = .{};
    const result = info.path(path, true);
    if (result < 0) return failed(path, result);
    if (info.kind() != 0o060000) return failed(path, -22);
    const opened = io.pathCall(.open, path, 0, 0);
    if (opened < 0) return failed(path, opened);
    const fd: usize = @intCast(opened);
    defer io.close(fd);
    var super: [1024]u8 = undefined;
    if (io.call(.lseek, fd, 1024, 0) < 0 or io.readFull(fd, &super) != super.len) return failed(path, -5);
    const inodes = std.mem.readInt(u16, super[0..2], .little);
    const zones = std.mem.readInt(u16, super[2..4], .little);
    const imaps = std.mem.readInt(u16, super[4..6], .little);
    const zmaps = std.mem.readInt(u16, super[6..8], .little);
    const first = std.mem.readInt(u16, super[8..10], .little);
    if (std.mem.readInt(u16, super[16..18], .little) != 0x137f or super[10] != 0 or super[11] != 0 or
        imaps == 0 or imaps > 8 or zmaps == 0 or zmaps > 8 or first >= zones) return failed(path, -22);
    const total = zones - first;
    const used_inodes = usedBits(fd, imaps, @as(u32, inodes) + 1);
    if (used_inodes < 0) return failed(path, used_inodes);
    const used = usedBits(fd, zmaps, @as(u32, total) + 1);
    if (used < 0) return failed(path, used);
    var buffer: [96]u8 = undefined;
    const details = std.fmt.bufPrint(&buffer, "  {d}  {d}  {d}  {d}\n", .{ total, used, @as(i32, total) - used, @as(i32, inodes) - used_inodes }) catch unreachable;
    io.write(1, path);
    io.write(1, details);
    return 0;
}

pub fn run(command: Command, args: io.Args) i32 {
    switch (command) {
        .ls => return ls(args),
        .rm => return removeArgs(args),
        .cp, .mv, .ln => return transfer(command, args),
        .chown, .chgrp => return ownership(command, args),
        .df => {
            const synced = io.call(.sync, 0, 0, 0);
            if (synced < 0) return synced;
            io.write(1, "Device  1K-blocks  Used  Available  Free-inodes\n");
            if (args.len == 0) return diskUsage("/dev/ram");
        },
        else => {},
    }
    const parents = command == .mkdir and args.len != 0 and io.equal(std.mem.span(args[0].?), "-p");
    const paths = args[@intFromBool(parents)..];
    if (paths.len == 0) return -22;
    var status: i32 = 0;
    for (paths) |arg| {
        const path = std.mem.span(arg.?);
        status |= switch (command) {
            .mkdir => failed(path, mkdirPath(path, parents)),
            .rmdir => failed(path, io.pathCall(.rmdir, path, 0, 0)),
            .stat, .file => describe(command, path),
            .df => diskUsage(path),
            else => unreachable,
        };
    }
    return status;
}
