const std = @import("std");
const io = @import("io.zig");
const syntax = @import("syntax.zig");
const Command = @import("commands.zig").Command;

const Match = struct {
    prefix: []const u8,
    name: [14]u8 = undefined,
    common: usize = 0,
    suffix: ?u8 = null,
    multiple: bool = false,

    fn add(self: *Match, name: []const u8, suffix: u8) void {
        if (name.len > self.name.len or !std.mem.startsWith(u8, name, self.prefix)) return;
        for (name) |char| if (char < 32 or char == 127) return;
        if (self.suffix == null) {
            @memcpy(self.name[0..name.len], name);
            self.common = name.len;
            self.suffix = suffix;
            return;
        }
        if (!self.multiple and self.suffix == suffix and io.equal(self.name[0..self.common], name)) return;
        self.multiple = true;
        self.common = @min(self.common, name.len);
        for (self.name[0..self.common], name[0..self.common], 0..) |left, right, index| {
            if (left != right) {
                self.common = index;
                break;
            }
        }
    }

    fn search(self: *Match, directory: []const u8, command: bool, allow_directories: bool) void {
        const dir = if (directory.len == 0) "." else directory;
        var info: io.Stat = .{};
        if (info.path(dir, true) < 0 or info.kind() != 0o040000) return;
        const opened = io.pathCall(.open, dir, 0, 0);
        if (opened < 0) return;
        const fd: usize = @intCast(opened);
        defer io.close(fd);
        while (true) {
            var entry: [16]u8 = undefined;
            if (io.readFull(fd, &entry) != entry.len) return;
            if (entry[0] == 0 and entry[1] == 0) continue;
            const name = std.mem.sliceTo(entry[2..], 0);
            if (name.len == 0 or io.equal(name, ".") or io.equal(name, "..")) continue;
            if (name[0] == '.' and (self.prefix.len == 0 or self.prefix[0] != '.')) continue;
            if (!std.mem.startsWith(u8, name, self.prefix)) continue;
            var buffer: [512]u8 = undefined;
            const slash = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
            const path = std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ dir, slash, name }) catch continue;
            if (info.path(path, true) < 0) continue;
            if (info.kind() == 0o040000) {
                if (allow_directories) self.add(name, '/');
            } else if (!command or (info.kind() == 0o100000 and info.mode() & 0o111 != 0)) {
                self.add(name, ' ');
            }
        }
    }
};

const Token = struct { start: usize = 0, command: bool = true };

fn currentToken(line: []const u8) ?Token {
    var token: Token = .{};
    var quote: u8 = 0;
    var redirect = false;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        const char = line[index];
        if (char == '\\' and quote != '\'') {
            index += 1;
            if (index == line.len) return null;
        } else if (quote != 0) {
            if (char == quote) quote = 0;
        } else switch (char) {
            '\'', '"' => quote = char,
            '#' => if (index == token.start) return null,
            ' ', '\t', '<', '>', '&', '|', ';' => {
                if (index != token.start) {
                    if (!redirect) token.command = false;
                    redirect = false;
                }
                switch (char) {
                    '<', '>' => redirect = true,
                    '&', '|', ';' => {
                        redirect = false;
                        token.command = true;
                    },
                    else => {},
                }
                token.start = index + 1;
            },
            else => {},
        }
    }
    if (quote != 0) return null;
    token.command = token.command and !redirect;
    return token;
}

pub fn complete(line: []u8, length: usize, env: syntax.Arguments, echo: bool) usize {
    const token = currentToken(line[0..length]) orelse return 0;
    const raw = line[token.start..length];
    if (std.mem.indexOfScalar(u8, raw, '$') != null) return 0;
    var storage: [512]u8 = undefined;
    var mask: [512]bool = undefined;
    var stages: [syntax.max_stages]syntax.Stage = undefined;
    const parsed = syntax.parseMasked(raw, &stages, &storage, &mask, env, 0) catch return 0;
    const text = if (parsed.len == 0) "" else blk: {
        if (parsed.len != 1 or parsed[0].argc != 1 or parsed[0].wildcards[0] != null) return 0;
        break :blk std.mem.span(parsed[0].args[0].?);
    };
    const split = if (std.mem.lastIndexOfScalar(u8, text, '/')) |index| index + 1 else 0;
    var match: Match = .{ .prefix = text[split..] };
    if (token.command and split == 0) {
        for (std.enums.values(Command)) |command| match.add(@tagName(command), ' ');
        var path = std.mem.splitScalar(u8, syntax.variable(env, "PATH") orelse "/bin:/usr/bin", ':');
        while (path.next()) |dir| match.search(dir, true, false);
    } else {
        match.search(text[0..split], token.command, true);
    }
    var addition: [29]u8 = undefined;
    var count: usize = 0;
    if (match.common >= match.prefix.len) {
        for (match.name[match.prefix.len..match.common]) |char| {
            if (std.mem.indexOfScalar(u8, " \t<>|;&'\"\\$~*?#", char) != null) {
                addition[count] = '\\';
                count += 1;
            }
            addition[count] = char;
            count += 1;
        }
    }
    if (!match.multiple) if (match.suffix) |suffix| {
        addition[count] = suffix;
        count += 1;
    };
    if (count == 0 or count >= line.len - length) {
        if (echo) io.write(1, "\x07");
        return 0;
    }
    @memcpy(line[length..][0..count], addition[0..count]);
    if (echo) io.write(1, addition[0..count]);
    return count;
}
