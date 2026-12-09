const std = @import("std");

const Entry = struct { byte: u8, end: bool = false, eof: bool = false };

pub const Input = struct {
    entries: [1024]Entry = undefined,
    start: usize = 0,
    count: usize = 0,
    ready: usize = 0,

    pub fn push(self: *Input, byte: u8, canonical: bool, end: bool, eof: bool) bool {
        if (self.count == self.entries.len or
            (canonical and !end and self.count == self.entries.len - 1)) return false;
        self.entries[(self.start + self.count) % self.entries.len] = .{ .byte = byte, .end = end, .eof = eof };
        self.count += 1;
        if (!canonical or end) self.ready = self.count;
        return true;
    }

    pub fn erase(self: *Input) ?u8 {
        if (self.count == self.ready) return null;
        self.count -= 1;
        return self.entries[(self.start + self.count) % self.entries.len].byte;
    }

    pub fn read(self: *Input, bytes: []u8, canonical: bool) usize {
        var size: usize = 0;
        while (size < bytes.len and self.ready != 0) {
            const item = self.entries[self.start];
            self.start = (self.start + 1) % self.entries.len;
            self.ready -= 1;
            self.count -= 1;
            if (!item.eof) {
                bytes[size] = item.byte;
                size += 1;
            }
            if (canonical and item.end) break;
        }
        return size;
    }

    pub fn modeChanged(self: *Input, canonical: bool) void {
        self.ready = self.count;
        if (!canonical) {
            for (0..self.count) |index| {
                const item = &self.entries[(self.start + index) % self.entries.len];
                item.end = false;
                item.eof = false;
            }
        }
    }

    pub fn readableBytes(self: *const Input) usize {
        var count: usize = 0;
        for (0..self.ready) |index| {
            if (!self.entries[(self.start + index) % self.entries.len].eof) count += 1;
        }
        return count;
    }
};

test "canonical erase and EOF preserve completed input" {
    var input: Input = .{};
    try std.testing.expect(input.push('a', true, false, false));
    try std.testing.expect(input.push('\n', true, true, false));
    try std.testing.expect(input.push('b', true, false, false));
    try std.testing.expectEqual(@as(?u8, 'b'), input.erase());
    try std.testing.expectEqual(@as(?u8, null), input.erase());
    try std.testing.expect(input.push(4, true, true, true));
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), input.readableBytes());
    try std.testing.expectEqual(@as(usize, 2), input.read(&buffer, true));
    try std.testing.expectEqualStrings("a\n", buffer[0..2]);
    try std.testing.expect(input.ready != 0);
    try std.testing.expectEqual(@as(usize, 0), input.read(&buffer, true));
    try std.testing.expectEqual(@as(usize, 0), input.ready);
}
