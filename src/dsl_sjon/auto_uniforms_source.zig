//! Source-level handle reach for `:auto-uniforms`.
//!
//! Reflection's per-entry `resources` list is the primary reach fact for
//! buffers, but it is documented as unreliable for texture/sampler bindings
//! used as sampling-builtin arguments (`src/reflect/wgslender_native.zig`).
//! `:auto-uniforms` cannot emit a bind group missing a reached handle: the
//! group would be incomplete, and the later handle check cannot see a slot
//! nothing bound. So this module answers the same reach question from the WGSL
//! TEXT the emitter ships: the module-scope `@group`/`@binding` handle
//! declarations, cross-checked against the identifiers in the entry point's
//! transitive call graph.
//!
//! ## Why the text, and why this shape
//!
//! A full WGSL parse already happened in wgslender; what it does not expose
//! here is a per-entry handle reach. A declaration scan is safe where a
//! substring probe is not (fragments.zig's `declaresName` documents the same
//! distinction): a module-scope binding declaration is an attribute set
//! followed by `var`, and WGSL has no string literals for a name to hide in.
//! Comments and attribute/template punctuation are stripped by the tokenizer.
//!
//! The reach half deliberately over-approximates in exactly one direction: if
//! the named entry cannot be found in the text (a reflection/minifier naming
//! difference), every handle declared at the group reads as reached. That can
//! only turn a silent omission into a named refusal, never the reverse.
//!
//! Bounded: one pass over the module text. Function bodies are located by brace
//! depth, so a `var` inside a function is never mistaken for a binding.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{OutOfMemory};

/// One handle binding declared at the group.
pub const Handle = struct {
    binding: u8,
    name: []const u8,
    /// "texture" or "sampler" — the word the refusal names.
    kind: []const u8,
};

const TokenKind = enum { ident, number, punct };

const Token = struct {
    kind: TokenKind,
    text: []const u8,
};

const Function = struct {
    name: []const u8,
    /// Token range of the body, braces excluded.
    start: usize,
    end: usize,
};

const Declaration = struct {
    group: u8,
    binding: u8,
    name: []const u8,
    kind: []const u8,
};

/// Handle bindings declared at `group` in `wgsl` that the entry point `entry`
/// reaches (or every one of them when `entry` is empty/unfindable, the
/// conservative direction). Caller frees the returned slice; its strings borrow
/// from `wgsl`.
pub fn reachedHandlesAtGroup(gpa: Allocator, wgsl: []const u8, entry: []const u8, group: u8) Error![]Handle {
    var tokens = try tokenize(gpa, wgsl);
    defer tokens.deinit(gpa);

    var decls: std.ArrayListUnmanaged(Declaration) = .empty;
    defer decls.deinit(gpa);
    var funcs: std.ArrayListUnmanaged(Function) = .empty;
    defer funcs.deinit(gpa);

    var depth: u32 = 0;
    var pending_fn: ?[]const u8 = null;
    var running_fn: ?Function = null;
    var attr_group: ?u8 = null;
    var attr_binding: ?u8 = null;
    var i: usize = 0;
    while (i < tokens.items.len) {
        const tok = tokens.items[i];
        if (eq(tok.text, "{")) {
            if (depth == 0) {
                if (pending_fn) |name| {
                    running_fn = .{ .name = name, .start = i + 1, .end = i + 1 };
                    pending_fn = null;
                }
            }
            depth += 1;
            i += 1;
            continue;
        }
        if (eq(tok.text, "}")) {
            if (depth > 0) {
                depth -= 1;
                if (depth == 0) {
                    if (running_fn) |*f| {
                        f.end = i;
                        try funcs.append(gpa, f.*);
                        running_fn = null;
                    }
                }
            }
            i += 1;
            continue;
        }
        if (depth != 0) {
            i += 1;
            continue;
        }
        if (eq(tok.text, ";")) {
            attr_group = null;
            attr_binding = null;
            pending_fn = null;
            i += 1;
            continue;
        }
        if (eq(tok.text, "@")) {
            if (i + 1 < tokens.items.len and tokens.items[i + 1].kind == .ident) {
                const attr_name = tokens.items[i + 1].text;
                const j = i + 2;
                if (j < tokens.items.len and eq(tokens.items[j].text, "(")) {
                    // Skip the balanced argument list; only group/binding's
                    // single literal argument is read, and that is a number.
                    var k = j + 1;
                    var nest: u32 = 1;
                    while (k < tokens.items.len and nest > 0) : (k += 1) {
                        if (eq(tokens.items[k].text, "(")) {
                            nest += 1;
                        } else if (eq(tokens.items[k].text, ")")) {
                            nest -= 1;
                        }
                    }
                    if ((eq(attr_name, "group") or eq(attr_name, "binding")) and j + 1 < tokens.items.len) {
                        const arg = tokens.items[j + 1];
                        if (arg.kind == .number) {
                            const value = std.fmt.parseInt(u32, arg.text, 10) catch std.fmt.parseInt(u32, arg.text, 0) catch null;
                            if (value) |v| {
                                if (v <= std.math.maxInt(u8)) {
                                    if (eq(attr_name, "group")) attr_group = @intCast(v) else attr_binding = @intCast(v);
                                }
                            }
                        }
                    }
                    i = k;
                    continue;
                }
            }
            i += 1;
            continue;
        }
        if (tok.kind == .ident) {
            if (eq(tok.text, "fn")) {
                if (i + 1 < tokens.items.len and tokens.items[i + 1].kind == .ident) {
                    pending_fn = tokens.items[i + 1].text;
                    i += 2;
                } else {
                    i += 1;
                }
                attr_group = null;
                attr_binding = null;
                continue;
            }
            if (eq(tok.text, "var")) {
                var j = i + 1;
                if (j < tokens.items.len and eq(tokens.items[j].text, "<")) {
                    while (j < tokens.items.len and !eq(tokens.items[j].text, ">")) j += 1;
                    if (j < tokens.items.len) j += 1;
                }
                if (j < tokens.items.len and tokens.items[j].kind == .ident) {
                    const decl_name = tokens.items[j].text;
                    j += 1;
                    if (j < tokens.items.len and eq(tokens.items[j].text, ":")) {
                        j += 1;
                        var is_texture = false;
                        var is_sampler = false;
                        var angle: u32 = 0;
                        while (j < tokens.items.len) : (j += 1) {
                            const tt = tokens.items[j].text;
                            if (eq(tt, "<")) {
                                angle += 1;
                                continue;
                            }
                            if (eq(tt, ">")) {
                                if (angle > 0) angle -= 1;
                                continue;
                            }
                            if (angle == 0 and (eq(tt, ";") or eq(tt, ",") or eq(tt, "="))) break;
                            if (tokens.items[j].kind != .ident) continue;
                            // Only WGSL's handle type spellings start with
                            // `texture_`; a user struct named `textureParams`
                            // is a uniform, not a handle.
                            if (std.mem.startsWith(u8, tt, "texture_")) is_texture = true;
                            if (eq(tt, "sampler") or eq(tt, "sampler_comparison")) is_sampler = true;
                        }
                        if ((is_texture or is_sampler) and attr_group != null and attr_binding != null and attr_group.? == group) {
                            try decls.append(gpa, .{
                                .group = attr_group.?,
                                .binding = attr_binding.?,
                                .name = decl_name,
                                .kind = if (is_texture) "texture" else "sampler",
                            });
                        }
                        // Land on the declaration's `;`; the initializer (if
                        // any) cannot contain one.
                        while (j < tokens.items.len and !eq(tokens.items[j].text, ";")) j += 1;
                        i = j;
                        continue;
                    }
                }
                i = j;
                continue;
            }
            if (isDeclKeyword(tok.text)) {
                attr_group = null;
                attr_binding = null;
            }
        }
        i += 1;
    }

    if (decls.items.len == 0) return &.{};

    var entry_index: ?usize = null;
    if (entry.len > 0) {
        for (funcs.items, 0..) |f, idx| {
            if (eq(f.name, entry)) {
                entry_index = idx;
                break;
            }
        }
    }

    const reached = try gpa.alloc(bool, decls.items.len);
    defer gpa.free(reached);
    @memset(reached, false);
    if (entry_index) |start| {
        var visited = try gpa.alloc(bool, funcs.items.len);
        defer gpa.free(visited);
        @memset(visited, false);
        var queue: std.ArrayListUnmanaged(usize) = .empty;
        defer queue.deinit(gpa);
        visited[start] = true;
        try queue.append(gpa, start);
        var qi: usize = 0;
        while (qi < queue.items.len) : (qi += 1) {
            const f = funcs.items[queue.items[qi]];
            var t = f.start;
            while (t < f.end and t < tokens.items.len) : (t += 1) {
                const id = tokens.items[t];
                if (id.kind != .ident) continue;
                for (decls.items, 0..) |d, di| {
                    if (eq(id.text, d.name)) reached[di] = true;
                }
                for (funcs.items, 0..) |callee, ci| {
                    if (visited[ci] or eq(callee.name, f.name)) continue;
                    if (!eq(id.text, callee.name)) continue;
                    visited[ci] = true;
                    try queue.append(gpa, ci);
                }
            }
        }
    } else {
        // Conservative: the entry could not be located in the text (a
        // reflection/minifier naming difference). Refusing on every declaration
        // at the group can only turn an omission into a named refusal.
        @memset(reached, true);
    }

    var out: std.ArrayListUnmanaged(Handle) = .empty;
    errdefer out.deinit(gpa);
    for (decls.items, 0..) |d, di| {
        if (reached[di]) try out.append(gpa, .{ .binding = d.binding, .name = d.name, .kind = d.kind });
    }
    return out.toOwnedSlice(gpa);
}

fn tokenize(gpa: Allocator, src: []const u8) Error!std.ArrayListUnmanaged(Token) {
    var out: std.ArrayListUnmanaged(Token) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len) {
            if (src[i + 1] == '/') {
                i += 2;
                while (i < src.len and src[i] != '\n') i += 1;
                continue;
            }
            if (src[i + 1] == '*') {
                i += 2;
                var nest: u32 = 1;
                while (i < src.len and nest > 0) {
                    if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '*') {
                        nest += 1;
                        i += 2;
                    } else if (i + 1 < src.len and src[i] == '*' and src[i + 1] == '/') {
                        nest -= 1;
                        i += 2;
                    } else {
                        i += 1;
                    }
                }
                continue;
            }
        }
        if (c == '"') {
            i += 1;
            while (i < src.len and src[i] != '"') {
                if (src[i] == '\\' and i + 1 < src.len) i += 1;
                i += 1;
            }
            if (i < src.len) i += 1;
            continue;
        }
        if (isIdentStart(c)) {
            const start = i;
            i += 1;
            while (i < src.len and isIdentChar(src[i])) i += 1;
            try out.append(gpa, .{ .kind = .ident, .text = src[start..i] });
            continue;
        }
        if (std.ascii.isDigit(c)) {
            const start = i;
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_' or src[i] == '.')) i += 1;
            try out.append(gpa, .{ .kind = .number, .text = src[start..i] });
            continue;
        }
        try out.append(gpa, .{ .kind = .punct, .text = src[i .. i + 1] });
        i += 1;
    }
    return out;
}

fn isDeclKeyword(text: []const u8) bool {
    const keywords = std.StaticStringMap(void).initComptime(.{
        .{"fn"}, .{"struct"}, .{"alias"}, .{"const"}, .{"override"}, .{"let"}, .{"enable"}, .{"requires"},
    });
    return keywords.has(text);
}

/// Is `text` a WGSL identifier token?
fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
