//! 原 Linux 0.12 lib/：内核侧公共例程（字符串、类型、字符分类等）

pub const string = @import("string.zig");
pub const ctype = @import("ctype.zig");
pub const types = @import("types.zig");
