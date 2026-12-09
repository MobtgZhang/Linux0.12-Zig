const std = @import("std");
const vfs = @import("vfs.zig");

pub const Identity = struct {
    uid: u16 = 0,
    gid: u16 = 0,
    groups: []const u16 = &.{},

    pub fn allows(self: Identity, inode: vfs.Inode, mask: u3) bool {
        const shift: u4 = if (inode.uid == self.uid) 6 else if (inode.gid == self.gid or std.mem.indexOfScalar(u16, self.groups, inode.gid) != null) 3 else 0;
        return ((inode.mode >> shift) & mask == mask) or self.uid == 0;
    }
};

pub const Namespace = struct {
    root: vfs.Minix,
    data: ?Mount = null,

    pub const Mount = struct { fs: vfs.Minix, point: vfs.Node };
    pub const Parent = struct { dir: vfs.Inode, name: []const u8 };
    pub const Error = vfs.Error || error{AccessDenied};
    pub const Path = struct {
        root: vfs.Node = .{},
        cwd: vfs.Node = .{},
        identity: Identity = .{},
    };

    pub fn filesystem(self: Namespace, volume: vfs.Volume) vfs.Minix {
        return switch (volume) {
            .root => self.root,
            .data => self.data.?.fs,
        };
    }

    pub fn inode(self: Namespace, node: vfs.Node) vfs.Error!vfs.Inode {
        return self.filesystem(node.volume).inode(node.number);
    }

    pub fn resolve(self: Namespace, start: Path, path: []const u8, follow: bool) Error!vfs.Inode {
        var remaining_links: usize = 8;
        return self.resolvePath(start, path, follow, &remaining_links);
    }

    fn resolvePath(self: Namespace, start: Path, path: []const u8, follow: bool, remaining_links: *usize) Error!vfs.Inode {
        if (path.len == 0) return error.NotFound;
        const must_be_directory = path[path.len - 1] == '/';
        var dir = try self.inode(if (path[0] == '/') start.root else start.cwd);
        var names = std.mem.tokenizeScalar(u8, path, '/');
        while (names.next()) |name| {
            if (!dir.isDirectory()) return error.NotDirectory;
            if (!start.identity.allows(dir, 1)) return error.AccessDenied;
            if (std.mem.eql(u8, name, "..")) {
                if (dir.node().eql(start.root)) continue;
                if (dir.volume == .data and dir.number == vfs.ROOT_INO)
                    dir = try self.inode(self.data.?.point);
            }
            const item = try self.filesystem(dir.volume).lookup(dir, name);
            if (self.data) |mount| {
                if (item.node().eql(mount.point)) {
                    dir = try mount.fs.inode(vfs.ROOT_INO);
                    continue;
                }
            }
            if (item.isSymlink() and (follow or must_be_directory or names.peek() != null)) {
                if (remaining_links.* == 0) return error.SymlinkLoop;
                remaining_links.* -= 1;
                var from = start;
                from.cwd = dir.node();
                dir = try self.resolvePath(from, try self.filesystem(item.volume).linkTarget(item), true, remaining_links);
            } else dir = item;
        }
        if (must_be_directory) {
            if (!dir.isDirectory()) return error.NotDirectory;
            if (!start.identity.allows(dir, 1)) return error.AccessDenied;
        }
        return dir;
    }

    pub fn parent(self: Namespace, start: Path, path_arg: []const u8, directory: bool) Error!Parent {
        const path = if (directory) std.mem.trimEnd(u8, path_arg, "/") else path_arg;
        const split = if (std.mem.lastIndexOfScalar(u8, path, '/')) |index| index + 1 else 0;
        const name = path[split..];
        if (name.len == 0) return error.InvalidName;
        const dir = if (split == 0) try self.inode(start.cwd) else try self.resolve(start, path[0..split], true);
        if (!dir.isDirectory()) return error.NotDirectory;
        if (!start.identity.allows(dir, 3)) return error.AccessDenied;
        return .{ .dir = dir, .name = name };
    }
};
