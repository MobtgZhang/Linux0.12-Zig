const std = @import("std");

pub const Arguments = [*:null]const ?[*:0]const u8;
pub const max_stages = 8;
pub const max_arguments = 32;
pub const Error = error{ InvalidSyntax, LineTooLong, TooManyArguments };

pub const Stage = struct {
    args: [max_arguments + 1]?[*:0]const u8 = undefined,
    wildcards: [max_arguments]?[]const bool = @splat(null),
    argc: usize = 0,
    input: ?[*:0]const u8 = null,
    output: ?[*:0]const u8 = null,
    append: bool = false,

    pub fn arguments(self: *const Stage) []const ?[*:0]const u8 {
        return self.args[0..self.argc];
    }
};

pub const Job = struct {
    pub const Operator = enum { end, always, success, failure };

    text: []const u8,
    next: []const u8 = "",
    operator: Operator = .end,
};

fn blank(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn separator(byte: u8) bool {
    return blank(byte) or byte == '|' or byte == '<' or byte == '>';
}

pub fn split(line: []const u8) Error!Job {
    var index: usize = 0;
    var quote: u8 = 0;
    var token_start = true;
    while (index < line.len) : (index += 1) {
        const byte = line[index];
        if (byte == '\\' and quote != '\'') {
            index += 1;
        } else if (quote != 0) {
            if (byte == quote) quote = 0;
        } else switch (byte) {
            '"', '\'' => quote = byte,
            '#' => if (token_start) return .{ .text = line[0..index] },
            ';' => return .{ .text = line[0..index], .next = line[index + 1 ..], .operator = .always },
            '&', '|' => {
                if (index + 1 < line.len and line[index + 1] == byte)
                    return .{ .text = line[0..index], .next = line[index + 2 ..], .operator = if (byte == '&') .success else .failure };
                if (byte == '&') return error.InvalidSyntax;
            },
            else => {},
        }
        token_start = quote == 0 and byte != '\\' and separator(byte);
    }
    return .{ .text = line };
}

pub fn variable(env: Arguments, name: []const u8) ?[]const u8 {
    var index: usize = 0;
    while (env[index]) |entry| : (index += 1) {
        const pair = std.mem.span(entry);
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, name, pair[0..equals])) return pair[equals + 1 ..];
    }
    return null;
}

fn nameStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn nameEnd(text: []const u8) usize {
    if (text.len == 0 or !nameStart(text[0])) return 0;
    var end: usize = 1;
    while (end < text.len and (nameStart(text[end]) or std.ascii.isDigit(text[end]))) : (end += 1) {}
    return end;
}

pub fn validName(name: []const u8) bool {
    return name.len != 0 and nameEnd(name) == name.len;
}

fn append(dest: *[]u8, bytes: []const u8) Error!void {
    if (bytes.len > dest.len) return error.LineTooLong;
    @memcpy(dest.*[0..bytes.len], bytes);
    dest.* = dest.*[bytes.len..];
}

fn expand(line: *[]const u8, dest: *[]u8, env: Arguments, status: []const u8) Error!void {
    if (line.len != 0 and line.*[0] == '?') {
        try append(dest, status);
        line.* = line.*[1..];
    } else if (line.len != 0 and line.*[0] == '{') {
        const end = std.mem.indexOfScalar(u8, line.*, '}') orelse return error.InvalidSyntax;
        const name = line.*[1..end];
        if (!validName(name)) return error.InvalidSyntax;
        try append(dest, variable(env, name) orelse "");
        line.* = line.*[end + 1 ..];
    } else {
        const end = nameEnd(line.*);
        if (end == 0) return append(dest, "$");
        try append(dest, variable(env, line.*[0..end]) orelse "");
        line.* = line.*[end..];
    }
}

fn word(line: *[]const u8, dest: *[]u8, mask: ?[]bool, env: Arguments, status: []const u8) Error![*:0]const u8 {
    const start = dest.*;
    var quote: u8 = 0;
    if (line.*[0] == '~' and (line.len == 1 or line.*[1] == '/' or separator(line.*[1]))) {
        try append(dest, variable(env, "HOME") orelse "~");
        line.* = line.*[1..];
    }
    while (line.len != 0) {
        const byte = line.*[0];
        if (quote == 0 and separator(byte)) break;
        line.* = line.*[1..];
        if (quote != 0 and byte == quote) {
            quote = 0;
        } else if (quote == 0 and (byte == '\'' or byte == '"')) {
            quote = byte;
        } else if (byte == '\\' and quote != '\'') {
            if (line.len == 0) return error.InvalidSyntax;
            try append(dest, line.*[0..1]);
            line.* = line.*[1..];
        } else if (byte == '$' and quote != '\'') {
            try expand(line, dest, env, status);
        } else {
            const offset = start.len - dest.len;
            try append(dest, &.{byte});
            if (mask) |bits| bits[offset] = quote == 0 and (byte == '*' or byte == '?');
        }
    }
    if (quote != 0) return error.InvalidSyntax;
    const len = start.len - dest.len;
    try append(dest, &.{0});
    return start[0..len :0].ptr;
}

pub fn parse(text: []const u8, stages: *[max_stages]Stage, buffer: []u8, env: Arguments, previous: u8) Error![]Stage {
    return parseMasked(text, stages, buffer, null, env, previous);
}

pub fn parseMasked(text: []const u8, stages: *[max_stages]Stage, buffer: []u8, mask: ?[]bool, env: Arguments, previous: u8) Error![]Stage {
    if (mask) |bits| @memset(bits[0..buffer.len], false);
    var digits: [3]u8 = undefined;
    const status = std.fmt.bufPrint(&digits, "{d}", .{previous}) catch unreachable;
    var line = text;
    var dest = buffer;
    var count: usize = 1;
    stages[0] = .{};
    while (true) {
        line = std.mem.trimStart(u8, line, " \t");
        if (line.len == 0) break;
        const stage = &stages[count - 1];
        const operation = line[0];
        if (operation == '|') {
            if (stage.argc == 0 or count == stages.len) return error.InvalidSyntax;
            stage.args[stage.argc] = null;
            stages[count] = .{};
            count += 1;
            line = line[1..];
            continue;
        }
        if (operation == '<' or operation == '>') {
            const target = if (operation == '<') &stage.input else &stage.output;
            if (target.* != null) return error.InvalidSyntax;
            line = line[1..];
            if (operation == '>' and line.len != 0 and line[0] == '>') {
                stage.append = true;
                line = line[1..];
            }
            line = std.mem.trimStart(u8, line, " \t");
            if (line.len == 0 or separator(line[0])) return error.InvalidSyntax;
            target.* = try word(&line, &dest, null, env, status);
            continue;
        }
        if (stage.argc == max_arguments) return error.TooManyArguments;
        const bits = if (mask) |storage| storage[buffer.len - dest.len ..] else null;
        const start = dest.len;
        stage.args[stage.argc] = try word(&line, &dest, bits, env, status);
        if (bits) |storage| {
            const used = storage[0 .. start - dest.len - 1];
            if (std.mem.indexOfScalar(bool, used, true) != null) stage.wildcards[stage.argc] = used;
        }
        stage.argc += 1;
    }
    const last = &stages[count - 1];
    if (last.argc == 0) {
        if (count != 1 or last.input != null or last.output != null) return error.InvalidSyntax;
        return stages[0..0];
    }
    last.args[last.argc] = null;
    return stages[0..count];
}

test "quoted separators, empty arguments, expansion and redirection" {
    const env = [_:null]?[*:0]const u8{ "HOME=/usr/root", "WORD=a b" };
    const job = try split("echo 'a|b' \"${WORD}\" '' \\| $? | cat >> ~/out && echo ok");
    try std.testing.expectEqual(.success, job.operator);
    try std.testing.expectEqualStrings(" echo ok", job.next);
    var stages: [max_stages]Stage = undefined;
    var bytes: [512]u8 = undefined;
    const parsed = try parse(job.text, &stages, &bytes, &env, 127);
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    const expected_args = [_][]const u8{ "echo", "a|b", "a b", "", "|", "127" };
    try std.testing.expectEqual(expected_args.len, parsed[0].argc);
    for (parsed[0].arguments(), expected_args) |arg, expected| {
        try std.testing.expectEqualStrings(expected, std.mem.span(arg.?));
    }
    try std.testing.expectEqualStrings("/usr/root/out", std.mem.span(parsed[1].output.?));
    try std.testing.expect(parsed[1].append);
    try std.testing.expectError(error.InvalidSyntax, parse("echo x |", &stages, &bytes, &env, 0));
    try std.testing.expectError(error.InvalidSyntax, parse("echo x > <", &stages, &bytes, &env, 0));
}
