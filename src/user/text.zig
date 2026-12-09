const std = @import("std");
const io = @import("io.zig");
const Command = @import("commands.zig").Command;

const line_size = 511;
const stdin_args: [1]?[*:0]const u8 = .{"-"};

fn fail(path: []const u8, result: i32) i32 {
    io.report(path, result);
    return 1;
}

fn open(path: []const u8) i32 {
    return if (io.equal(path, "-")) 0 else io.pathCall(.open, path, 0, 0);
}

fn close(fd: usize) void {
    if (fd != 0) io.close(fd);
}

const Reader = struct {
    fd: usize,
    buffer: [512]u8 = undefined,
    offset: usize = 0,
    end: usize = 0,

    fn byte(self: *Reader) i32 {
        if (self.offset == self.end) {
            const count = io.read(self.fd, &self.buffer);
            if (count <= 0) return count - 1;
            self.offset = 0;
            self.end = @intCast(count);
        }
        const value = self.buffer[self.offset];
        self.offset += 1;
        return value;
    }

    fn line(self: *Reader, output: []u8) i32 {
        var length: usize = 0;
        while (true) {
            const value = self.byte();
            if (value < 0) return if (value == -1) @intCast(length) else value + 1;
            if (length == output.len) return -7;
            output[length] = @intCast(value);
            length += 1;
            if (value == '\n') return @intCast(length);
        }
    }
};

fn cat(args: io.Args) i32 {
    var result: i32 = 0;
    for (if (args.len == 0) &stdin_args else args) |arg| {
        const path = std.mem.span(arg.?);
        const opened = open(path);
        if (opened < 0) {
            result = fail(path, opened);
            continue;
        }
        const fd: usize = @intCast(opened);
        defer close(fd);
        const status = io.streamCopy(fd, 1);
        if (status < 0) result = fail(path, status);
    }
    return result;
}

fn basename(args: io.Args) i32 {
    if (args.len < 1 or args.len > 2) return -22;
    const path = std.mem.span(args[0].?);
    const clean = std.mem.trimEnd(u8, path, "/");
    var name = if (clean.len == 0 and path.len != 0) "/" else std.fs.path.basename(clean);
    if (args.len == 2) {
        const suffix = std.mem.span(args[1].?);
        if (suffix.len < name.len and std.mem.endsWith(u8, name, suffix)) name = name[0 .. name.len - suffix.len];
    }
    if (io.writeAll(1, name) < 0) return 1;
    return @intFromBool(io.writeAll(1, "\n") < 0);
}

fn cmp(args: io.Args) i32 {
    if (args.len != 2) {
        io.diagnostic("cmp", "usage: cmp file1 file2");
        return 2;
    }
    const first = std.mem.span(args[0].?);
    const second = std.mem.span(args[1].?);
    const left_fd = open(first);
    if (left_fd < 0) return 1 + fail(first, left_fd);
    defer close(@intCast(left_fd));
    const right_fd = open(second);
    if (right_fd < 0) return 1 + fail(second, right_fd);
    defer close(@intCast(right_fd));
    if (left_fd == right_fd) return 0;
    var left: Reader = .{ .fd = @intCast(left_fd) };
    var right: Reader = .{ .fd = @intCast(right_fd) };
    var offset: u32 = 1;
    while (true) : (offset +%= 1) {
        const left_byte = left.byte();
        if (left_byte < -1) return 1 + fail(first, left_byte + 1);
        const right_byte = right.byte();
        if (right_byte < -1) return 1 + fail(second, right_byte + 1);
        if (left_byte != right_byte) {
            io.write(1, first);
            io.write(1, " and ");
            io.write(1, second);
            io.write(1, " differ at byte ");
            io.number(offset);
            io.write(1, "\n");
            return 1;
        }
        if (left_byte == -1) return 0;
    }
}

fn contains(text: []const u8, needle: []const u8, fold: bool) bool {
    if (!fold) return std.mem.indexOf(u8, text, needle) != null;
    if (needle.len > text.len) return false;
    for (0..text.len - needle.len + 1) |offset| {
        if (std.ascii.eqlIgnoreCase(text[offset..][0..needle.len], needle)) return true;
    }
    return false;
}

fn grep(args: io.Args) i32 {
    var fold = false;
    var numbered = false;
    var invert = false;
    var start: usize = 0;
    for (args) |arg| {
        const option = std.mem.span(arg.?);
        if (option.len < 2 or option[0] != '-') break;
        start += 1;
        if (io.equal(option, "--")) break;
        for (option[1..]) |char| switch (char) {
            'i' => fold = true,
            'n' => numbered = true,
            'v' => invert = true,
            'F' => {},
            else => {
                io.diagnostic("grep", "usage: grep [-Finv] string [file ...]");
                return 2;
            },
        };
    }
    if (start == args.len) {
        io.diagnostic("grep", "missing pattern");
        return 2;
    }
    const pattern = std.mem.span(args[start].?);
    const paths = if (start + 1 == args.len) &stdin_args else args[start + 1 ..];
    var matched = false;
    var failed = false;
    for (paths) |arg| {
        const path = std.mem.span(arg.?);
        const opened = open(path);
        if (opened < 0) {
            io.report(path, opened);
            failed = true;
            continue;
        }
        var reader: Reader = .{ .fd = @intCast(opened) };
        defer close(reader.fd);
        var buffer: [line_size]u8 = undefined;
        var line_number: u32 = 1;
        while (true) : (line_number +%= 1) {
            const count = reader.line(&buffer);
            if (count < 0) {
                io.report(path, count);
                failed = true;
                break;
            }
            if (count == 0) break;
            const line = buffer[0..@intCast(count)];
            const content = if (line[line.len - 1] == '\n') line[0 .. line.len - 1] else line;
            if (contains(content, pattern, fold) == invert) continue;
            matched = true;
            if (paths.len > 1) {
                io.write(1, path);
                io.write(1, ":");
            }
            if (numbered) {
                io.number(line_number);
                io.write(1, ":");
            }
            if (io.writeAll(1, line) < 0) return 2;
        }
    }
    return if (failed) 2 else if (matched) 0 else 1;
}

const TailLine = struct { bytes: [line_size]u8, length: usize };

fn printEnd(reader: *Reader, lines: u32, tail: bool) i32 {
    if (lines == 0) return 0;
    if (!tail) {
        var buffer: [line_size]u8 = undefined;
        for (0..lines) |_| {
            const count = reader.line(&buffer);
            if (count <= 0) return count;
            const status = io.writeAll(1, buffer[0..@intCast(count)]);
            if (status < 0) return status;
        }
        return 0;
    }
    var ring: [100]TailLine = undefined;
    var next: usize = 0;
    var filled: usize = 0;
    while (true) {
        var buffer: [line_size]u8 = undefined;
        const count = reader.line(&buffer);
        if (count < 0) return count;
        if (count == 0) break;
        ring[next] = .{ .bytes = buffer, .length = @intCast(count) };
        next = (next + 1) % lines;
        filled = @min(filled + 1, lines);
    }
    const first = if (filled == lines) next else 0;
    for (0..filled) |index| {
        const line = &ring[(first + index) % lines];
        const status = io.writeAll(1, line.bytes[0..line.length]);
        if (status < 0) return status;
    }
    return 0;
}

fn ends(args: io.Args, tail: bool) i32 {
    var count: u32 = 10;
    var start: usize = 0;
    if (args.len != 0 and io.equal(std.mem.span(args[0].?), "-n")) {
        if (args.len < 2) return -22;
        count = std.fmt.parseInt(u32, std.mem.span(args[1].?), 10) catch return -22;
        if (tail and count > 100) return -22;
        start = 2;
    }
    const paths = if (start == args.len) &stdin_args else args[start..];
    var status: i32 = 0;
    for (paths, 0..) |arg, index| {
        const path = std.mem.span(arg.?);
        const opened = open(path);
        if (opened < 0) {
            status = fail(path, opened);
            continue;
        }
        var reader: Reader = .{ .fd = @intCast(opened) };
        defer close(reader.fd);
        if (paths.len > 1) {
            if (index != 0) io.write(1, "\n");
            io.write(1, "==> ");
            io.write(1, path);
            io.write(1, " <==\n");
        }
        const result = printEnd(&reader, count, tail);
        if (result < 0) status = fail(path, result);
    }
    return status;
}

fn countsLine(flags: u3, counts: [3]u32, name: []const u8) void {
    for (counts, 0..) |count, index| {
        if (flags & (@as(u3, 1) << @as(u2, @intCast(index))) == 0) continue;
        io.number(count);
        io.write(1, " ");
    }
    io.write(1, name);
    io.write(1, "\n");
}

fn wc(args: io.Args) i32 {
    var flags: u3 = 0;
    var start: usize = 0;
    if (args.len != 0) {
        const option = std.mem.span(args[0].?);
        if (option.len > 1 and option[0] == '-') {
            start = 1;
            for (option[1..]) |char| flags |= switch (char) {
                'l' => 1,
                'w' => 2,
                'c' => 4,
                else => return -22,
            };
        }
    }
    if (flags == 0) flags = 7;
    const paths = if (start == args.len) &stdin_args else args[start..];
    var total: [3]u32 = @splat(0);
    var status: i32 = 0;
    for (paths) |arg| {
        const path = std.mem.span(arg.?);
        const opened = open(path);
        if (opened < 0) {
            status = fail(path, opened);
            continue;
        }
        const fd: usize = @intCast(opened);
        defer close(fd);
        var counts: [3]u32 = @splat(0);
        var inside = false;
        var buffer: [512]u8 = undefined;
        while (true) {
            const result = io.read(fd, &buffer);
            if (result < 0) {
                status = fail(path, result);
                break;
            }
            if (result == 0) {
                for (&total, counts) |*value, count| value.* +%= count;
                countsLine(flags, counts, if (io.equal(path, "-")) "" else path);
                break;
            }
            counts[2] +%= @intCast(result);
            for (buffer[0..@intCast(result)]) |byte| {
                if (byte == '\n') counts[0] +%= 1;
                const space = byte == ' ' or (byte >= '\t' and byte <= '\r');
                if (!space and !inside) counts[1] +%= 1;
                inside = !space;
            }
        }
    }
    if (paths.len > 1) countsLine(flags, total, "total");
    return status;
}

fn uniq(args: io.Args) i32 {
    const show_count = args.len != 0 and io.equal(std.mem.span(args[0].?), "-c");
    const paths = args[@intFromBool(show_count)..];
    if (paths.len > 1) return -22;
    const path = if (paths.len == 0) "-" else std.mem.span(paths[0].?);
    const opened = open(path);
    if (opened < 0) return fail(path, opened);
    var reader: Reader = .{ .fd = @intCast(opened) };
    defer close(reader.fd);
    var last: [line_size]u8 = undefined;
    var length: usize = 0;
    var repeat: u32 = 0;
    while (true) {
        var buffer: [line_size]u8 = undefined;
        const count = reader.line(&buffer);
        if (count < 0) return fail(path, count);
        const line = buffer[0..@intCast(count)];
        if (repeat != 0 and !io.equal(line, last[0..length])) {
            if (show_count) {
                io.number(repeat);
                io.write(1, " ");
            }
            if (io.writeAll(1, last[0..length]) < 0) return 1;
            repeat = 0;
        }
        if (count == 0) return 0;
        @memcpy(last[0..line.len], line);
        length = line.len;
        repeat +%= 1;
    }
}

fn paste(args: io.Args) i32 {
    const paths = if (args.len == 0) &stdin_args else args;
    var readers: [16]Reader = undefined;
    if (paths.len > readers.len) return -7;
    var count: usize = 0;
    defer for (readers[0..count]) |reader| close(reader.fd);
    for (paths) |arg| {
        const path = std.mem.span(arg.?);
        const opened = open(path);
        if (opened < 0) return fail(path, opened);
        readers[count] = .{ .fd = @intCast(opened) };
        count += 1;
    }
    var stdin: Reader = .{ .fd = 0 };
    var lines: [16]TailLine = undefined;
    while (true) {
        var any = false;
        for (readers[0..count], lines[0..count], paths) |*reader, *line, arg| {
            const input = if (reader.fd == 0) &stdin else reader;
            const result = input.line(&line.bytes);
            if (result < 0) return fail(std.mem.span(arg.?), result);
            line.length = @intCast(result);
            if (line.length == 0) continue;
            any = true;
            if (line.bytes[line.length - 1] == '\n') line.length -= 1;
        }
        if (!any) return 0;
        for (lines[0..count], 0..) |*line, index| {
            if (io.writeAll(1, line.bytes[0..line.length]) < 0 or io.writeAll(1, if (index + 1 == count) "\n" else "\t") < 0) return 1;
        }
    }
}

fn dd(args: io.Args) i32 {
    var buffer: [4096]u8 = undefined;
    var source: []const u8 = "-";
    var target: ?[]const u8 = null;
    var block_size: usize = 512;
    var count: u32 = std.math.maxInt(u32);
    for (args) |arg| {
        const text = std.mem.span(arg.?);
        const split = std.mem.indexOfScalar(u8, text, '=') orelse return -22;
        const key = text[0..split];
        const value = text[split + 1 ..];
        if (io.equal(key, "if")) {
            source = value;
        } else if (io.equal(key, "of")) {
            target = value;
        } else if (io.equal(key, "bs")) {
            block_size = std.fmt.parseInt(usize, value, 10) catch return -22;
            if (block_size == 0 or block_size > buffer.len) return -22;
        } else if (io.equal(key, "count")) {
            count = std.fmt.parseInt(u32, value, 10) catch return -22;
        } else return -22;
    }
    const opened = open(source);
    if (opened < 0) return fail(source, opened);
    const input: usize = @intCast(opened);
    defer close(input);
    var output: usize = 1;
    if (target) |path| {
        var src: io.Stat = .{};
        var dst: io.Stat = .{};
        if (src.file(input) == 0 and dst.path(path, true) == 0 and src.same(dst)) {
            io.diagnostic(path, "same file");
            return 1;
        }
        const result = io.pathCall(.open, path, 0o1101, 0o666);
        if (result < 0) return fail(path, result);
        output = @intCast(result);
    }
    defer if (target != null) io.close(output);
    for (0..count) |_| {
        const size = io.read(input, buffer[0..block_size]);
        if (size < 0) return fail(source, size);
        if (size == 0) return 0;
        const result = io.writeAll(output, buffer[0..@intCast(size)]);
        if (result < 0) return fail(target orelse "stdout", result);
    }
    return 0;
}

fn more(args: io.Args) i32 {
    var settings: [36]u8 = undefined;
    if (io.call(.ioctl, 1, 0x5401, @intFromPtr(&settings)) < 0) return cat(args);
    const opened = io.pathCall(.open, "/dev/tty", 0, 0);
    if (opened < 0) return cat(args);
    const tty: usize = @intCast(opened);
    defer io.close(tty);
    var rows: usize = 0;
    var column: usize = 0;
    var status: i32 = 0;
    for (if (args.len == 0) &stdin_args else args) |arg| {
        const path = std.mem.span(arg.?);
        const file = open(path);
        if (file < 0) {
            status = fail(path, file);
            continue;
        }
        var reader: Reader = .{ .fd = @intCast(file) };
        defer close(reader.fd);
        while (true) {
            const value = reader.byte();
            if (value == -1) break;
            if (value < -1) {
                status = fail(path, value + 1);
                break;
            }
            const bytes: [1]u8 = .{@intCast(value)};
            if (io.writeAll(1, &bytes) < 0) return 1;
            column += 1;
            if (value == '\n' or column == 80) {
                rows += 1;
                column = 0;
            }
            if (rows == 23) {
                io.write(1, "--More-- (Enter/q) ");
                var response: [32]u8 = undefined;
                if (io.read(tty, &response) <= 0 or response[0] == 'q') return status;
                rows = 0;
            }
        }
    }
    return status;
}

pub fn run(command: Command, args: io.Args) i32 {
    return switch (command) {
        .cat => cat(args),
        .basename => basename(args),
        .cmp => cmp(args),
        .grep => grep(args),
        .head, .tail => ends(args, command == .tail),
        .wc => wc(args),
        .uniq => uniq(args),
        .paste => paste(args),
        .dd => dd(args),
        .more => more(args),
        else => unreachable,
    };
}
