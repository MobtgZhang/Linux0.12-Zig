const std = @import("std");
const aout = @import("../fs/aout.zig");
const vfs = @import("../fs/vfs.zig");
const paths = @import("../fs/namespace.zig");
const Namespace = paths.Namespace;
const memory = @import("../mm/user_space.zig");
const BootInfo = @import("../boot_info.zig").BootInfo;
const cpu = @import("user_cpu.zig");
const serial = @import("serial.zig");
const terminal = @import("terminal.zig");
const sched = @import("sched.zig");
const console = @import("printk.zig");
const panic = @import("panic.zig");
const ata = @import("ata.zig");

const Error = error{
    BadDescriptor,
    TooManyFiles,
    NoProcess,
    NoChild,
    WouldBlock,
    Unsupported,
    InvalidArgument,
    NotTerminal,
    AccessDenied,
    PermissionDenied,
    ArgumentListTooLong,
    BrokenPipe,
    NoDevice,
    ExecutableBusy,
    Interrupted,
    NoSuchProcess,
    TryAgain,
} || vfs.Error || memory.Error || ata.Error;
const Descriptor = u8;
const process_limit = 63;
const file_limit = 64;
const default_priority = 15;
const OpenFlags = struct {
    const create = 0o100;
    const exclusive = 0o200;
    const no_controlling_terminal = 0o400;
    const truncate = 0o1000;
    const append = 0o2000;
    const nonblock = 0o4000;
    const settable = append | nonblock;
};
const File = struct {
    const Kind = union(enum) { terminal, null_device, inode: vfs.Node, block: vfs.Volume, pipe_reader: usize, pipe_writer: usize };
    kind: Kind,
    device_node: ?vfs.Node = null,
    offset: u32 = 0,
    access: u2 = 0,
    flags: u32 = 0,
    refs: usize = 0,

    fn node(self: File) ?vfs.Node {
        return if (self.kind == .inode) self.kind.inode else self.device_node;
    }
};
const Pipe = struct {
    data: [4096]u8 = undefined,
    start: usize = 0,
    size: usize = 0,
    readers: bool = false,
    writers: bool = false,
};
const State = enum { free, running, blocked, stopped, zombie };
const Signal = struct {
    const hangup = 1;
    const interrupt = 2;
    const quit = 3;
    const kill = 9;
    const segv = 11;
    const pipe = 13;
    const alarm = 14;
    const child = 17;
    const cont = 18;
    const stop = 19;
    const tty_stop = 20;
    const tty_input = 21;
    const tty_output = 22;
    const interrupt_syscall = 0x20000000;
    const no_mask = 0x40000000;
    const one_shot = 0x80000000;
    const unmaskable = bit(@This().kill) | bit(stop);

    fn bit(number: u32) u32 {
        return @as(u32, 1) << @as(u5, @intCast(number - 1));
    }
};
const Action = struct { handler: u32 = 0, mask: u32 = 0, flags: u32 = 0, restorer: u32 = 0 };
const ResourceLimit = struct { soft: u32 = 0x7fffffff, hard: u32 = 0x7fffffff };
const Accounting = struct {
    user: u32 = 0,
    system: u32 = 0,
    child_user: u32 = 0,
    child_system: u32 = 0,

    fn reap(self: *Accounting, child: Accounting) void {
        self.child_user +%= child.user +% child.child_user;
        self.child_system +%= child.system +% child.child_system;
    }
};

const Ids = struct {
    real: u16 = 0,
    effective: u16 = 0,
    saved: u16 = 0,

    fn set(self: *Ids, value: u32, privileged: bool) Error!u32 {
        if (privileged) {
            const id: u16 = @truncate(value);
            self.* = .{ .real = id, .effective = id, .saved = id };
        } else if (value == self.real or value == self.saved) {
            self.effective = @intCast(value);
        } else return error.PermissionDenied;
        return 0;
    }

    fn setPair(self: *Ids, real: i32, effective: i32, privileged: bool, is_user: bool) Error!u32 {
        const previous = self.real;
        if (real > 0) {
            if (!privileged and real != self.real and (!is_user or real != self.effective)) return error.PermissionDenied;
            self.real = @truncate(@as(u32, @intCast(real)));
        }
        if (effective > 0) {
            const allowed_real = if (is_user) previous else self.real;
            if (!privileged and effective != allowed_real and effective != self.effective) {
                if (is_user) self.real = previous;
                return error.PermissionDenied;
            }
            self.effective = @truncate(@as(u32, @intCast(effective)));
            self.saved = self.effective;
        }
        return 0;
    }
};

const Process = struct {
    state: State = .free,
    pid: u32 = 0,
    parent: u32 = 0,
    status: u32 = 0,
    cwd: vfs.Node = .{},
    root_dir: vfs.Node = .{},
    user_id: Ids = .{},
    group_id: Ids = .{},
    groups: [32]u16 = undefined,
    group_count: u6 = 0,
    context: cpu.Context = undefined,
    space: memory.Space = undefined,
    fpu: cpu.Fpu align(16) = undefined,
    fds: [20]?Descriptor = @splat(null),
    close_on_exec: u32 = 0,
    group: u32 = 0,
    session: u32 = 0,
    controlling_terminal: bool = false,
    signals: u32 = 0,
    signal_mask: u32 = 0,
    suspended_mask: ?u32 = null,
    actions: [32]Action = @splat(.{}),
    alarm: u64 = 0,
    umask: u16 = 0o22,
    counter: u32 = default_priority,
    priority: u32 = default_priority,
    accounting: Accounting = .{},
    resource_limits: [6]ResourceLimit = @splat(.{}),
    timeout: ?u64 = null,
    tty_progress: usize = 0,

    fn requireRoot(self: *const Process) Error!void {
        if (self.user_id.effective != 0) return error.PermissionDenied;
    }

    fn path(self: *const Process) Namespace.Path {
        return .{
            .root = self.root_dir,
            .cwd = self.cwd,
            .identity = .{
                .uid = self.user_id.effective,
                .gid = self.group_id.effective,
                .groups = self.groups[0..self.group_count],
            },
        };
    }
};
pub const Resume = struct { context: *const cpu.Context, state: *align(16) const cpu.Fpu };
const environment = [_][]const u8{ "HOME=/usr/root", "TERM=vt100", "PATH=/bin:/usr/bin", "SHELL=/bin/sh", "USER=root", "LOGNAME=root", "HOSTNAME=linux" };
var processes: [process_limit]Process = @splat(.{});
var files: [file_limit]File = @splat(.{ .kind = .null_device });
var pipes: [file_limit / 2]Pipe = @splat(.{});
var current: usize = 0;
var next_pid: u32 = 2;
var namespace: Namespace = undefined;
var inode_times: [2][std.math.maxInt(u16)]vfs.InodeTimes = undefined;
var termios: [36]u8 = @splat(0);
var skip_lf = false;
var terminal_session: u32 = 1;
var terminal_group: u32 = 1;
var terminal_input: terminal.Input = .{};
var terminal_stopped = false;
var hostname: [9]u8 = .{ 'l', 'i', 'n', 'u', 'x', 0, 0, 0, 0 };
var timezone: ?[2]u32 = null;

pub fn prepare(fs: vfs.Minix, boot_info: *const BootInfo) !void {
    defer memory.clearPins();
    namespace = .{ .root = trackInodeTimes(fs) };
    const shell = try namespace.resolve(.{}, "/bin/sh", true);
    const rc = namespace.resolve(.{}, "/etc/rc", true) catch null;
    const startup = if (rc) |item| item.isRegular() else false;
    cpu.setUserBase(try memory.init(boot_info));
    const args = if (startup) [_][]const u8{"/bin/sh"} else [_][]const u8{"-/bin/sh"};
    const program = try aout.load(namespace.root, shell, &args, &environment);
    initProcess(program, if (startup) rc else null);
}

fn initProcess(program: aout.Program, rc: ?vfs.Inode) void {
    termios = @splat(0);
    aout.putWord(&termios, 0, 0o400);
    aout.putWord(&termios, 4, 0o5);
    aout.putWord(&termios, 12, 0o13);
    @memcpy(termios[17..24], &[_]u8{ 3, 28, 127, 21, 4, 0, 1 });
    termios[25] = 17;
    termios[26] = 19;
    termios[27] = 26;
    terminal_session = 1;
    terminal_group = 1;
    terminal_input = .{};
    terminal_stopped = false;
    skip_lf = false;
    const process = &processes[0];
    process.* = .{
        .state = .running,
        .pid = 1,
        .group = 1,
        .session = 1,
        .controlling_terminal = true,
        .space = program.space,
        .context = .{ .eip = program.entry, .esp = program.stack },
    };
    cpu.resetFpu(&process.fpu);
    files[0] = .{ .kind = .terminal, .access = 2, .refs = 3 };
    @memcpy(process.fds[0..3], &[_]?Descriptor{ 0, 0, 0 });
    if (rc) |inode| {
        files[0].refs -= 1;
        files[1] = .{ .kind = .{ .inode = inode.node() }, .refs = 1 };
        process.fds[0] = 1;
    }
}

pub fn start() noreturn {
    const first = &processes[0];
    first.space.activate();
    cpu.restoreFpu(&first.fpu);
    cpu.enter(&first.context);
}

pub fn event(context: *const cpu.Context, event_number: u32, state: *align(16) const cpu.Fpu, code: u64) Resume {
    const process = &processes[current];
    process.context = context.*;
    @memcpy(&process.fpu, state);
    pollTerminal();
    switch (event_number) {
        0 => complete(process),
        1 => {
            process.accounting.user +%= 1;
            process.counter -|= 1;
        },
        else => {
            if (!handleFault(process, event_number - 2, code)) {
                console.printk("pid {d}: trap {d}, eip=0x{x}\r\n", .{ process.pid, event_number - 2, context.eip });
                const signal: u32 = switch (event_number - 2) {
                    0, 16, 19 => 8,
                    1, 3 => 5,
                    6 => 4,
                    else => Signal.segv,
                };
                if (process.actions[signal - 1].handler == 1 or process.signal_mask & Signal.bit(signal) != 0) {
                    terminate(process, signal);
                } else queueSignal(process, signal);
            }
        },
    }
    checkAlarm(process);
    deliverSignals(process);
    if (process.state == .running and process.counter != 0) return resumeProcess(current);
    while (true) {
        restartInit();
        for (&processes) |*candidate| {
            if (!isLive(candidate)) continue;
            checkAlarm(candidate);
            deliverSignals(candidate);
            if (candidate.state == .blocked) {
                complete(candidate);
                deliverSignals(candidate);
            }
        }
        if (nextRunnable()) |index| return resumeProcess(index);
        if (processes[0].state == .zombie) continue;
        asm volatile ("sti; hlt; cli" ::: .{ .memory = true });
        pollTerminal();
    }
}

fn checkAlarm(process: *Process) void {
    if (!isLive(process) or process.alarm == 0 or process.alarm > sched.ticks()) return;
    process.alarm = 0;
    queueSignal(process, Signal.alarm);
}

fn nextRunnable() ?usize {
    while (true) {
        var best: ?usize = null;
        for (&processes, 0..) |*candidate, index| {
            if (candidate.state != .running) continue;
            if (best == null or candidate.counter >= processes[best.?].counter) best = index;
        }
        const index = best orelse return null;
        if (processes[index].counter != 0) return index;
        for (&processes) |*candidate| {
            if (isLive(candidate)) candidate.counter = (candidate.counter >> 1) + candidate.priority;
        }
    }
}

fn resumeProcess(index: usize) Resume {
    current = index;
    const process = &processes[index];
    process.space.activate();
    return .{ .context = &process.context, .state = &process.fpu };
}

fn handleFault(process: *Process, vector: u32, code: u64) bool {
    if (vector != 14 or code & 4 == 0 or code & 8 != 0) return false;
    const address = asm volatile ("mov %%cr2, %[address]"
        : [address] "=r" (-> u64),
    );
    return process.space.fault(address, code & 1 != 0, code & 2 != 0) catch |err| {
        console.printk("pid {d}: page fault at 0x{x}: {s}\r\n", .{ process.pid, address, @errorName(err) });
        return false;
    };
}

fn restartInit() void {
    if (processes[0].state != .zombie) return;
    defer memory.clearPins();
    for (processes[1..]) |*child| {
        if (child.state != .free and child.state != .zombie) terminate(child, Signal.kill);
        child.state = .free;
    }
    const inode = namespace.resolve(.{}, "/bin/sh", true) catch panic.panic("cannot resolve login shell");
    const login = aout.load(namespace.filesystem(inode.volume), inode, &.{"-/bin/sh"}, &environment) catch panic.panic("cannot load login shell");
    initProcess(login, null);
}

fn complete(process: *Process) void {
    defer memory.clearPins();
    process.state = .running;
    const start_tick = sched.ticks();
    asm volatile ("sti" ::: .{ .memory = true });
    defer {
        asm volatile ("cli" ::: .{ .memory = true });
        const elapsed: u32 = @truncate(sched.ticks() -% start_tick);
        process.accounting.system +%= elapsed;
        process.counter -|= elapsed;
    }
    const result = dispatch(process) catch |err| {
        if (err == error.WouldBlock) {
            process.state = .blocked;
            return;
        }
        process.timeout = null;
        process.tty_progress = 0;
        process.context.eax = @as(u32, @bitCast(-errno(err)));
        return;
    };
    process.timeout = null;
    process.tty_progress = 0;
    process.context.eax = result;
}

fn errno(err: Error) i32 {
    return switch (err) {
        error.PermissionDenied => 1,
        error.AccessDenied => 13,
        error.NotFound => 2,
        error.NoSuchProcess => 3,
        error.Interrupted => 4,
        error.NoProcess => 11,
        error.InvalidFilesystem, error.InvalidInode, error.DiskIO, error.InvalidDisk => 5,
        error.ArgumentListTooLong => 7,
        error.InvalidProgram => 8,
        error.BadDescriptor => 9,
        error.NoChild => 10,
        error.WouldBlock, error.TryAgain => 11,
        error.OutOfMemory => 12,
        error.InvalidPointer => 14,
        error.Busy => 16,
        error.Exists => 17,
        error.CrossDevice => 18,
        error.NoDevice => 19,
        error.NotDirectory => 20,
        error.IsDirectory => 21,
        error.ExecutableBusy => 26,
        error.InvalidArgument, error.InvalidName, error.UnsupportedPaging, error.NotRegularFile => 22,
        error.TooManyFiles => 24,
        error.NotTerminal => 25,
        error.FileTooLarge => 27,
        error.NoSpace => 28,
        error.ReadOnly => 30,
        error.TooManyLinks => 31,
        error.BrokenPipe => 32,
        error.NameTooLong => 36,
        error.Unsupported => 38,
        error.DirectoryNotEmpty => 39,
        error.SymlinkLoop => 40,
    };
}

fn dispatch(process: *Process) Error!u32 {
    const number: u32 = @truncate(process.context.eax);
    const first: u32 = @truncate(process.context.ebx);
    const second: u32 = @truncate(process.context.ecx);
    const third: u32 = @truncate(process.context.edx);
    return switch (number) {
        1 => blk: {
            terminate(process, (first & 0xff) << 8);
            break :blk 0;
        },
        2 => fork(process),
        3 => read(process, first, second, third),
        4 => write(process, first, second, third),
        5 => open(process, first, second, @truncate(third)),
        6 => blk: {
            try close(process, first);
            break :blk 0;
        },
        7 => wait(process, first, second, third),
        8 => open(process, first, 1 | OpenFlags.create | OpenFlags.truncate, @truncate(second)),
        9 => blk: {
            const item = try resolve(process, first);
            const target = try resolveParent(process, second, false);
            if (item.volume != target.dir.volume) return error.CrossDevice;
            const fs = namespace.filesystem(item.volume);
            try fs.link(target.dir.number, item, target.name);
            const now = sched.wallTime();
            try fs.setMtime(target.dir.number, now);
            fs.touch(item.number, null, now);
            break :blk 0;
        },
        10, 40 => remove(process, first, number == 40),
        14 => blk: {
            try process.requireRoot();
            const target = try resolveParent(process, first, false);
            const fs = namespace.filesystem(target.dir.volume);
            const mode = @as(u16, @truncate(second)) & ~process.umask;
            const item = try fs.mknod(target.dir.number, target.name, mode, @truncate(third));
            _ = try initializeInode(process, fs, target.dir.number, item);
            break :blk 0;
        },
        38 => error.Unsupported,
        15 => blk: {
            const item = try resolve(process, first);
            if (process.user_id.effective != item.uid and process.user_id.effective != 0) return error.AccessDenied;
            try namespace.filesystem(item.volume).chmod(item, @truncate(second));
            break :blk 0;
        },
        16 => blk: {
            const item = try resolve(process, first);
            if (process.user_id.effective != 0) return error.AccessDenied;
            try namespace.filesystem(item.volume).chown(item, @truncate(second), @truncate(third));
            break :blk 0;
        },
        11 => exec(process, first, second, third),
        12 => blk: {
            const dir = try resolve(process, first);
            if (!dir.isDirectory()) return error.NotDirectory;
            process.cwd = dir.node();
            break :blk 0;
        },
        13 => blk: {
            const now = sched.wallTime();
            if (first != 0) aout.putWord(try process.space.bytes(first, 4, true), 0, now);
            break :blk now;
        },
        18 => stat(process, try resolve(process, first), second),
        19 => seek(process, first, @bitCast(second), third),
        20 => process.pid,
        21 => mount(process, first, second, third),
        22 => unmount(process, first),
        23 => process.user_id.set(first, process.user_id.effective == 0),
        24 => process.user_id.real,
        27 => setAlarm(process, first),
        28 => fstat(process, first, second),
        29 => error.WouldBlock,
        30 => blk: {
            const item = try resolve(process, first);
            if (process.user_id.effective != item.uid and process.user_id.effective != 0) {
                if (second != 0) return error.PermissionDenied;
                if (!process.path().identity.allows(item, 2)) return error.AccessDenied;
            }
            var access = sched.wallTime();
            var modification = access;
            if (second != 0) {
                const requested = try process.space.bytes(second, 8, false);
                access = aout.word(requested, 0);
                modification = aout.word(requested, 4);
            }
            const fs = namespace.filesystem(item.volume);
            try fs.setMtime(item.number, modification);
            fs.touch(item.number, access, null);
            break :blk 0;
        },
        33 => blk: {
            const inode = resolve(process, first) catch |err| return if (err == error.NotFound) error.AccessDenied else err;
            const identity: paths.Identity = .{ .uid = process.user_id.real, .gid = process.group_id.real };
            if (!identity.allows(inode, @truncate(second))) return error.AccessDenied;
            if (identity.uid == 0 and second & 1 != 0 and inode.mode & 0o111 == 0) return error.AccessDenied;
            break :blk 0;
        },
        25 => blk: {
            try process.requireRoot();
            if (first == 0) return error.InvalidPointer;
            const value = aout.word(try process.space.bytes(first, 4, false), 0);
            sched.setWallTime(@bitCast(value), 0);
            break :blk 0;
        },
        34 => blk: {
            const increment: i32 = @bitCast(first);
            if (increment < 0) try process.requireRoot();
            const priority = @as(i64, process.priority) - increment;
            if (priority > 0 and priority <= std.math.maxInt(i32)) process.priority = @intCast(priority);
            break :blk 0;
        },
        36 => blk: {
            try ata.sync();
            break :blk 0;
        },
        37 => kill(process, @bitCast(first), second),
        39 => blk: {
            const target = try resolveParent(process, first, true);
            _ = try create(process, target, @as(u16, @truncate(second)) & ~process.umask, true);
            break :blk 0;
        },
        41 => duplicate(process, first, null),
        42 => makePipe(process, first),
        43 => times(process, first),
        45 => process.space.setBreak(first),
        46 => process.group_id.set(first, process.user_id.effective == 0),
        47 => process.group_id.real,
        48 => blk: {
            const action = try signalAction(process, first);
            const old = action.handler;
            action.* = .{ .handler = second, .flags = Signal.one_shot | Signal.no_mask, .restorer = third };
            break :blk old;
        },
        49 => process.user_id.effective,
        50 => process.group_id.effective,
        54 => ioctl(process, first, second, third),
        55 => fcntl(process, first, second, third),
        57 => setGroup(process, first, second),
        59 => uname(process, first),
        60 => blk: {
            const previous = process.umask;
            process.umask = @truncate(first & 0o777);
            break :blk previous;
        },
        61 => blk: {
            try process.requireRoot();
            const dir = try resolve(process, first);
            if (!dir.isDirectory()) return error.NotDirectory;
            process.root_dir = dir.node();
            break :blk 0;
        },
        63 => duplicate(process, first, second),
        64 => process.parent,
        65 => process.group,
        66 => blk: {
            if (process.session == process.pid) try process.requireRoot();
            process.session = process.pid;
            process.group = process.pid;
            process.controlling_terminal = false;
            break :blk process.group;
        },
        67 => sigaction(process, first, second, third),
        68 => process.signal_mask,
        69 => blk: {
            const previous = process.signal_mask;
            process.signal_mask = first & ~Signal.unmaskable;
            break :blk previous;
        },
        70 => process.user_id.setPair(@bitCast(first), @bitCast(second), process.user_id.effective == 0, true),
        71 => process.group_id.setPair(@bitCast(first), @bitCast(second), process.user_id.effective == 0, false),
        72 => suspendSignals(process, first, second, third),
        73 => blk: {
            aout.putWord(try process.space.bytes(first, 4, true), 0, process.signals & process.signal_mask);
            break :blk 0;
        },
        74 => setHostname(process, first, second),
        75, 76 => resourceLimit(process, first, second, number == 75),
        77 => getResourceUsage(process, @bitCast(first), second),
        78 => getTimeOfDay(process, first, second),
        79 => setTimeOfDay(process, first, second),
        80, 81 => supplementaryGroups(process, @bitCast(first), second, number == 81),
        82 => select(process, first),
        83 => blk: {
            const source = try process.space.string(first);
            const target = try resolveParent(process, second, false);
            const fs = namespace.filesystem(target.dir.volume);
            const item = try fs.symlink(target.dir.number, target.name, source, 0o777 & ~process.umask);
            _ = try initializeInode(process, fs, target.dir.number, item);
            break :blk 0;
        },
        84 => stat(process, try resolveInode(process, first, false), second),
        85 => blk: {
            if (third == 0 or third > std.math.maxInt(i32)) return error.InvalidArgument;
            const item = try namespace.resolve(process.path(), try process.space.string(first), false);
            const target = try namespace.filesystem(item.volume).linkTarget(item);
            const count = @min(third, target.len);
            @memcpy(try process.space.bytes(second, @intCast(count), true), target[0..count]);
            break :blk @intCast(count);
        },
        86 => useLibrary(process, first),
        88 => power(process, first, second, third),
        else => error.Unsupported,
    };
}

fn signalAction(process: *Process, number: u32) Error!*Action {
    if (number < 1 or number > 32 or number == Signal.kill or number == Signal.stop) return error.InvalidArgument;
    return &process.actions[number - 1];
}

fn suspendSignals(process: *Process, restart: u32, old_mask: u32, new_mask: u32) Error!u32 {
    if (restart != 0) {
        process.signal_mask = old_mask & ~Signal.unmaskable;
        return error.Interrupted;
    }
    if (process.suspended_mask == null) {
        process.suspended_mask = process.signal_mask;
        process.signal_mask = new_mask & ~Signal.unmaskable;
    }
    return error.WouldBlock;
}

fn sigaction(process: *Process, number: u32, new: u32, old: u32) Error!u32 {
    const action = try signalAction(process, number);
    const replacement: ?Action = if (new == 0) null else blk: {
        const bytes = try process.space.bytes(new, 16, false);
        const flags = aout.word(bytes, 8);
        break :blk .{
            .handler = aout.word(bytes, 0),
            .mask = if (flags & Signal.no_mask != 0) 0 else (aout.word(bytes, 4) | Signal.bit(number)) & ~Signal.unmaskable,
            .flags = flags,
            .restorer = aout.word(bytes, 12),
        };
    };
    if (old != 0) {
        const bytes = try process.space.bytes(old, 16, true);
        for ([_]u32{ action.handler, action.mask, action.flags, action.restorer }, 0..) |value, index|
            aout.putWord(bytes, index * 4, value);
    }
    if (replacement) |item| action.* = item;
    return 0;
}

fn queueSignal(process: *Process, number: u32) void {
    const stop_signals = Signal.bit(19) | Signal.bit(20) | Signal.bit(21) | Signal.bit(22);
    if (number == Signal.kill or number == Signal.cont) {
        process.signals &= ~stop_signals;
        if (process.state == .stopped) process.state = .running;
    }
    if (process.actions[number - 1].handler == 1) return;
    if (number >= Signal.stop and number <= Signal.tty_output) {
        process.signals &= ~Signal.bit(Signal.cont);
    }
    process.signals |= Signal.bit(number);
}

fn notifyParent(process: *const Process, stopped: bool) void {
    for (&processes) |*parent| {
        if (parent.state == .free or parent.state == .zombie or parent.pid != process.parent) continue;
        if (!stopped or parent.actions[Signal.child - 1].flags & 1 == 0) queueSignal(parent, Signal.child);
        break;
    }
}

fn deliverSignals(process: *Process) void {
    while (process.state == .running or process.state == .blocked) {
        const pending = process.signals & ~process.signal_mask;
        if (pending == 0) return;
        const number: u32 = @ctz(pending) + @as(u32, 1);
        process.signals &= ~Signal.bit(number);
        const action = process.actions[number - 1];
        if (action.handler == 1 or (action.handler == 0 and (number == Signal.child or number == Signal.cont))) continue;
        if (process.state == .blocked) {
            process.timeout = null;
            process.tty_progress = 0;
            const restart = process.context.eax != 29 and process.context.eax != 82 and number >= Signal.cont and number <= Signal.tty_output and
                action.flags & Signal.interrupt_syscall == 0;
            if (process.suspended_mask) |mask| {
                process.suspended_mask = null;
                if (action.handler > 1) {
                    process.context.ebx = 1;
                    process.context.ecx = mask;
                    process.context.eip -= 2;
                } else {
                    process.signal_mask = mask;
                    process.context.eax = @as(u32, @bitCast(-errno(error.Interrupted)));
                }
            } else if (restart) {
                process.context.eip -= 2;
            } else {
                process.context.eax = @as(u32, @bitCast(-errno(error.Interrupted)));
            }
            process.state = .running;
        }
        if (action.handler == 0) {
            if (number >= Signal.stop and number <= Signal.tty_output) {
                process.state = .stopped;
                process.status = number;
                notifyParent(process, true);
            } else terminate(process, number);
            return;
        }
        enterSignalHandler(process, number, action) catch terminate(process, Signal.segv);
        return;
    }
}

fn enterSignalHandler(process: *Process, number: u32, action: Action) Error!void {
    defer memory.clearPins();
    const context = &process.context;
    const save_mask = action.flags & Signal.no_mask == 0;
    const length: u32 = if (save_mask) 32 else 28;
    if (context.esp < length) return error.InvalidPointer;
    const stack: u32 = @truncate(context.esp - length);
    const bytes = try process.space.bytes(stack, length, true);
    aout.putWord(bytes, 0, action.restorer);
    aout.putWord(bytes, 4, number);
    if (save_mask) aout.putWord(bytes, 8, process.signal_mask);
    const saved = [_]u64{ context.eax, context.ecx, context.edx, context.flags, context.eip };
    for (saved, 0..) |value, index| aout.putWord(bytes, length - 20 + index * 4, @truncate(value));
    context.esp = stack;
    context.eip = action.handler;
    process.signal_mask |= action.mask;
    if (action.flags & Signal.one_shot != 0) process.actions[number - 1].handler = 0;
}

fn kill(sender: *const Process, pid: i32, signal: u32) Error!u32 {
    if (signal > 32) return error.InvalidArgument;
    var found = false;
    var denied = false;
    for (&processes) |*target| {
        if (target.state == .free or target.state == .zombie) continue;
        const matches = switch (pid) {
            -1 => target.pid != 1,
            0 => target.group == sender.group,
            std.math.minInt(i32)...-2 => target.group == @abs(pid),
            else => target.pid == @as(u32, @intCast(pid)),
        };
        if (!matches) continue;
        if (sender.user_id.effective != 0 and sender.user_id.effective != target.user_id.effective) {
            denied = true;
            continue;
        }
        if (signal != 0) queueSignal(target, signal);
        found = true;
    }
    return if (found) 0 else if (denied) error.PermissionDenied else error.NoSuchProcess;
}

fn setAlarm(process: *Process, seconds: u32) u32 {
    const now = sched.ticks();
    const remaining = std.math.divCeil(u64, process.alarm -| now, sched.HZ) catch unreachable;
    process.alarm = if (seconds == 0) 0 else now + @as(u64, seconds) * sched.HZ;
    return @intCast(remaining);
}

fn setGroup(process: *Process, pid: u32, group: u32) Error!u32 {
    if (group > std.math.maxInt(i32)) return error.InvalidArgument;
    const target_pid = if (pid == 0) process.pid else pid;
    const target_group = if (group == 0) target_pid else group;
    for (&processes) |*target| {
        if (!isLive(target) or target.pid != target_pid or (target != process and target.parent != process.pid)) continue;
        if (target.session != process.session or target.session == target.pid) return error.PermissionDenied;
        if (target_group != target_pid) {
            for (&processes) |*member| {
                if (isLive(member) and member.group == target_group and member.session == process.session) break;
            } else return error.PermissionDenied;
        }
        target.group = target_group;
        return 0;
    }
    return error.NoSuchProcess;
}

fn fork(parent: *Process) Error!u32 {
    for (processes[1..]) |*child| {
        if (child.state != .free) continue;
        const space = try parent.space.clone();
        while (true) {
            for (&processes) |*existing| {
                if (existing.state != .free and existing.pid == next_pid) break;
            } else break;
            next_pid = if (next_pid == std.math.maxInt(i32)) 2 else next_pid + 1;
        }
        child.* = parent.*;
        child.space = space;
        child.pid = next_pid;
        child.parent = parent.pid;
        child.signals = 0;
        child.alarm = 0;
        child.accounting = .{};
        child.context.eax = 0;
        child.counter = child.priority;
        next_pid = if (next_pid == std.math.maxInt(i32)) 2 else next_pid + 1;
        for (child.fds) |entry| if (entry) |fd| {
            files[fd].refs += 1;
        };
        return child.pid;
    }
    return error.NoProcess;
}

fn terminate(process: *Process, status: u32) void {
    for (process.fds, 0..) |entry, index| if (entry != null) {
        close(process, @intCast(index)) catch unreachable;
    };
    const had_outside_parent = hasOtherGroupParent(process);
    process.status = status;
    process.state = .zombie;
    if (had_outside_parent) notifyOrphanedJobs(process.session, process.group);
    for (processes[1..]) |*child| if (child.state != .free and child.parent == process.pid) {
        child.parent = 1;
        if (child.state == .zombie) notifyParent(child, false);
        if (isLive(child) and child.session == process.session and child.group != process.group)
            notifyOrphanedJobs(child.session, child.group);
    };
    if (process.session == process.pid and process.session == terminal_session) {
        signalTerminalGroup(terminal_group, Signal.hangup);
        for (&processes) |*member| {
            if (member.session == terminal_session) member.controlling_terminal = false;
        }
        terminal_session = 0;
        terminal_group = 0;
    }
    const executable = process.space.executable().inode.node();
    const library = process.space.library();
    process.space.destroy();
    reapInode(executable);
    if (library) |image| if (!image.inode.node().eql(executable)) reapInode(image.inode.node());
    notifyParent(process, false);
}

fn wait(parent: *Process, raw_pid: u32, status: u32, options: u32) Error!u32 {
    if (options & ~@as(u32, 3) != 0) return error.InvalidArgument;
    const pid: i32 = @bitCast(raw_pid);
    var found = false;
    for (processes[1..]) |*child| {
        if (child.state == .free or child.parent != parent.pid) continue;
        if (pid > 0 and child.pid != raw_pid) continue;
        if (pid == 0 and child.group != parent.group) continue;
        if (pid < -1 and child.group != @abs(pid)) continue;
        if (child.state == .zombie) {
            if (status != 0) aout.putWord(try parent.space.bytes(status, 4, true), 0, child.status);
            parent.accounting.reap(child.accounting);
            child.state = .free;
            return child.pid;
        }
        if (child.state == .stopped and options & 2 != 0 and child.status != 0) {
            if (status != 0) aout.putWord(try parent.space.bytes(status, 4, true), 0, (child.status << 8) | 0x7f);
            child.status = 0;
            return child.pid;
        }
        found = true;
    }
    if (!found) return error.NoChild;
    return if (options & 1 != 0) 0 else error.WouldBlock;
}

fn strings(space: memory.Space, address: u32, list: *[aout.max_args][]const u8) Error![]const []const u8 {
    if (address == 0) return list[0..0];
    for (0..list.len + 1) |index| {
        const offset: u32 = @intCast(index * 4);
        const word = aout.word(try space.bytes(address +| offset, 4, false), 0);
        if (word == 0) return list[0..index];
        if (index == list.len) return error.ArgumentListTooLong;
        list[index] = try space.string(word);
    }
    unreachable;
}

fn exec(process: *Process, path: u32, argv: u32, envp: u32) Error!u32 {
    const filename = try process.space.string(path);
    var target = try namespace.resolve(process.path(), filename, true);
    try checkExecutable(process, target);
    var arguments: [aout.max_args][]const u8 = undefined;
    var environment_strings: [aout.max_args][]const u8 = undefined;
    var args = try strings(process.space, argv, &arguments);
    const env = try strings(process.space, envp, &environment_strings);
    var header: [aout.script_header_size]u8 = undefined;
    if (try aout.interpreter(namespace.filesystem(target.volume), target, &header)) |script| {
        target = try namespace.resolve(process.path(), script.path, true);
        try checkExecutable(process, target);
        const tail = args[@min(1, args.len)..];
        const prefix = 2 + @as(usize, @intFromBool(script.argument != null));
        if (prefix + tail.len > arguments.len) return error.ArgumentListTooLong;
        std.mem.copyBackwards([]const u8, arguments[prefix..][0..tail.len], tail);
        arguments[0] = script.name;
        if (script.argument) |argument| arguments[1] = argument;
        arguments[prefix - 1] = filename;
        args = arguments[0 .. prefix + tail.len];
    }
    const program = try aout.load(namespace.filesystem(target.volume), target, args, env);
    errdefer program.space.destroy();
    for (0..process.fds.len) |fd| {
        if (process.close_on_exec & fdBit(@intCast(fd)) != 0) try close(process, @intCast(fd));
    }
    const previous = process.space.executable().inode.node();
    program.space.setLibrary(process.space.library());
    process.space.destroy();
    process.space = program.space;
    if (target.mode & 0o4000 != 0) process.user_id.effective = target.uid;
    if (target.mode & 0o2000 != 0) process.group_id.effective = target.gid;
    process.user_id.saved = process.user_id.effective;
    process.group_id.saved = process.group_id.effective;
    reapInode(previous);
    process.context = .{ .eip = program.entry, .esp = program.stack };
    for (&process.actions) |*action| {
        if (action.handler != 1) action.* = .{};
    }
    cpu.resetFpu(&process.fpu);
    return 0;
}

fn useLibrary(process: *Process, path: u32) Error!u32 {
    const image: ?memory.Space.Image = if (path != 0) blk: {
        const inode = try resolve(process, path);
        if (!inode.isRegular()) return error.InvalidProgram;
        if (!process.path().identity.allows(inode, 4)) return error.AccessDenied;
        try checkImageWritable(inode.node());
        break :blk .{
            .fs = namespace.filesystem(inode.volume),
            .inode = inode,
            .offset = aout.text_offset,
            .size = @min(memory.library_size, inode.size -| aout.text_offset),
        };
    } else null;
    const previous = process.space.library();
    process.space.setLibrary(image);
    if (previous) |old| reapInode(old.inode.node());
    return 0;
}

fn checkImageWritable(node: vfs.Node) Error!void {
    for (files) |file| {
        if (file.refs != 0 and file.access != 0 and file.kind == .inode and file.kind.inode.eql(node))
            return error.ExecutableBusy;
    }
}

fn checkExecutable(process: *const Process, target: vfs.Inode) Error!void {
    if (!target.isRegular() or target.mode & 0o111 == 0 or !process.path().identity.allows(target, 1)) return error.InvalidProgram;
    try checkImageWritable(target.node());
}

fn resolve(process: *const Process, address: u32) Error!vfs.Inode {
    return resolveInode(process, address, true);
}

fn resolveInode(process: *const Process, address: u32, follow: bool) Error!vfs.Inode {
    var item = try namespace.resolve(process.path(), try process.space.string(address), follow);
    item.times.access = sched.wallTime();
    namespace.filesystem(item.volume).touch(item.number, item.times.access, null);
    return item;
}

fn resolveParent(process: *const Process, address: u32, directory: bool) Error!Namespace.Parent {
    return namespace.parent(process.path(), try process.space.string(address), directory);
}

fn create(process: *const Process, target: Namespace.Parent, mode: u16, directory: bool) Error!vfs.Inode {
    const fs = namespace.filesystem(target.dir.volume);
    const item = try fs.create(target.dir.number, target.name, mode, directory);
    return initializeInode(process, fs, target.dir.number, item);
}

fn initializeInode(process: *const Process, fs: vfs.Minix, parent: u16, item: vfs.Inode) Error!vfs.Inode {
    const now = sched.wallTime();
    try fs.chown(item, process.user_id.effective, @truncate(process.group_id.effective));
    try fs.setMtime(item.number, now);
    try fs.setMtime(parent, now);
    fs.touch(item.number, now, now);
    return fs.inode(item.number);
}

fn trackInodeTimes(fs: vfs.Minix) vfs.Minix {
    var tracked = fs;
    const entries = inode_times[if (fs.volume == .root) 0 else 1][0..fs.inode_count];
    @memset(entries, .{});
    tracked.inode_times = entries;
    return tracked;
}

fn blockVolume(device: u16) Error!vfs.Volume {
    return switch (device) {
        @backingInt(vfs.Volume.root), 0x0300 => .root,
        @backingInt(vfs.Volume.data), 0x021c => .data,
        else => error.NoDevice,
    };
}

fn blockDrive(volume: vfs.Volume) ?ata.Drive {
    return switch (volume) {
        .root => if (ata.hasRootImage()) .master else null,
        .data => .slave,
    };
}

fn blockSize(volume: vfs.Volume) Error!u64 {
    if (blockDrive(volume)) |drive| return try ata.rawSize(drive) orelse error.NoDevice;
    return namespace.root.image.len;
}

fn mountDevice(process: *const Process, address: u32) Error!void {
    const device = try resolve(process, address);
    if (device.mode & 0o170000 != 0o060000) return error.AccessDenied;
    if (try blockVolume(device.zones[0]) == .root) return error.Busy;
}

fn mount(process: *const Process, device: u32, path: u32, flags: u32) Error!u32 {
    try process.requireRoot();
    try mountDevice(process, device);
    if (flags & ~@as(u32, 1) != 0) return error.InvalidArgument;
    if (namespace.data != null) return error.Busy;
    const point = try resolve(process, path);
    if (!point.isDirectory()) return error.NotDirectory;
    if (point.number == vfs.ROOT_INO or nodeBusy(point.node())) return error.Busy;
    const image = try ata.load(.slave) orelse return error.NoDevice;
    var fs = try if (flags & 1 == 0) vfs.Minix.mountWritable(image) else vfs.Minix.mount(image);
    fs.volume = .data;
    namespace.data = .{ .fs = trackInodeTimes(fs), .point = point.node() };
    return 0;
}

fn unmount(process: *const Process, device: u32) Error!u32 {
    try process.requireRoot();
    try mountDevice(process, device);
    if (namespace.data == null) return error.InvalidArgument;
    for (&processes) |*other| {
        if (!isLive(other)) continue;
        if (other.cwd.volume == .data or other.root_dir.volume == .data or other.space.executable().inode.volume == .data) return error.Busy;
        if (other.space.library()) |image| if (image.inode.volume == .data) return error.Busy;
    }
    for (files) |file| {
        if (file.refs == 0) continue;
        if (file.node()) |node| if (node.volume == .data) return error.Busy;
    }
    try ata.unload(.slave);
    namespace.data = null;
    return 0;
}

fn isLive(process: *const Process) bool {
    return process.state != .free and process.state != .zombie;
}

fn nodeBusy(node: vfs.Node) bool {
    for (&processes) |*other| {
        if (isLive(other) and (other.cwd.eql(node) or other.root_dir.eql(node))) return true;
    }
    return fileReferences(node);
}

fn fileReferences(node: vfs.Node) bool {
    for (files) |file| {
        if (file.refs == 0) continue;
        if (file.node()) |open_node| if (open_node.eql(node)) return true;
    }
    return false;
}

fn executing(node: vfs.Node) bool {
    for (&processes) |*process| {
        if (!isLive(process)) continue;
        if (process.space.executable().inode.node().eql(node)) return true;
        if (process.space.library()) |image| if (image.inode.node().eql(node)) return true;
    }
    return false;
}

fn descriptor(process: *const Process, fd: u32) Error!Descriptor {
    if (fd >= process.fds.len) return error.BadDescriptor;
    return process.fds[fd] orelse error.BadDescriptor;
}

fn freeDescriptor(process: *const Process, start_fd: usize) Error!u32 {
    for (process.fds[start_fd..], start_fd..) |entry, index| if (entry == null) return @intCast(index);
    return error.TooManyFiles;
}

fn allocateFile(file: File) Error!Descriptor {
    for (&files, 0..) |*entry, index| if (entry.refs == 0) {
        entry.* = file;
        entry.refs = 1;
        return @intCast(index);
    };
    return error.TooManyFiles;
}

fn close(process: *Process, fd: u32) Error!void {
    const file = &files[try descriptor(process, fd)];
    process.fds[fd] = null;
    process.close_on_exec &= ~fdBit(fd);
    release(file);
}

fn release(file: *File) void {
    file.refs -= 1;
    if (file.refs != 0) return;
    switch (file.kind) {
        .pipe_reader => |index| pipes[index].readers = false,
        .pipe_writer => |index| pipes[index].writers = false,
        else => if (file.node()) |node| reapInode(node),
    }
}

fn reapInode(node: vfs.Node) void {
    const fs = namespace.filesystem(node.volume);
    if (fs.writable == null or fileReferences(node) or executing(node)) return;
    fs.reap(node.number) catch |err| console.printk("[minix] inode {d}: {s}\r\n", .{ node.number, @errorName(err) });
}

fn remove(process: *Process, path_address: u32, directory: bool) Error!u32 {
    const path = try process.space.string(path_address);
    if (directory) {
        const trimmed = std.mem.trimEnd(u8, path, "/");
        if (trimmed.len == 0 and path.len != 0) return error.Busy;
        const item = try namespace.resolve(process.path(), trimmed, false);
        if (item.number == vfs.ROOT_INO or nodeBusy(item.node())) return error.Busy;
    }
    const target = try namespace.parent(process.path(), path, directory);
    const fs = namespace.filesystem(target.dir.volume);
    if (target.dir.mode & 0o1000 != 0 and process.user_id.effective != 0 and target.dir.uid != process.user_id.effective) {
        const item = try fs.lookup(target.dir, target.name);
        if (item.uid != process.user_id.effective) return error.PermissionDenied;
    }
    const number = try fs.remove(target.dir.number, target.name, directory);
    const now = sched.wallTime();
    try fs.setMtime(target.dir.number, now);
    fs.touch(number, null, now);
    reapInode(.{ .volume = fs.volume, .number = number });
    return 0;
}

fn duplicate(process: *Process, fd: u32, target: ?u32) Error!u32 {
    const index = try descriptor(process, fd);
    const next = target orelse try freeDescriptor(process, 0);
    if (next >= process.fds.len) return error.BadDescriptor;
    if (fd == next) return next;
    if (process.fds[next] != null) try close(process, next);
    process.fds[next] = index;
    files[index].refs += 1;
    return next;
}

fn fdBit(fd: u32) u32 {
    return @as(u32, 1) << @as(u5, @intCast(fd));
}

fn fcntl(process: *Process, fd: u32, command: u32, argument: u32) Error!u32 {
    const file = &files[try descriptor(process, fd)];
    return switch (command) {
        0 => blk: {
            if (argument >= process.fds.len) return error.InvalidArgument;
            break :blk duplicate(process, fd, try freeDescriptor(process, argument));
        },
        1 => @intFromBool(process.close_on_exec & fdBit(fd) != 0),
        2 => blk: {
            process.close_on_exec &= ~fdBit(fd);
            if (argument & 1 != 0) process.close_on_exec |= fdBit(fd);
            break :blk 0;
        },
        3 => file.flags,
        4 => blk: {
            file.flags = (file.flags & ~@as(u32, OpenFlags.settable)) | (argument & OpenFlags.settable);
            break :blk 0;
        },
        else => error.PermissionDenied,
    };
}

fn open(process: *Process, path_address: u32, flags: u32, mode: u16) Error!u32 {
    const raw_access: u2 = @truncate(flags);
    const access: u2 = if (raw_access == 0 and flags & OpenFlags.truncate != 0) 1 else raw_access;
    if (access == 3) return error.InvalidArgument;
    const path = try process.space.string(path_address);
    const fd = try freeDescriptor(process, 0);
    const slot = try allocateFile(.{ .kind = .null_device });
    errdefer files[slot].refs = 0;
    const inode = if (namespace.resolve(process.path(), path, true)) |item| blk: {
        if (flags & (OpenFlags.exclusive | OpenFlags.create) == OpenFlags.exclusive | OpenFlags.create) return error.Exists;
        const masks = [3]u3{ 4, 2, 6 };
        if (!process.path().identity.allows(item, masks[access])) return error.AccessDenied;
        break :blk item;
    } else |err| blk: {
        if (err != error.NotFound or flags & OpenFlags.create == 0) return err;
        break :blk try create(process, try namespace.parent(process.path(), path, false), mode & 0o777 & ~process.umask, false);
    };
    const fs = namespace.filesystem(inode.volume);
    const kind: File.Kind = switch (inode.mode & 0o170000) {
        0o020000 => switch (inode.zones[0]) {
            0x0500, 0x0401, 0x0440 => blk: {
                if (inode.zones[0] == 0x0500 and !process.controlling_terminal) return error.TryAgain;
                if (flags & OpenFlags.no_controlling_terminal == 0 and process.pid == process.session and
                    !process.controlling_terminal and terminal_session == 0)
                {
                    process.controlling_terminal = true;
                    terminal_session = process.session;
                    terminal_group = process.group;
                }
                if (flags & OpenFlags.nonblock != 0) {
                    var settings = termios;
                    settings[22] = 0;
                    settings[23] = 0;
                    aout.putWord(&settings, 12, aout.word(&settings, 12) & ~@as(u32, 2));
                    setTermios(settings, false);
                }
                break :blk .terminal;
            },
            0x0103 => .null_device,
            else => return error.Unsupported,
        },
        0o040000 => if (access != 0) return error.IsDirectory else .{ .inode = inode.node() },
        0o060000 => blk: {
            const volume = try blockVolume(inode.zones[0]);
            _ = try blockSize(volume);
            break :blk .{ .block = volume };
        },
        0o100000 => blk: {
            if (access != 0 and fs.writable == null) return error.ReadOnly;
            if (access != 0 and executing(inode.node())) return error.ExecutableBusy;
            if (flags & OpenFlags.truncate != 0) {
                try fs.truncate(inode);
                const now = sched.wallTime();
                try fs.setMtime(inode.number, now);
                fs.touch(inode.number, null, now);
            }
            break :blk .{ .inode = inode.node() };
        },
        else => return error.Unsupported,
    };
    fs.touch(inode.number, sched.wallTime(), null);
    files[slot] = .{
        .kind = kind,
        .device_node = if (kind == .inode) null else inode.node(),
        .access = access,
        .flags = (flags & ~@as(u32, 3)) | access,
        .refs = 1,
    };
    process.fds[fd] = slot;
    return fd;
}

fn read(process: *Process, fd: u32, address: u32, count: u32) Error!u32 {
    const file = &files[try descriptor(process, fd)];
    if (file.access == 1) return error.BadDescriptor;
    if (count == 0) return 0;
    const bytes = try process.space.bytes(address, count, true);
    switch (file.kind) {
        .terminal => {
            try checkTerminalGroup(process, Signal.tty_input);
            return readTerminal(process, file, bytes);
        },
        .null_device => return 0,
        .block => |volume| {
            return transferBlock(false, volume, file, bytes);
        },
        .inode => |node| {
            const fs = namespace.filesystem(node.volume);
            const size: u32 = @intCast(try fs.read(try fs.inode(node.number), file.offset, bytes));
            file.offset += size;
            if (size != 0) fs.touch(node.number, sched.wallTime(), null);
            return size;
        },
        .pipe_reader => |index| {
            const pipe = &pipes[index];
            if (pipe.size == 0) return if (pipe.writers) noData(file) else 0;
            const size = @min(pipe.size, bytes.len);
            for (bytes[0..size]) |*byte| {
                byte.* = pipe.data[pipe.start];
                pipe.start = (pipe.start + 1) % pipe.data.len;
            }
            pipe.size -= size;
            return @intCast(size);
        },
        .pipe_writer => unreachable,
    }
}

fn noData(file: *const File) Error {
    return if (file.flags & OpenFlags.nonblock != 0) error.TryAgain else error.WouldBlock;
}

fn readTerminal(process: *Process, file: *const File, bytes: []u8) Error!u32 {
    const canonical = aout.word(&termios, 12) & 2 != 0;
    const ready = terminal_input.ready;
    if (canonical or file.flags & OpenFlags.nonblock != 0) {
        if (ready == 0) return noData(file);
        return @intCast(terminal_input.read(bytes, canonical));
    }
    const minimum = @min(bytes.len, termios[23]);
    const interval = @as(u64, termios[22]) * (sched.HZ / 10);
    if ((minimum == 0 and ready != 0) or (minimum != 0 and ready >= minimum))
        return @intCast(terminal_input.read(bytes, false));
    if (minimum == 0 and interval == 0) return 0;
    if (interval != 0 and (minimum == 0 or ready != 0)) {
        const now = sched.ticks();
        if (process.timeout == null or (minimum != 0 and process.tty_progress != ready)) {
            process.timeout = now + interval;
            process.tty_progress = ready;
        }
        if (now >= process.timeout.?) return @intCast(terminal_input.read(bytes, false));
    }
    return error.WouldBlock;
}

fn terminalWrite(bytes: []const u8) void {
    const flags = aout.word(&termios, 4);
    for (bytes) |raw| {
        var byte = raw;
        if (flags & 1 != 0) {
            if (flags & 0o10 != 0 and byte == '\r') byte = '\n';
            if (flags & 0o40 != 0 and byte == '\n') byte = '\r';
            if (flags & 4 != 0 and byte == '\n') serial.writeByte('\r');
            if (flags & 2 != 0) byte = std.ascii.toUpper(byte);
        }
        serial.writeByte(byte);
    }
}

fn signalTerminalGroup(group: u32, signal: u32) void {
    signalGroup(terminal_session, group, signal);
}

fn signalGroup(session: u32, group: u32, signal: u32) void {
    if (group == 0) return;
    for (&processes) |*target| {
        if (isLive(target) and target.session == session and target.group == group) queueSignal(target, signal);
    }
}

fn hasOtherGroupParent(process: *const Process) bool {
    if (process.parent <= 1) return false;
    for (&processes) |*parent| {
        if (isLive(parent) and parent.pid == process.parent)
            return parent.session == process.session and parent.group != process.group;
    }
    return false;
}

fn groupIsOrphaned(session: u32, group: u32) bool {
    for (&processes) |*member| {
        if (isLive(member) and member.session == session and member.group == group and hasOtherGroupParent(member)) return false;
    }
    return true;
}

fn notifyOrphanedJobs(session: u32, group: u32) void {
    for (&processes) |*member| {
        if (member.state == .stopped and member.session == session and member.group == group) break;
    } else return;
    if (!groupIsOrphaned(session, group)) return;
    signalGroup(session, group, Signal.hangup);
    signalGroup(session, group, Signal.cont);
}

fn pollTerminal() void {
    const flags = aout.word(&termios, 0);
    const local = aout.word(&termios, 12);
    const canonical = local & 2 != 0;
    for (0..terminal_input.entries.len) |_| {
        const raw = serial.poll() orelse break;
        const skip = skip_lf and raw == '\n' and flags & 0o400 != 0;
        skip_lf = raw == '\r' and flags & 0o200 == 0;
        if (skip) continue;
        var byte = if (flags & 0o40 != 0) raw & 0x7f else raw;
        if (byte == '\r') {
            if (flags & 0o200 != 0) continue;
            if (flags & 0o400 != 0) byte = '\n';
        } else if (byte == '\n' and flags & 0o100 != 0) byte = '\r';
        if (flags & 0o1000 != 0) byte = std.ascii.toLower(byte);
        if (flags & 0o2000 != 0 and byte != 0) {
            if (byte == termios[26]) {
                terminal_stopped = true;
                continue;
            }
            if (byte == termios[25]) {
                terminal_stopped = false;
                continue;
            }
            if (flags & 0o4000 != 0) terminal_stopped = false;
        }
        if (local & 1 != 0 and byte != 0) {
            const signal: u32 = if (byte == termios[17]) Signal.interrupt else if (byte == termios[18]) Signal.quit else if (byte == termios[27]) Signal.tty_stop else 0;
            if (signal != 0) {
                if (signal == Signal.tty_stop and groupIsOrphaned(terminal_session, terminal_group)) continue;
                if (local & 0o200 == 0) terminal_input = .{};
                signalTerminalGroup(terminal_group, signal);
                continue;
            }
        }
        if (canonical and byte != 0 and (byte == termios[19] or byte == termios[20])) {
            const kill_line = byte == termios[20];
            while (terminal_input.erase()) |_| {
                if (local & 0o30 == 0o30) terminalWrite("\x08 \x08");
                if (!kill_line) break;
            }
            if (kill_line and local & 0o50 == 0o50) terminalWrite("\n");
            continue;
        }
        const eof = canonical and byte != 0 and byte == termios[21];
        const end = canonical and (eof or byte == '\n' or (byte != 0 and (byte == termios[28] or byte == termios[33])));
        if (!terminal_input.push(byte, canonical, end, eof)) continue;
        if (!eof and (local & 0o10 != 0 or (canonical and byte == '\n' and local & 0o100 != 0))) {
            if (local & 0o1000 != 0 and byte < 32 and byte != '\n' and byte != '\t') {
                terminalWrite(&.{ '^', byte + 64 });
            } else terminalWrite(&.{byte});
        }
    }
}

fn checkTerminalGroup(process: *const Process, signal: u32) Error!void {
    if (!process.controlling_terminal or process.session != terminal_session or process.group == terminal_group) return;
    if (groupIsOrphaned(process.session, process.group)) return error.DiskIO;
    signalTerminalGroup(process.group, signal);
    const handler = process.actions[signal - 1].handler;
    if (process.signal_mask & Signal.bit(signal) != 0 or handler == 1) return error.DiskIO;
    return if (handler == 0) error.WouldBlock else error.Interrupted;
}

fn checkTermiosChange(process: *const Process) Error!void {
    checkTerminalGroup(process, Signal.tty_output) catch |err| switch (err) {
        error.DiskIO => {},
        else => return err,
    };
}

fn write(process: *Process, fd: u32, address: u32, count: u32) Error!u32 {
    const file = &files[try descriptor(process, fd)];
    if (file.access == 0) return error.BadDescriptor;
    if (count == 0) return 0;
    const bytes = try process.space.bytes(address, count, false);
    switch (file.kind) {
        .terminal => {
            if (aout.word(&termios, 12) & 0o400 != 0) try checkTerminalGroup(process, Signal.tty_output);
            if (terminal_stopped) return noData(file);
            terminalWrite(bytes);
        },
        .null_device => {},
        .block => |volume| return transferBlock(true, volume, file, bytes),
        .pipe_writer => |index| {
            const pipe = &pipes[index];
            if (!pipe.readers) {
                queueSignal(process, Signal.pipe);
                return error.BrokenPipe;
            }
            if (pipe.size == pipe.data.len) return noData(file);
            const size = @min(pipe.data.len - pipe.size, bytes.len);
            for (bytes[0..size]) |byte| {
                pipe.data[(pipe.start + pipe.size) % pipe.data.len] = byte;
                pipe.size += 1;
            }
            return @intCast(size);
        },
        .inode => |node| {
            const fs = namespace.filesystem(node.volume);
            const append = file.flags & OpenFlags.append != 0;
            const offset = if (append) (try fs.inode(node.number)).size else file.offset;
            const size: u32 = @intCast(try fs.write(node.number, offset, bytes));
            const now = sched.wallTime();
            try fs.setMtime(node.number, now);
            if (!append) {
                file.offset += size;
                fs.touch(node.number, null, now);
            }
            return size;
        },
        .pipe_reader => unreachable,
    }
    return count;
}

fn transferBlock(comptime writing: bool, volume: vfs.Volume, file: *File, bytes: if (writing) []const u8 else []u8) Error!u32 {
    const size = if (blockDrive(volume)) |drive| try ata.transfer(writing, drive, file.offset, bytes) else blk: {
        const image = if (writing) namespace.root.writable orelse return error.ReadOnly else namespace.root.image;
        if (file.offset >= image.len) return error.DiskIO;
        const length = @min(bytes.len, image.len - file.offset);
        const region = image[file.offset..][0..length];
        if (writing) @memcpy(region, bytes[0..length]) else @memcpy(bytes[0..length], region);
        break :blk length;
    };
    file.offset += @intCast(size);
    return @intCast(size);
}

fn makePipe(process: *Process, destination: u32) Error!u32 {
    const bytes = try process.space.bytes(destination, 8, true);
    const reader = try freeDescriptor(process, 0);
    const writer = try freeDescriptor(process, reader + 1);
    for (&pipes, 0..) |*pipe, index| {
        if (pipe.readers or pipe.writers) continue;
        const read_slot = try allocateFile(.{ .kind = .{ .pipe_reader = index } });
        errdefer release(&files[read_slot]);
        const write_slot = try allocateFile(.{ .kind = .{ .pipe_writer = index }, .access = 1 });
        pipe.* = .{ .readers = true, .writers = true };
        process.fds[reader] = read_slot;
        process.fds[writer] = write_slot;
        aout.putWord(bytes, 0, reader);
        aout.putWord(bytes, 4, writer);
        return 0;
    }
    return error.TooManyFiles;
}

fn seek(process: *const Process, fd: u32, offset: i32, origin: u32) Error!u32 {
    const file = &files[try descriptor(process, fd)];
    if (file.kind != .inode and file.kind != .block) return error.InvalidArgument;
    const base: i64 = switch (origin) {
        0 => 0,
        1 => file.offset,
        2 => if (file.kind == .inode) (try namespace.inode(file.kind.inode)).size else @intCast(try blockSize(file.kind.block)),
        else => return error.InvalidArgument,
    };
    const position = base + offset;
    if (position < 0 or position > std.math.maxInt(i32)) return error.InvalidArgument;
    file.offset = @intCast(position);
    return file.offset;
}

fn stat(process: *const Process, inode: vfs.Inode, destination: u32) Error!u32 {
    const bytes = try process.space.bytes(destination, 32, true);
    @memset(bytes, 0);
    std.mem.writeInt(u16, bytes[0..2], @backingInt(inode.volume), .little);
    std.mem.writeInt(u16, bytes[2..4], inode.number, .little);
    std.mem.writeInt(u16, bytes[4..6], inode.mode, .little);
    bytes[6] = inode.links;
    std.mem.writeInt(u16, bytes[8..10], inode.uid, .little);
    std.mem.writeInt(u16, bytes[10..12], inode.gid, .little);
    if (inode.mode & 0o170000 == 0o020000 or inode.mode & 0o170000 == 0o060000)
        std.mem.writeInt(u16, bytes[12..14], inode.zones[0], .little);
    aout.putWord(bytes, 16, inode.size);
    aout.putWord(bytes, 20, inode.times.access);
    aout.putWord(bytes, 24, inode.mtime);
    aout.putWord(bytes, 28, inode.times.change);
    return 0;
}

fn fstat(process: *const Process, fd: u32, destination: u32) Error!u32 {
    const file = files[try descriptor(process, fd)];
    if (file.node()) |node| return stat(process, try namespace.inode(node), destination);
    return switch (file.kind) {
        .inode, .block => unreachable,
        .terminal, .null_device, .pipe_reader, .pipe_writer => blk: {
            const bytes = try process.space.bytes(destination, 32, true);
            @memset(bytes, 0);
            const character = file.kind == .terminal or file.kind == .null_device;
            std.mem.writeInt(u16, bytes[4..6], if (character) 0o020666 else 0o010600, .little);
            break :blk 0;
        },
    };
}

fn ioctl(process: *const Process, fd: u32, request: u32, address: u32) Error!u32 {
    if (files[try descriptor(process, fd)].kind != .terminal) return error.NotTerminal;
    switch (request) {
        0x5401 => @memcpy(try process.space.bytes(address, termios.len, true), &termios),
        0x5402...0x5404 => {
            try checkTermiosChange(process);
            const bytes = try process.space.bytes(address, termios.len, false);
            setTermios(bytes[0..termios.len].*, request == 0x5404);
        },
        0x5405 => {
            const bytes = try process.space.bytes(address, 18, true);
            @memset(bytes, 0);
            for (0..4) |index| @memcpy(bytes[index * 2 ..][0..2], termios[index * 4 ..][0..2]);
            @memcpy(bytes[8..17], termios[16..25]);
        },
        0x5406...0x5408 => {
            try checkTermiosChange(process);
            const bytes = try process.space.bytes(address, 18, false);
            var updated = termios;
            for (0..4) |index| @memcpy(updated[index * 4 ..][0..2], bytes[index * 2 ..][0..2]);
            @memcpy(updated[16..25], bytes[8..17]);
            setTermios(updated, request == 0x5408);
        },
        0x5409 => {},
        0x540a => switch (address) {
            0 => terminal_stopped = true,
            1 => terminal_stopped = false,
            2, 3 => {
                const control = termios[if (address == 2) 26 else 25];
                if (control != 0) serial.writeByte(control);
            },
            else => return error.InvalidArgument,
        },
        0x540b => switch (address) {
            0, 2 => terminal_input = .{},
            1 => {},
            else => return error.InvalidArgument,
        },
        0x540f => aout.putWord(try process.space.bytes(address, 4, true), 0, terminal_group),
        0x5410 => {
            if (!process.controlling_terminal or process.session != terminal_session) return error.NotTerminal;
            const group = aout.word(try process.space.bytes(address, 4, false), 0);
            if (group == 0 or group > std.math.maxInt(i32)) return error.InvalidArgument;
            for (&processes) |*other| {
                if (isLive(other) and other.session == process.session and other.group == group) {
                    terminal_group = group;
                    return 0;
                }
            }
            return error.PermissionDenied;
        },
        0x5411 => aout.putWord(try process.space.bytes(address, 4, true), 0, 0),
        0x541b => aout.putWord(try process.space.bytes(address, 4, true), 0, @intCast(terminal_input.count)),
        else => return error.InvalidArgument,
    }
    return 0;
}

fn setTermios(updated: @TypeOf(termios), flush: bool) void {
    const was_canonical = aout.word(&termios, 12) & 2 != 0;
    termios = updated;
    const canonical = aout.word(&termios, 12) & 2 != 0;
    if (flush) terminal_input = .{} else if (canonical != was_canonical) terminal_input.modeChanged(canonical);
    if (aout.word(&termios, 0) & 0o2000 == 0) terminal_stopped = false;
}

fn times(process: *const Process, destination: u32) Error!u32 {
    if (destination != 0) {
        const output = try process.space.bytes(destination, 16, true);
        const data = process.accounting;
        for ([_]u32{ data.user, data.system, data.child_user, data.child_system }, 0..) |value, index|
            aout.putWord(output, index * 4, value);
    }
    return @truncate(sched.ticks());
}

fn uname(process: *const Process, destination: u32) Error!u32 {
    if (destination == 0) return error.InvalidPointer;
    const bytes = try process.space.bytes(destination, 45, true);
    @memset(bytes, 0);
    for ([_][]const u8{ "Linux", &hostname, "0", "0.12", "i386" }, 0..) |text, index|
        @memcpy(bytes[index * 9 ..][0..text.len], text);
    return 0;
}

fn setHostname(process: *const Process, source: u32, length: u32) Error!u32 {
    try process.requireRoot();
    if (length >= hostname.len) return error.InvalidArgument;
    var updated: @TypeOf(hostname) = @splat(0);
    if (length != 0) {
        if (source == 0) return error.InvalidPointer;
        const bytes = std.mem.sliceTo(try process.space.bytes(source, length, false), 0);
        @memcpy(updated[0..bytes.len], bytes);
    }
    hostname = updated;
    return 0;
}

fn supplementaryGroups(process: *Process, count: i32, address: u32, set: bool) Error!u32 {
    if (set) try process.requireRoot();
    if (count < 0) return error.InvalidArgument;
    const size: u32 = @intCast(count);
    if (set) {
        if (size > process.groups.len) return error.InvalidArgument;
        if (size != 0) {
            const bytes = try process.space.bytes(address, size * 2, false);
            for (process.groups[0..size], 0..) |*group_id, index|
                group_id.* = std.mem.readInt(u16, bytes[index * 2 ..][0..2], .little);
        }
        process.group_count = @intCast(size);
        return 0;
    }
    const used = process.group_count;
    if (size != 0) {
        if (size < used) return error.InvalidArgument;
        if (used != 0) {
            const bytes = try process.space.bytes(address, @as(u32, used) * 2, true);
            for (process.groups[0..used], 0..) |group_id, index|
                std.mem.writeInt(u16, bytes[index * 2 ..][0..2], group_id, .little);
        }
    }
    return used;
}

fn resourceLimit(process: *Process, index: u32, address: u32, set: bool) Error!u32 {
    if (index >= process.resource_limits.len) return error.InvalidArgument;
    if (address == 0) return error.InvalidPointer;
    const bytes = try process.space.bytes(address, 8, !set);
    const limit = &process.resource_limits[index];
    if (set) {
        const soft = aout.word(bytes, 0);
        const hard = aout.word(bytes, 4);
        if (soft > hard or hard > 0x7fffffff) return error.InvalidArgument;
        if (hard > limit.hard) try process.requireRoot();
        limit.* = .{ .soft = soft, .hard = hard };
    } else {
        aout.putWord(bytes, 0, limit.soft);
        aout.putWord(bytes, 4, limit.hard);
    }
    return 0;
}

fn getResourceUsage(process: *const Process, who: i32, address: u32) Error!u32 {
    const data = process.accounting;
    const usage = switch (who) {
        0 => [2]u32{ data.user, data.system },
        -1 => [2]u32{ data.child_user, data.child_system },
        else => return error.InvalidArgument,
    };
    if (address == 0) return error.InvalidPointer;
    const bytes = try process.space.bytes(address, 72, true);
    @memset(bytes, 0);
    for (usage, 0..) |ticks, index| {
        aout.putWord(bytes, index * 8, ticks / sched.HZ);
        aout.putWord(bytes, index * 8 + 4, (ticks % sched.HZ) * sched.tick_us);
    }
    return 0;
}

fn getTimeOfDay(process: *const Process, time: u32, zone: u32) Error!u32 {
    if (time != 0) {
        const bytes = try process.space.bytes(time, 8, true);
        const micros = sched.wallMicros();
        aout.putWord(bytes, 0, @truncate(@as(u64, @bitCast(@divFloor(micros, 1_000_000)))));
        aout.putWord(bytes, 4, @intCast(@mod(micros, 1_000_000)));
    }
    if (zone != 0) {
        const bytes = try process.space.bytes(zone, 8, true);
        const settings = timezone orelse [2]u32{ 0, 0 };
        aout.putWord(bytes, 0, settings[0]);
        aout.putWord(bytes, 4, settings[1]);
    }
    return 0;
}

fn setTimeOfDay(process: *const Process, time: u32, zone: u32) Error!u32 {
    try process.requireRoot();
    const updated_zone = if (zone != 0) blk: {
        const bytes = try process.space.bytes(zone, 8, false);
        break :blk [2]u32{ aout.word(bytes, 0), aout.word(bytes, 4) };
    } else null;
    if (time != 0) {
        const bytes = try process.space.bytes(time, 8, false);
        const microseconds = aout.word(bytes, 4);
        if (microseconds >= 1_000_000) return error.InvalidArgument;
        sched.setWallTime(@bitCast(aout.word(bytes, 0)), @intCast(microseconds));
    }
    if (updated_zone) |settings| {
        if (timezone == null and time == 0) {
            const minutes: i32 = @bitCast(settings[0]);
            sched.adjustWallTime(@as(i64, minutes) * 60 * 1_000_000);
        }
        timezone = settings;
    }
    return 0;
}

fn select(process: *Process, address: u32) Error!u32 {
    if (address == 0) return error.InvalidPointer;
    const args = try process.space.bytes(address, 20, false);
    const nfds = aout.word(args, 0);
    if (nfds > process.fds.len) return error.InvalidArgument;
    const mask = (@as(u32, 1) << @as(u5, @intCast(nfds))) - 1;
    const read_ptr = aout.word(args, 4);
    const write_ptr = aout.word(args, 8);
    const except_ptr = aout.word(args, 12);
    const time_ptr = aout.word(args, 16);
    const read_set = if (read_ptr != 0) try process.space.bytes(read_ptr, 4, true) else null;
    const write_set = if (write_ptr != 0) try process.space.bytes(write_ptr, 4, true) else null;
    const except_set = if (except_ptr != 0) try process.space.bytes(except_ptr, 4, true) else null;
    const input = if (read_set) |bytes| aout.word(bytes, 0) & mask else 0;
    const output = if (write_set) |bytes| aout.word(bytes, 0) & mask else 0;
    const exceptions = if (except_set) |bytes| aout.word(bytes, 0) & mask else 0;
    const now = sched.ticks();
    const tick_us = 1_000_000 / sched.HZ;
    const time = if (time_ptr != 0) try process.space.bytes(time_ptr, 8, true) else null;
    if (time) |bytes| {
        if (process.timeout == null) {
            const seconds = aout.word(bytes, 0);
            const micros = aout.word(bytes, 4);
            if (seconds > std.math.maxInt(i32) or micros >= 1_000_000) return error.InvalidArgument;
            process.timeout = now + @as(u64, seconds) * sched.HZ + (micros + tick_us - 1) / tick_us;
        }
    }
    var ready_in: u32 = 0;
    var ready_out: u32 = 0;
    var ready_except: u32 = 0;
    for (0..nfds) |index| {
        const bit = fdBit(@intCast(index));
        if ((input | output | exceptions) & bit == 0) continue;
        const file = files[try descriptor(process, @intCast(index))];
        switch (file.kind) {
            .terminal => {
                if (terminal_input.ready != 0) ready_in |= input & bit;
                if (!terminal_stopped) ready_out |= output & bit;
            },
            .pipe_reader, .pipe_writer => |pipe_index| {
                const pipe = &pipes[pipe_index];
                if (pipe.size != 0) ready_in |= input & bit;
                if (pipe.size != pipe.data.len) ready_out |= output & bit;
                if (!pipe.readers or !pipe.writers) ready_except |= exceptions & bit;
            },
            .inode => |node| {
                const inode = try namespace.inode(node);
                if (inode.mode & 0o170000 != 0o010000) return error.BadDescriptor;
            },
            .null_device => {},
            .block => return error.BadDescriptor,
        }
    }
    const count: u32 = @popCount(ready_in) + @as(u32, @popCount(ready_out)) + @as(u32, @popCount(ready_except));
    if (count == 0 and (process.timeout == null or now < process.timeout.?)) return error.WouldBlock;
    if (read_set) |bytes| aout.putWord(bytes, 0, ready_in);
    if (write_set) |bytes| aout.putWord(bytes, 0, ready_out);
    if (except_set) |bytes| aout.putWord(bytes, 0, ready_except);
    if (time) |bytes| {
        const remaining = process.timeout.? -| now;
        aout.putWord(bytes, 0, @intCast(remaining / sched.HZ));
        aout.putWord(bytes, 4, @intCast((remaining % sched.HZ) * tick_us));
    }
    return count;
}

fn power(process: *const Process, magic: u32, second: u32, command: u32) Error!u32 {
    try process.requireRoot();
    if (magic != 0xfee1dead or second != 0x28121969) return error.InvalidArgument;
    if (command != 0x01234567 and command != 0x4321fedc) return error.InvalidArgument;
    try ata.sync();
    switch (command) {
        0x01234567 => serial.out(0xcf9, 0x06),
        0x4321fedc => asm volatile ("outw %%ax, %%dx"
            :
            : [value] "{ax}" (@as(u16, 0x2000)),
              [port] "{dx}" (@as(u16, 0x604)),
        ),
        else => return error.InvalidArgument,
    }
    return 0;
}
