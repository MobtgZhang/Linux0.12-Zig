//! 内核用字符串与内存操作（对应原 Linux 0.12 lib/string.c）

const std = @import("std");

/// 拷贝 n 字节
pub fn memcpy(dest: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        dest[i] = src[i];
    }
    return dest;
}

/// 设置 n 字节为 c
pub fn memset(s: [*]u8, c: u8, n: usize) [*]u8 {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        s[i] = c;
    }
    return s;
}

/// 比较前 n 字节，相等返回 0，否则按字典序返回正/负
pub fn memcmp(s1: [*]const u8, s2: [*]const u8, n: usize) i32 {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const a = s1[i];
        const b = s2[i];
        if (a != b) return @as(i32, a) - @as(i32, b);
    }
    return 0;
}

/// 字符串长度（不含 '\0'）
pub fn strlen(s: [*:0]const u8) usize {
    var n: usize = 0;
    while (s[n] != 0) : (n += 1) {}
    return n;
}

/// 字符串比较
pub fn strcmp(s1: [*:0]const u8, s2: [*:0]const u8) i32 {
    var i: usize = 0;
    while (s1[i] != 0 and s2[i] != 0) : (i += 1) {
        const a = s1[i];
        const b = s2[i];
        if (a != b) return @as(i32, a) - @as(i32, b);
    }
    return @as(i32, s1[i]) - @as(i32, s2[i]);
}

/// 拷贝字符串到 dest（含 '\0'），返回 dest
pub fn strcpy(dest: [*]u8, src: [*:0]const u8) [*]u8 {
    var i: usize = 0;
    while (src[i] != 0) : (i += 1) {
        dest[i] = src[i];
    }
    dest[i] = 0;
    return dest;
}

/// 限定长度拷贝
pub fn strncpy(dest: [*]u8, src: [*:0]const u8, n: usize) [*]u8 {
    var i: usize = 0;
    while (i < n and src[i] != 0) : (i += 1) {
        dest[i] = src[i];
    }
    while (i < n) : (i += 1) {
        dest[i] = 0;
    }
    return dest;
}
