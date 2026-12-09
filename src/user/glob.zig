const std = @import("std");
const io = @import("io.zig");
const syntax = @import("syntax.zig");

fn matches(pattern: []const u8, mask: []const bool, name: []const u8) bool {
    if (name[0] == '.' and pattern[0] != '.') return false;
    var cursor: usize = 0;
    var offset: usize = 0;
    var star: ?usize = null;
    var retry: usize = 0;
    while (offset < name.len) {
        if (cursor < pattern.len and mask[cursor] and pattern[cursor] == '*') {
            star = cursor;
            cursor += 1;
            retry = offset;
        } else if (cursor < pattern.len and (pattern[cursor] == name[offset] or (mask[cursor] and pattern[cursor] == '?'))) {
            cursor += 1;
            offset += 1;
        } else if (star) |position| {
            retry += 1;
            offset = retry;
            cursor = position + 1;
        } else return false;
    }
    while (cursor < pattern.len and mask[cursor] and pattern[cursor] == '*') cursor += 1;
    return cursor == pattern.len;
}

const Expansion = struct {
    path: [512]u8 = undefined,
    args: [syntax.max_arguments + 1]?[*:0]const u8 = undefined,
    count: usize = 0,
    output: []u8,

    fn add(self: *Expansion, arg: [*:0]const u8) i32 {
        if (self.count == syntax.max_arguments) return -7;
        self.args[self.count] = arg;
        self.count += 1;
        return 0;
    }

    fn walk(self: *Expansion, pattern: []const u8, mask: []const bool, prefix: usize) i32 {
        if (pattern.len == 0) {
            const path = self.path[0..prefix];
            var info: io.Stat = .{};
            if (info.path(path, false) < 0) return 0;
            if (prefix >= self.output.len) return -7;
            @memcpy(self.output[0..prefix], path);
            self.output[prefix] = 0;
            const status = self.add(self.output[0..prefix :0].ptr);
            self.output = self.output[prefix + 1 ..];
            return status;
        }

        const slash = std.mem.indexOfScalar(u8, pattern, '/') orelse pattern.len;
        const component = pattern[0..slash];
        const has_slash = slash < pattern.len;
        const rest = slash + @intFromBool(has_slash);
        if (std.mem.indexOfScalar(bool, mask[0..slash], true) == null) {
            if (rest >= self.path.len - prefix) return -36;
            @memcpy(self.path[prefix..][0..rest], pattern[0..rest]);
            return self.walk(pattern[rest..], mask[rest..], prefix + rest);
        }

        const directory = if (prefix == 0) "." else self.path[0..prefix];
        var info: io.Stat = .{};
        if (info.path(directory, true) < 0 or info.kind() != 0o040000) return 0;
        const fd = io.pathCall(.open, directory, 0, 0);
        if (fd < 0) return fd;
        defer io.close(@intCast(fd));
        while (true) {
            var entry: [16]u8 = undefined;
            const length = io.readFull(@intCast(fd), &entry);
            if (length <= 0) return length;
            if (length != entry.len) return -5;
            if (entry[0] == 0 and entry[1] == 0) continue;
            const name = std.mem.sliceTo(entry[2..], 0);
            if (name.len == 0 or io.equal(name, ".") or io.equal(name, "..") or !matches(component, mask[0..slash], name)) continue;
            const end = prefix + name.len;
            if (end + @intFromBool(has_slash) >= self.path.len) return -36;
            @memcpy(self.path[prefix..end], name);
            if (has_slash) self.path[end] = '/';
            const status = self.walk(pattern[rest..], mask[rest..], end + @intFromBool(has_slash));
            if (status < 0) return status;
        }
    }
};

pub fn expand(stages: []syntax.Stage, buffer: []u8) i32 {
    var expansion: Expansion = .{ .output = buffer };
    for (stages) |*stage| {
        expansion.count = 0;
        for (stage.arguments(), stage.wildcards[0..stage.argc]) |arg, mask| {
            const before = expansion.count;
            if (mask) |bits| {
                const status = expansion.walk(std.mem.span(arg.?), bits, 0);
                if (status < 0) return status;
            }
            if (expansion.count == before) {
                const status = expansion.add(arg.?);
                if (status < 0) return status;
            }
        }
        @memcpy(stage.args[0..expansion.count], expansion.args[0..expansion.count]);
        stage.argc = expansion.count;
        stage.args[stage.argc] = null;
    }
    return 0;
}

test "wildcards backtrack without matching hidden names or quoted operators" {
    try std.testing.expect(matches("a*?z", &.{ false, true, true, false }, "abcdz"));
    try std.testing.expect(!matches("*", &.{true}, ".hidden"));
    try std.testing.expect(matches(".*", &.{ false, true }, ".hidden"));
    try std.testing.expect(!matches("*?", &.{ false, true }, "abc"));
    try std.testing.expect(matches("*?", &.{ false, true }, "*x"));
}
