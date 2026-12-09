const std = @import("std");
const vfs = @import("vfs.zig");
const memory = @import("../mm/user_space.zig");

pub const text_offset = 1024;
const max_image_size = 48 * 1024 * 1024;
pub const max_args = 64;
pub const script_header_size = 129;
pub const Interpreter = struct { path: []const u8, name: []const u8, argument: ?[]const u8 };

pub const Program = struct {
    space: memory.Space,
    entry: u32,
    stack: u32,
};

fn checkExecutable(inode: vfs.Inode) !void {
    if (!inode.isRegular() or inode.mode & 0o111 == 0) return error.AccessDenied;
}

pub fn interpreter(fs: vfs.Minix, inode: vfs.Inode, header: *[script_header_size]u8) !?Interpreter {
    try checkExecutable(inode);
    const length = try fs.read(inode, 0, header);
    return parseInterpreter(header[0..length]);
}

fn parseInterpreter(bytes: []const u8) error{InvalidProgram}!?Interpreter {
    if (!std.mem.startsWith(u8, bytes, "#!")) return null;
    const header = std.mem.sliceTo(bytes[2..], 0);
    const newline = std.mem.indexOfScalar(u8, header, '\n') orelse return error.InvalidProgram;
    const line = std.mem.trimStart(u8, header[0..newline], " \t");
    if (line.len == 0) return error.InvalidProgram;
    const end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
    const path = line[0..end];
    const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
    return .{ .path = path, .name = name, .argument = if (end < line.len) line[end + 1 ..] else null };
}

pub fn load(fs: vfs.Minix, inode: vfs.Inode, args: []const []const u8, env: []const []const u8) !Program {
    try checkExecutable(inode);
    var header: [32]u8 = undefined;
    if (try fs.read(inode, 0, &header) != header.len) return error.InvalidProgram;
    if (word(&header, 0) & 0xffff != 0o413 or word(&header, 24) != 0 or word(&header, 28) != 0)
        return error.InvalidProgram;
    const text = word(&header, 4);
    const data = word(&header, 8);
    const bss = word(&header, 12);
    const symbols = word(&header, 16);
    const entry = word(&header, 20);
    if (entry >= text or @as(u64, text_offset) + text + data + symbols > inode.size or
        @as(u64, text) + data + bss > max_image_size) return error.InvalidProgram;
    const space = try memory.Space.create(text, text + data + bss, .{ .fs = fs, .inode = inode, .offset = text_offset, .size = text + data });
    errdefer space.destroy();
    var sp: u32 = memory.stack_top;
    var arguments: [max_args + 1]u32 = undefined;
    var environment: [max_args + 1]u32 = undefined;
    try copyStrings(space, &sp, args, &arguments);
    try copyStrings(space, &sp, env, &environment);
    sp &= ~@as(u32, 3);
    const argv_offset = 12;
    const env_offset = argv_offset + 4 * (args.len + 1);
    const table_size: u32 = @intCast(env_offset + 4 * (env.len + 1));
    sp -= table_size;
    const stack = try space.bytes(sp, table_size, true);
    putWord(stack, 0, @intCast(args.len));
    putWord(stack, 4, sp + argv_offset);
    putWord(stack, 8, sp + @as(u32, @intCast(env_offset)));
    for (arguments[0 .. args.len + 1], 0..) |address, index| putWord(stack, argv_offset + index * 4, address);
    for (environment[0 .. env.len + 1], 0..) |address, index| putWord(stack, env_offset + index * 4, address);
    return .{ .space = space, .entry = entry, .stack = sp };
}

pub fn word(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

pub fn putWord(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

fn copyStrings(space: memory.Space, sp: *u32, strings: []const []const u8, addresses: *[max_args + 1]u32) !void {
    if (strings.len > max_args) return error.ArgumentListTooLong;
    for (strings, 0..) |text, index| {
        if (text.len + 1 + 15 + 8 * (max_args + 1) > sp.* - (memory.stack_top - memory.stack_size))
            return error.ArgumentListTooLong;
        sp.* -= @intCast(text.len + 1);
        addresses[index] = sp.*;
        const target = try space.bytes(sp.*, @intCast(text.len + 1), true);
        @memcpy(target[0..text.len], text);
        target[text.len] = 0;
    }
    addresses[strings.len] = 0;
}

test "interpreter preserves the optional argument as one string" {
    try std.testing.expectEqual(null, try parseInterpreter("plain text"));
    try std.testing.expectError(error.InvalidProgram, parseInterpreter("#! \t\n"));
    try std.testing.expectError(error.InvalidProgram, parseInterpreter("#!/bin/sh"));
    const bare = (try parseInterpreter("#!/bin/sh\n")).?;
    try std.testing.expectEqualStrings("sh", bare.name);
    try std.testing.expectEqual(null, bare.argument);
    const script = (try parseInterpreter("#! \t/bin/probe  first second\nignored")).?;
    try std.testing.expectEqualStrings("/bin/probe", script.path);
    try std.testing.expectEqualStrings("probe", script.name);
    try std.testing.expectEqualStrings(" first second", script.argument.?);
}
