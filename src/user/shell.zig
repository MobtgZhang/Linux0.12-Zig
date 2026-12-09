const std = @import("std");
const syntax = @import("syntax.zig");
const glob = @import("glob.zig");
const completion = @import("completion.zig");
const io = @import("io.zig");
const files = @import("files.zig");
const text_tools = @import("text.zig");
const Command = @import("commands.zig").Command;
const Arguments = syntax.Arguments;
const call = io.call;
const write = io.write;
const pathCall = io.pathCall;
const equal = io.equal;
const report = io.report;

const Directory = struct {
    path: [512]u8 = .{'/'} ++ @as([511]u8, @splat(0)),
    len: usize = 1,

    fn refresh(self: *Directory) i32 {
        var probe: [512]u8 = undefined;
        var prefix: usize = 0;
        var path: [512]u8 = undefined;
        var start = path.len;
        var current: io.Stat = .{};
        const initial = current.path(".", true);
        if (initial < 0) return initial;
        while (prefix + 3 < probe.len) {
            @memcpy(probe[prefix..][0..3], "../");
            prefix += 3;
            var parent: io.Stat = .{};
            const status = parent.path(probe[0..prefix], true);
            if (status < 0) return status;
            if (parent.same(current)) {
                if (start == path.len) {
                    start -= 1;
                    path[start] = '/';
                }
                self.len = path.len - start;
                @memcpy(self.path[0..self.len], path[start..]);
                return 0;
            }
            const opened = pathCall(.open, probe[0..prefix], 0, 0);
            if (opened < 0) return opened;
            const fd: usize = @intCast(opened);
            defer io.close(fd);
            while (true) {
                var entry: [16]u8 = undefined;
                const count = io.readFull(fd, &entry);
                if (count != entry.len) return if (count < 0) count else -2;
                if (entry[0] == 0 and entry[1] == 0) continue;
                const name = std.mem.sliceTo(entry[2..], 0);
                if (equal(name, ".") or equal(name, "..")) continue;
                if (prefix + name.len >= probe.len or name.len + 1 > start) return -36;
                @memcpy(probe[prefix..][0..name.len], name);
                var candidate: io.Stat = .{};
                if (candidate.path(probe[0 .. prefix + name.len], false) == 0 and candidate.same(current)) {
                    start -= name.len + 1;
                    path[start] = '/';
                    @memcpy(path[start + 1 ..][0..name.len], name);
                    break;
                }
            }
            current = parent;
        }
        return -36;
    }

    fn change(self: *Directory, path: []const u8) i32 {
        var next = self.*;
        if (path.len != 0 and path[0] == '/') next.len = 1;
        var components = std.mem.tokenizeScalar(u8, path, '/');
        while (components.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                next.len = @max(1, std.mem.lastIndexOfScalar(u8, next.path[0..next.len], '/') orelse 0);
                continue;
            }
            const slash: usize = @intFromBool(next.len != 1);
            if (next.len + slash + part.len > next.path.len) return -36;
            if (slash != 0) next.path[next.len] = '/';
            next.len += slash;
            @memcpy(next.path[next.len..][0..part.len], part);
            next.len += part.len;
        }
        const result = pathCall(.chdir, path, 0, 0);
        if (result == 0) {
            self.* = next;
            _ = self.refresh();
        }
        return result;
    }
};

const Environment = struct {
    values: [64][256]u8 = undefined,
    entries: [65:null]?[*:0]const u8 = @splat(null),
    count: usize = 0,

    fn set(self: *Environment, name: []const u8, value: []const u8) i32 {
        if (!syntax.validName(name)) return -22;
        if (name.len + value.len + 2 > self.values[0].len) return -7;
        const slot = self.find(name) orelse blk: {
            if (self.count == self.values.len) return -7;
            self.count += 1;
            break :blk self.count - 1;
        };
        const row = &self.values[slot];
        @memcpy(row[0..name.len], name);
        row[name.len] = '=';
        @memcpy(row[name.len + 1 ..][0..value.len], value);
        const end = name.len + 1 + value.len;
        row[end] = 0;
        self.entries[slot] = row[0..end :0].ptr;
        return 0;
    }

    fn find(self: *const Environment, name: []const u8) ?usize {
        for (self.entries[0..self.count], 0..) |entry, index| {
            const pair = std.mem.span(entry.?);
            if (pair.len > name.len and pair[name.len] == '=' and equal(pair[0..name.len], name))
                return index;
        }
        return null;
    }

    fn unset(self: *Environment, name: []const u8) void {
        var slot = self.find(name) orelse return;
        while (slot + 1 < self.count) : (slot += 1) {
            const value = std.mem.span(self.entries[slot + 1].?);
            @memcpy(self.values[slot][0 .. value.len + 1], value.ptr[0 .. value.len + 1]);
            self.entries[slot] = self.values[slot][0..value.len :0].ptr;
        }
        self.count -= 1;
        self.entries[self.count] = null;
    }

    fn get(self: *const Environment, name: []const u8) ?[]const u8 {
        return syntax.variable(&self.entries, name);
    }
};

fn runCommand(command: []const u8, args: usize, env: Arguments) i32 {
    const environment = @intFromPtr(env);
    if (std.mem.indexOfScalar(u8, command, '/') != null) return pathCall(.execve, command, args, environment);
    const path = syntax.variable(env, "PATH") orelse "/bin:/usr/bin";
    var directories = std.mem.splitScalar(u8, path, ':');
    var failure: i32 = -2;
    while (directories.next()) |directory| {
        var binary: [256]u8 = undefined;
        const prefix = directory.len + @intFromBool(directory.len != 0);
        if (prefix + command.len >= binary.len) continue;
        @memcpy(binary[0..directory.len], directory);
        if (prefix != 0) binary[directory.len] = '/';
        @memcpy(binary[prefix..][0..command.len], command);
        const result = pathCall(.execve, binary[0 .. prefix + command.len], args, environment);
        if (result != -2 and result != -20 and result != -36) failure = result;
    }
    return failure;
}

const Builtin = Command;

const terminal_options = [_]struct { name: []const u8, mask: u8 }{
    .{ .name = "isig", .mask = 1 },
    .{ .name = "icanon", .mask = 2 },
    .{ .name = "echo", .mask = 8 },
};

fn stty(args: []const ?[*:0]const u8) i32 {
    var settings: [36]u8 = undefined;
    const result = call(.ioctl, 0, 0x5401, @intFromPtr(&settings));
    if (result < 0) return result;
    if (args.len == 0 or (args.len == 1 and equal(std.mem.span(args[0].?), "-a"))) {
        for (terminal_options, 0..) |option, index| {
            if (index != 0) write(1, " ");
            if (settings[12] & option.mask == 0) write(1, "-");
            write(1, option.name);
        }
        write(1, "\n");
        return 0;
    }
    for (args) |arg| {
        const text = std.mem.span(arg.?);
        const disable = text.len != 0 and text[0] == '-';
        const name = text[@intFromBool(disable)..];
        for (terminal_options) |option| {
            if (!equal(option.name, name)) continue;
            if (disable) settings[12] &= ~option.mask else settings[12] |= option.mask;
            break;
        } else return -22;
    }
    return call(.ioctl, 0, 0x5402, @intFromPtr(&settings));
}

fn fileTool(command: Builtin, args: []const ?[*:0]const u8) i32 {
    const mode = if (command == .chmod) blk: {
        if (args.len < 2) return -22;
        const value = std.fmt.parseInt(u16, std.mem.span(args[0].?), 8) catch return -22;
        if (value > 0o7777) return -22;
        break :blk value;
    } else 0;
    const paths = args[@intFromBool(command == .chmod)..];
    if (paths.len == 0) return -22;
    var failed = false;
    for (paths) |arg| {
        const ptr = @intFromPtr(arg.?);
        const result: i32 = switch (command) {
            .touch => blk: {
                const updated = call(.utime, ptr, 0, 0);
                if (updated != -2) break :blk updated;
                const fd = call(.open, ptr, 0o101, 0o666);
                if (fd < 0) break :blk fd;
                break :blk call(.close, @intCast(fd), 0, 0);
            },
            .chmod => call(.chmod, ptr, mode, 0),
            .readlink => blk: {
                var target: [1024]u8 = undefined;
                const count = call(.readlink, ptr, @intFromPtr(&target), target.len);
                if (count < 0) break :blk count;
                write(1, target[0..@intCast(count)]);
                write(1, "\n");
                break :blk 0;
            },
            else => unreachable,
        };
        if (result < 0) {
            report(std.mem.span(arg.?), result);
            failed = true;
        }
    }
    return @intFromBool(failed);
}

fn builtin(command: Builtin, dir: *Directory, stage: *const syntax.Stage, env: *Environment, previous: u8, quit: *bool) i32 {
    const args = stage.arguments()[1..];
    const first = if (args.len != 0) std.mem.span(args[0].?) else "";
    return switch (command) {
        .help => blk: {
            const help = "help echo pwd cd ls cat mkdir rm rmdir touch cp mv ln readlink\nchmod chown chgrp stat file df mount umount sync reboot shutdown\nenv export unset clear stty basename cmp grep head tail wc uniq paste dd more true false exit\n";
            write(1, help);
            break :blk 0;
        },
        .echo => blk: {
            const no_newline = equal(first, "-n");
            for (args[@intFromBool(no_newline)..], 0..) |arg, index| {
                if (index != 0) write(1, " ");
                write(1, std.mem.span(arg.?));
            }
            if (!no_newline) write(1, "\n");
            break :blk 0;
        },
        .pwd => blk: {
            write(1, dir.path[0..dir.len]);
            write(1, "\n");
            break :blk 0;
        },
        .cd => blk: {
            if (args.len > 1) break :blk -22;
            const back = equal(first, "-");
            const name = if (back) env.get("OLDPWD") orelse break :blk -2 else if (args.len == 0) env.get("HOME") orelse break :blk -2 else first;
            const old = dir.*;
            const result = dir.change(name);
            if (result < 0) break :blk result;
            _ = env.set("OLDPWD", old.path[0..old.len]);
            _ = env.set("PWD", dir.path[0..dir.len]);
            if (back) {
                write(1, dir.path[0..dir.len]);
                write(1, "\n");
            }
            break :blk 0;
        },
        .ls, .mkdir, .rm, .rmdir, .cp, .mv, .ln, .chown, .chgrp, .stat, .file, .df => files.run(command, args),
        .cat, .basename, .cmp, .grep, .head, .tail, .wc, .uniq, .paste, .dd, .more => text_tools.run(command, args),
        .mount => blk: {
            const read_only = equal(first, "-r");
            const offset: usize = @intFromBool(read_only);
            if (args.len != 2 + offset) break :blk -22;
            break :blk call(.mount, @intFromPtr(args[offset].?), @intFromPtr(args[offset + 1].?), offset);
        },
        .umount => if (args.len == 1) pathCall(.umount, first, 0, 0) else -22,
        .sync => call(.sync, 0, 0, 0),
        .reboot => call(.reboot, 0xfee1dead, 0x28121969, 0x01234567),
        .shutdown => call(.reboot, 0xfee1dead, 0x28121969, 0x4321fedc),
        .exit => blk: {
            if (args.len > 1) break :blk -22;
            const status: u8 = if (args.len == 0) previous else status: {
                const code = std.fmt.parseInt(i32, first, 10) catch break :blk -22;
                break :status @truncate(@as(u32, @bitCast(code)));
            };
            quit.* = true;
            break :blk status;
        },
        .env, .@"export", .unset => blk: {
            if (command == .env or (command == .@"export" and args.len == 0)) {
                for (env.entries[0..env.count]) |entry| {
                    write(1, std.mem.span(entry.?));
                    write(1, "\n");
                }
                break :blk 0;
            }
            for (args) |arg| {
                const text = std.mem.span(arg.?);
                const end = std.mem.indexOfScalar(u8, text, '=') orelse text.len;
                if (command == .@"export" and end < text.len) {
                    const result = env.set(text[0..end], text[end + 1 ..]);
                    if (result < 0) break :blk result;
                } else {
                    if (!syntax.validName(text)) break :blk -22;
                    if (command == .unset) env.unset(text);
                }
            }
            break :blk 0;
        },
        .clear => blk: {
            write(1, "\x1b[2J\x1b[H");
            break :blk 0;
        },
        .true => 0,
        .false => 1,
        .stty => stty(args),
        .touch, .readlink, .chmod => fileTool(command, args),
    };
}

fn redirect(path: [*:0]const u8, target: usize, flags: usize) i32 {
    const result = call(.open, @intFromPtr(path), flags, 0o666);
    if (result < 0) return result;
    const fd: usize = @intCast(result);
    if (fd == target) return 0;
    defer _ = call(.close, fd, 0, 0);
    return call(.dup2, fd, target, 0);
}

fn redirectStage(stage: *const syntax.Stage) bool {
    if (stage.input) |path| {
        const result = redirect(path, 0, 0);
        if (result < 0) {
            report(std.mem.span(path), result);
            return false;
        }
    }
    if (stage.output) |path| {
        const result = redirect(path, 1, if (stage.append) 0o2101 else 0o1101);
        if (result < 0) {
            report(std.mem.span(path), result);
            return false;
        }
    }
    return true;
}

fn restore(fd: usize, backup: i32) void {
    if (backup < 0) return;
    _ = call(.dup2, @intCast(backup), fd, 0);
    _ = call(.close, @intCast(backup), 0, 0);
}

fn runBuiltin(command: Builtin, dir: *Directory, stage: *const syntax.Stage, env: *Environment, previous: u8, quit: *bool) u8 {
    const result = builtin(command, dir, stage, env, previous, quit);
    if (result < 0) {
        report(@tagName(command), result);
        return 1;
    }
    return @intCast(result);
}

fn builtinInShell(command: Builtin, dir: *Directory, stage: *const syntax.Stage, env: *Environment, previous: u8, quit: *bool) u8 {
    var backups = [_]i32{ -1, -1 };
    defer for (backups, 0..) |backup, fd| restore(fd, backup);
    for ([_]bool{ stage.input != null, stage.output != null }, 0..) |needed, fd| {
        if (!needed) continue;
        backups[fd] = call(.dup, fd, 0, 0);
        if (backups[fd] < 0) {
            report("dup", backups[fd]);
            return 1;
        }
    }
    if (!redirectStage(stage)) return 1;
    return runBuiltin(command, dir, stage, env, previous, quit);
}

fn waitFor(pid: usize) u8 {
    var status: u32 = 0;
    while (true) {
        const result = call(.waitpid, pid, @intFromPtr(&status), 0);
        if (result == -4) continue;
        if (result < 0) {
            report("waitpid", result);
            return 1;
        }
        const signal = status & 127;
        return @truncate(if (signal != 0) 128 + signal else status >> 8);
    }
}

fn closePipe(fd: ?usize) void {
    if (fd) |opened| _ = call(.close, opened, 0, 0);
}

fn connect(fd: ?usize, target: usize) void {
    if (fd) |opened| {
        const result = call(.dup2, opened, target, 0);
        if (result < 0) {
            report("dup2", result);
            finish(1);
        }
        if (opened != target) closePipe(opened);
    }
}

fn runPipeline(dir: *Directory, stages: []const syntax.Stage, env: *Environment, previous: u8) u8 {
    var input: ?usize = null;
    var pids: [syntax.max_stages]usize = undefined;
    var count: usize = 0;
    for (stages, 0..) |*stage, index| {
        var next_input: ?usize = null;
        var output: ?usize = null;
        if (index + 1 != stages.len) {
            var ends: [2]u32 = undefined;
            const result = call(.pipe, @intFromPtr(&ends), 0, 0);
            if (result < 0) {
                report("pipe", result);
                break;
            }
            next_input = ends[0];
            output = ends[1];
        }
        const pid = call(.fork, 0, 0, 0);
        if (pid == 0) {
            closePipe(next_input);
            connect(input, 0);
            connect(output, 1);
            if (!redirectStage(stage)) finish(1);
            const command = std.mem.span(stage.args[0].?);
            if (std.meta.stringToEnum(Builtin, command)) |name| {
                var quit = false;
                finish(runBuiltin(name, dir, stage, env, previous, &quit));
            }
            const result = runCommand(command, @intFromPtr(&stage.args), &env.entries);
            report(command, result);
            finish(if (result == -2 or result == -20) 127 else 126);
        }
        closePipe(input);
        closePipe(output);
        input = next_input;
        if (pid < 0) {
            report("fork", pid);
            break;
        }
        pids[count] = @intCast(pid);
        count += 1;
    }
    closePipe(input);
    var status: u8 = 1;
    for (pids[0..count]) |pid| status = waitFor(pid);
    return if (count == stages.len) status else 1;
}

fn execute(dir: *Directory, line: []const u8, env: *Environment, previous: u8, quit: *bool) u8 {
    var rest = line;
    var condition: syntax.Job.Operator = .always;
    var status = previous;
    while (true) {
        const job = syntax.split(rest) catch {
            report("sh", -22);
            return 2;
        };
        const empty = std.mem.trim(u8, job.text, " \t").len == 0;
        if (empty and (job.operator != .end or condition == .success or condition == .failure)) {
            report("sh", -22);
            return 2;
        }
        if (!empty and (condition == .always or (condition == .success and status == 0) or (condition == .failure and status != 0))) {
            var storage: [1024]u8 = undefined;
            var mask: [storage.len]bool = undefined;
            var stages: [syntax.max_stages]syntax.Stage = undefined;
            const parsed = syntax.parseMasked(job.text, &stages, &storage, &mask, &env.entries, status) catch |err| {
                report("sh", if (err == error.InvalidSyntax) -22 else -7);
                return 2;
            };
            var expanded: [1024]u8 = undefined;
            const result = glob.expand(parsed, &expanded);
            if (result < 0) {
                report("sh wildcard", result);
                return 2;
            }
            const command = std.mem.span(parsed[0].args[0].?);
            const name = if (parsed.len == 1) std.meta.stringToEnum(Builtin, command) else null;
            status = if (name) |id| builtinInShell(id, dir, &parsed[0], env, status, quit) else runPipeline(dir, parsed, env, status);
        }
        if (quit.* or job.operator == .end) return status;
        rest = job.next;
        condition = job.operator;
    }
}

fn finish(status: u8) noreturn {
    _ = call(.exit, status, 0, 0);
    unreachable;
}

export fn shellMain(argc: usize, argv: Arguments, inherited: Arguments) callconv(.c) noreturn {
    var env: Environment = .{};
    var index: usize = 0;
    while (inherited[index]) |entry| : (index += 1) {
        const pair = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const result = env.set(pair[0..eq], pair[eq + 1 ..]);
        if (result < 0) {
            report("environment", result);
            finish(1);
        }
    }
    var quit = false;
    var directory: Directory = .{};
    if (env.get("PWD")) |path| {
        if (path.len != 0 and path[0] == '/' and path.len <= directory.path.len) {
            @memcpy(directory.path[0..path.len], path);
            directory.len = path.len;
        }
    }
    if (argc != 0 and argv[0].?[0] == '-') {
        if (env.get("HOME")) |home| _ = directory.change(home);
    } else _ = directory.refresh();
    _ = env.set("PWD", directory.path[0..directory.len]);
    if (argc != 0 and argv[0].?[0] != '-') {
        const program = std.fs.path.basename(std.mem.span(argv[0].?));
        if (std.meta.stringToEnum(Command, program)) |tool| if (tool.install()) {
            var stage: syntax.Stage = .{};
            if (argc > syntax.max_arguments) {
                report(program, -7);
                finish(1);
            }
            @memcpy(stage.args[0..argc], argv[0..argc]);
            stage.argc = argc;
            finish(runBuiltin(tool, &directory, &stage, &env, 0, &quit));
        };
    }
    if (argc == 3 and std.mem.eql(u8, std.mem.span(argv[1].?), "-c")) {
        finish(execute(&directory, std.mem.span(argv[2].?), &env, 0, &quit));
    }
    if (argc > 1) {
        const script = std.mem.span(argv[1].?);
        const result = redirect(argv[1].?, 0, 0);
        if (result < 0) {
            report(script, result);
            finish(1);
        }
    }
    var termios: [36]u8 = undefined;
    const interactive = argc <= 1 and call(.ioctl, 0, 0x5401, @intFromPtr(&termios)) == 0;
    if (interactive) _ = call(.signal, 2, 1, 0);
    var line: [512]u8 = undefined;
    var status: u8 = 0;
    while (true) {
        if (interactive) {
            _ = call(.ioctl, 0, 0x5401, @intFromPtr(&termios));
            var editing = termios;
            editing[12] &= ~@as(u8, 0o13);
            editing[22] = 0;
            editing[23] = 1;
            _ = call(.ioctl, 0, 0x5402, @intFromPtr(&editing));
            write(1, env.get("USER") orelse "root");
            write(1, "@");
            write(1, env.get("HOSTNAME") orelse "linux");
            write(1, ":");
            const cwd = directory.path[0..directory.len];
            write(1, if (equal(env.get("HOME") orelse "", cwd)) "~" else cwd);
            write(1, "# ");
        }
        const echo = interactive and termios[12] & 8 != 0;
        var length: usize = 0;
        var excess: usize = 0;
        while (true) {
            var byte: u8 = undefined;
            const count = call(.read, 0, @intFromPtr(&byte), 1);
            if (count == -4) continue;
            if (count <= 0) {
                if (interactive) _ = call(.ioctl, 0, 0x5402, @intFromPtr(&termios));
                if (count < 0) {
                    report("read", count);
                    finish(1);
                }
                if (length != 0 and excess == 0) status = execute(&directory, line[0..length], &env, status, &quit);
                finish(if (excess == 0) status else 2);
            }
            switch (byte) {
                '\r', '\n' => {
                    if (echo or (interactive and termios[12] & 0o100 != 0)) write(1, "\n");
                    if (interactive) _ = call(.ioctl, 0, 0x5402, @intFromPtr(&termios));
                    if (excess == 0) {
                        status = execute(&directory, line[0..length], &env, status, &quit);
                        if (quit) finish(status);
                    } else {
                        write(2, "input line too long\n");
                        status = 2;
                    }
                    break;
                },
                3, 4 => if (interactive) {
                    if (byte == 4 and length != 0) continue;
                    _ = call(.ioctl, 0, 0x5402, @intFromPtr(&termios));
                    if (byte == 4) finish(status);
                    if (echo) write(1, "^C\n");
                    status = 130;
                    break;
                },
                21 => if (interactive) {
                    if (echo) for (0..length) |_| write(1, "\x08 \x08");
                    length = 0;
                    excess = 0;
                },
                8, 127 => if (excess != 0) {
                    excess -= 1;
                } else if (length != 0) {
                    length -= 1;
                    if (echo) write(1, "\x08 \x08");
                },
                '\t' => if (interactive) {
                    if (excess == 0) length += completion.complete(&line, length, &env.entries, echo);
                } else if (length < line.len) {
                    line[length] = byte;
                    length += 1;
                } else {
                    excess +|= 1;
                },
                ' '...'~', 128...255 => if (length < line.len) {
                    line[length] = byte;
                    length += 1;
                    if (echo) write(1, &.{byte});
                } else {
                    excess +|= 1;
                },
                else => {},
            }
        }
    }
}

export fn _start() linksection(".text.start") callconv(.naked) void {
    asm volatile (
        \\mov %%esp, %%eax
        \\and $-16, %%esp
        \\sub $4, %%esp
        \\push 8(%%eax)
        \\push 4(%%eax)
        \\push (%%eax)
        \\call shellMain
    );
}
