const std = @import("std");

pub const Args = []const ?[*:0]const u8;

pub const Syscall = enum(u32) {
    exit = 1,
    fork = 2,
    read = 3,
    write = 4,
    open = 5,
    close = 6,
    waitpid = 7,
    link = 9,
    unlink = 10,
    execve = 11,
    chdir = 12,
    chmod = 15,
    chown = 16,
    stat = 18,
    lseek = 19,
    mount = 21,
    umount = 22,
    fstat = 28,
    utime = 30,
    sync = 36,
    mkdir = 39,
    rmdir = 40,
    dup = 41,
    pipe = 42,
    signal = 48,
    ioctl = 54,
    dup2 = 63,
    symlink = 83,
    lstat = 84,
    readlink = 85,
    reboot = 88,
};

pub fn call(operation: Syscall, first: usize, second: usize, third: usize) i32 {
    return asm volatile ("int $0x80"
        : [result] "={eax}" (-> i32),
        : [number] "{eax}" (@backingInt(operation)),
          [first] "{ebx}" (first),
          [second] "{ecx}" (second),
          [third] "{edx}" (third),
        : .{ .memory = true });
}

pub fn pathCall(operation: Syscall, path: []const u8, argument: usize, third: usize) i32 {
    var name: [512]u8 = undefined;
    if (path.len >= name.len) return -36;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |component| if (component.len > 14) return -36;
    @memcpy(name[0..path.len], path);
    name[path.len] = 0;
    return call(operation, @intFromPtr(&name), argument, third);
}

pub fn read(fd: usize, bytes: []u8) i32 {
    while (true) {
        const count = call(.read, fd, @intFromPtr(bytes.ptr), bytes.len);
        if (count != -4) return count;
    }
}

pub fn readFull(fd: usize, bytes: []u8) i32 {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = read(fd, bytes[offset..]);
        if (count < 0) return count;
        if (count == 0) break;
        offset += @intCast(count);
    }
    return @intCast(offset);
}

pub fn writeAll(fd: usize, bytes: []const u8) i32 {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = call(.write, fd, @intFromPtr(bytes.ptr + offset), bytes.len - offset);
        if (count == -4) continue;
        if (count < 0) return count;
        if (count == 0) return -5;
        offset += @intCast(count);
    }
    return 0;
}

pub fn write(fd: usize, bytes: []const u8) void {
    _ = writeAll(fd, bytes);
}

pub fn number(value: u32) void {
    var buffer: [10]u8 = undefined;
    write(1, std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
}

pub fn close(fd: usize) void {
    _ = call(.close, fd, 0, 0);
}

pub fn streamCopy(input: usize, output: usize) i32 {
    var buffer: [1024]u8 = undefined;
    while (true) {
        const count = read(input, &buffer);
        if (count <= 0) return count;
        const result = writeAll(output, buffer[0..@intCast(count)]);
        if (result < 0) return result;
    }
}

pub fn equal(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

pub fn diagnostic(command: []const u8, text: []const u8) void {
    write(2, command);
    write(2, ": ");
    write(2, text);
    write(2, "\n");
}

pub fn report(command: []const u8, result: i32) void {
    diagnostic(command, switch (result) {
        -2 => "No such file or directory",
        -5 => "Input/output error",
        -7 => "Argument list or input line too long",
        -8 => "Exec format error",
        -13 => "Permission denied",
        -16 => "Device or resource busy",
        -17 => "File exists",
        -18 => "Cross-device link",
        -19 => "No such device",
        -20 => "Not a directory",
        -21 => "Is a directory",
        -22 => "Invalid argument",
        -28 => "No space left on device",
        -30 => "Read-only filesystem",
        -36 => "File name too long",
        -39 => "Directory not empty",
        else => "Operation failed",
    });
}

pub const Stat = struct {
    raw: [32]u8 = undefined,

    pub fn field(self: Stat, offset: usize) u16 {
        return std.mem.readInt(u16, self.raw[offset..][0..2], .little);
    }

    pub fn word(self: Stat, offset: usize) u32 {
        return std.mem.readInt(u32, self.raw[offset..][0..4], .little);
    }

    pub fn same(self: Stat, other: Stat) bool {
        return self.field(2) != 0 and self.word(0) == other.word(0);
    }

    pub fn mode(self: Stat) u16 {
        return self.field(4);
    }

    pub fn kind(self: Stat) u16 {
        return self.mode() & 0o170000;
    }

    pub fn path(self: *Stat, name: []const u8, follow: bool) i32 {
        return pathCall(if (follow) .stat else .lstat, name, @intFromPtr(&self.raw), 0);
    }

    pub fn file(self: *Stat, fd: usize) i32 {
        return call(.fstat, fd, @intFromPtr(&self.raw), 0);
    }
};
