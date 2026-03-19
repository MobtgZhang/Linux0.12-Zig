//! 字符分类（对应原 Linux 0.12 lib/ctype.c）

pub fn isdigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

pub fn isspace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C;
}

pub fn isalpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

pub fn isalnum(c: u8) bool {
    return isalpha(c) or isdigit(c);
}

pub fn isupper(c: u8) bool {
    return c >= 'A' and c <= 'Z';
}

pub fn islower(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

pub fn toupper(c: u8) u8 {
    if (c >= 'a' and c <= 'z') return c - 0x20;
    return c;
}

pub fn tolower(c: u8) u8 {
    if (c >= 'A' and c <= 'Z') return c + 0x20;
    return c;
}
