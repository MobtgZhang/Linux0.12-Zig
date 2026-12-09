const std = @import("std");
const vfs = @import("../fs/vfs.zig");
const serial = @import("../kernel/serial.zig");
const console = @import("../kernel/printk.zig");
const sched = @import("../kernel/sched.zig");

const Monitor = struct {
    fs: vfs.Minix,
    directory: u16 = vfs.ROOT_INO,
    path: [256]u8 = undefined,
    path_len: usize = 1,
    skip_lf: bool = false,

    fn execute(self: *Monitor, line: []const u8) void {
        var input = std.mem.tokenizeAny(u8, line, " \t");
        const command = input.next() orelse return;
        const argument = input.rest();
        if (std.mem.eql(u8, command, "help")) {
            serial.write("help  echo [text]  pwd  cd [dir]  ls [path]  cat file  clear  uptime  reboot  shutdown\r\n");
        } else if (std.mem.eql(u8, command, "echo")) {
            console.printk("{s}\r\n", .{argument});
        } else if (std.mem.eql(u8, command, "pwd")) {
            console.printk("{s}\r\n", .{self.path[0..self.path_len]});
        } else if (std.mem.eql(u8, command, "clear")) {
            serial.write("\x1b[2J\x1b[H");
        } else if (std.mem.eql(u8, command, "uptime")) {
            console.printk("{d} ticks at {d} Hz\r\n", .{ sched.ticks(), sched.HZ });
        } else if (std.mem.eql(u8, command, "shutdown")) {
            powerOff();
        } else if (std.mem.eql(u8, command, "reboot")) {
            serial.out(0xcf9, 0x06);
        } else if (std.mem.eql(u8, command, "ls") or std.mem.eql(u8, command, "cat") or std.mem.eql(u8, command, "cd")) {
            const path = if (argument.len != 0) argument else if (std.mem.eql(u8, command, "cd")) "/usr/root" else ".";
            if (argument.len == 0 and std.mem.eql(u8, command, "cat")) {
                serial.write("usage: cat file\r\n");
                return;
            }
            self.fileCommand(command, path) catch |err| console.printk("{s}: {s}\r\n", .{ command, @errorName(err) });
        } else {
            console.printk("{s}: unknown command\r\n", .{command});
        }
    }

    fn fileCommand(self: *Monitor, command: []const u8, path: []const u8) !void {
        const item = try self.fs.resolve(self.directory, path);
        if (std.mem.eql(u8, command, "ls")) {
            if (!item.isDirectory()) {
                console.printk("{s}\r\n", .{path});
                return;
            }
            var index: usize = 0;
            while (try self.fs.nextEntry(item, index)) |entry| : (index += 1) {
                const name = entry.basename();
                if (entry.number != 0 and name.len > 0 and name[0] != '.') console.printk("{s}\r\n", .{name});
            }
        } else if (std.mem.eql(u8, command, "cat")) {
            if (!item.isRegular()) return error.NotRegularFile;
            var bytes: [512]u8 = undefined;
            var offset: usize = 0;
            var previous: u8 = 0;
            while (offset < item.size) {
                const size = try self.fs.read(item, offset, &bytes);
                for (bytes[0..size]) |byte| {
                    if (byte == '\n' and previous != '\r') serial.writeByte('\r');
                    serial.writeByte(byte);
                    previous = byte;
                }
                offset += size;
            }
        } else {
            if (!item.isDirectory()) return error.NotDirectory;
            var next_path = self.path;
            var length: usize = if (path[0] == '/') 1 else self.path_len;
            var parts = std.mem.tokenizeScalar(u8, path, '/');
            while (parts.next()) |part| {
                if (std.mem.eql(u8, part, ".")) continue;
                if (std.mem.eql(u8, part, "..")) {
                    const slash = std.mem.lastIndexOfScalar(u8, next_path[0..length], '/') orelse 0;
                    length = @max(1, slash);
                    continue;
                }
                const delimiter: usize = if (length == 1) 0 else 1;
                if (length + delimiter + part.len > next_path.len) return error.PathTooLong;
                if (delimiter != 0) next_path[length] = '/';
                length += delimiter;
                @memcpy(next_path[length..][0..part.len], part);
                length += part.len;
            }
            self.path = next_path;
            self.path_len = length;
            self.directory = item.number;
        }
    }

    fn startup(self: *Monitor) void {
        const rc = self.fs.resolve(vfs.ROOT_INO, "/etc/rc") catch return;
        if (!rc.isRegular()) return;
        var bytes: [1024]u8 = undefined;
        if (rc.size > bytes.len) {
            serial.write("/etc/rc: exceeds 1024 bytes\r\n");
            return;
        }
        const size = self.fs.read(rc, 0, &bytes) catch |err| {
            console.printk("/etc/rc: {s}\r\n", .{@errorName(err)});
            return;
        };
        var lines = std.mem.tokenizeAny(u8, bytes[0..size], "\r\n");
        while (lines.next()) |line| {
            const text = std.mem.trim(u8, line, " \t");
            if (text.len != 0 and text[0] != '#') self.execute(text);
        }
    }

    fn readLine(self: *Monitor, line: []u8) []const u8 {
        var size: usize = 0;
        var excess: usize = 0;
        while (true) {
            const byte = serial.read();
            if (self.skip_lf) {
                self.skip_lf = false;
                if (byte == '\n') continue;
            }
            switch (byte) {
                '\r', '\n' => {
                    self.skip_lf = byte == '\r';
                    serial.write("\r\n");
                    if (excess != 0) {
                        serial.write("input line too long\r\n");
                        return line[0..0];
                    }
                    return line[0..size];
                },
                3 => {
                    serial.write("^C\r\n");
                    return line[0..0];
                },
                8, 127 => if (excess != 0) {
                    excess -= 1;
                } else if (size != 0) {
                    size -= 1;
                    serial.write("\x08 \x08");
                },
                ' '...'~' => if (size < line.len) {
                    line[size] = byte;
                    size += 1;
                    serial.writeByte(byte);
                } else {
                    excess +|= 1;
                },
                else => {},
            }
        }
    }
};

pub fn run(fs: vfs.Minix) noreturn {
    var monitor: Monitor = .{ .fs = fs };
    monitor.path[0] = '/';
    monitor.startup();
    monitor.fileCommand("cd", "/usr/root") catch {};
    var line: [256]u8 = undefined;
    while (true) {
        console.printk("root@linux:{s}# ", .{monitor.path[0..monitor.path_len]});
        monitor.execute(monitor.readLine(&line));
    }
}

fn powerOff() void {
    asm volatile ("outw %[value], %[port]"
        :
        : [value] "{ax}" (@as(u16, 0x2000)),
          [port] "{dx}" (@as(u16, 0x604)),
    );
}
