//! Host-neutral spellings for shareable evidence.
//!
//! A report may travel outside the checkout. Absolute paths name the machine
//! that produced it, so they are never serialised: a path field becomes
//! `<external>/<basename>` and a free-form message has each absolute path token
//! replaced the same way. Relative paths are already shareable and pass
//! through untouched. When only a descriptor is knowable, the surrounding
//! finding still carries the refusal reason.
//!
//! This is the Zig-side counterpart of the capability-refusal gate's
//! `<tmp>`/`<repo>` substitution: one spelling for every host root, with the
//! local directory removed rather than guessed.

const std = @import("std");
const Allocator = std.mem.Allocator;

fn isAbsoluteLike(raw: []const u8) bool {
    if (raw.len == 0) return false;
    if (std.fs.path.isAbsolute(raw)) return true;
    if (std.fs.path.isAbsoluteWindows(raw)) return true;
    if (raw[0] == '\\') return true;
    return raw.len >= 2 and raw[1] == ':' and std.ascii.isAlphabetic(raw[0]);
}

/// The final component of a path, ignoring trailing separators. A root or a
/// separator-only spelling has no component.
fn lastComponent(raw: []const u8) []const u8 {
    var end = raw.len;
    while (end > 0 and (raw[end - 1] == '/' or raw[end - 1] == '\\')) end -= 1;
    var start = end;
    while (start > 0 and raw[start - 1] != '/' and raw[start - 1] != '\\') start -= 1;
    return raw[start..end];
}

fn writeDescriptor(writer: *std.Io.Writer, raw: []const u8) !void {
    const base = lastComponent(raw);
    if (base.len == 0) {
        try writer.writeAll("<external>");
        return;
    }
    try writer.writeAll("<external>/");
    try writer.writeAll(base);
}

/// Write a caller-supplied path as shareable text. A relative path is written
/// verbatim; an absolute/drive/UNC/leading-backslash path is reduced to
/// `<external>/<basename>`.
pub fn writePath(writer: *std.Io.Writer, raw: []const u8) !void {
    if (!isAbsoluteLike(raw)) {
        try writer.writeAll(raw);
        return;
    }
    try writeDescriptor(writer, raw);
}

const boundary = " \t\r\n\"'([{=:,;";

fn isPathChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        '.', '_', '-', '~', '/', '\\' => true,
        else => false,
    };
}

/// End of an absolute path token starting at `start`, or null when this
/// position is not the start of one. Windows drive/UNC spellings and POSIX
/// absolute spellings are both recognised; a bare `/` surrounded by prose is
/// not a path.
fn tokenEnd(text: []const u8, start: usize) ?usize {
    if (start > 0 and std.mem.indexOfScalar(u8, boundary, text[start - 1]) == null) return null;
    var at = start;
    if (at + 2 < text.len and std.ascii.isAlphabetic(text[at]) and text[at + 1] == ':' and
        (text[at + 2] == '/' or text[at + 2] == '\\'))
    {
        at += 3;
    } else if (text[at] == '\\' and at + 1 < text.len and text[at + 1] == '\\') {
        at += 2;
    } else if (text[at] == '/' and at + 1 < text.len and isPathChar(text[at + 1])) {
        at += 1;
    } else {
        return null;
    }
    while (at < text.len and isPathChar(text[at])) at += 1;
    return at;
}

/// Write free-form text with every absolute path token replaced by
/// `<external>/<basename>`.
pub fn writeText(writer: *std.Io.Writer, text: []const u8) !void {
    var i: usize = 0;
    var segment_start: usize = 0;
    while (i < text.len) {
        if (tokenEnd(text, i)) |end| {
            try writer.writeAll(text[segment_start..i]);
            try writeDescriptor(writer, text[i..end]);
            i = end;
            segment_start = end;
        } else {
            i += 1;
        }
    }
    try writer.writeAll(text[segment_start..]);
}

/// JSON-quoted `writePath`.
pub fn writeJsonPath(writer: *std.Io.Writer, raw: []const u8) !void {
    if (!isAbsoluteLike(raw)) {
        try std.json.Stringify.value(raw, .{}, writer);
        return;
    }
    const base = lastComponent(raw);
    try writer.writeByte('"');
    if (base.len == 0) {
        try writer.writeAll("<external>");
    } else {
        try writer.writeAll("<external>/");
        try std.json.Stringify.encodeJsonStringChars(base, .{}, writer);
    }
    try writer.writeByte('"');
}

/// JSON-quoted `writeText`.
pub fn writeJsonText(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeByte('"');
    var i: usize = 0;
    var segment_start: usize = 0;
    while (i < text.len) {
        if (tokenEnd(text, i)) |end| {
            try std.json.Stringify.encodeJsonStringChars(text[segment_start..i], .{}, writer);
            const base = lastComponent(text[i..end]);
            try writer.writeAll("<external>/");
            try std.json.Stringify.encodeJsonStringChars(base, .{}, writer);
            i = end;
            segment_start = end;
        } else {
            i += 1;
        }
    }
    try std.json.Stringify.encodeJsonStringChars(text[segment_start..], .{}, writer);
    try writer.writeByte('"');
}

/// Owned shareable spelling of a path, for a finding's message construction.
/// Relative paths borrow `raw`; absolute paths allocate the descriptor.
pub fn pathAlloc(arena: Allocator, raw: []const u8) ![]const u8 {
    if (!isAbsoluteLike(raw)) return raw;
    const base = lastComponent(raw);
    if (base.len == 0) return arena.dupe(u8, "<external>");
    return std.fmt.allocPrint(arena, "<external>/{s}", .{base});
}
