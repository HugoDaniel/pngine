//! Parsed-symbol analysis of ONE WGSL source part.
//!
//! VGPU-13's composition hygiene runs before the whole assembled module can
//! validate: duplicate module-scope names make ordinary whole-module reference
//! resolution unusable for attribution (the scope table keeps the last
//! declaration of a name). The conservative workaround is to parse each part —
//! one fragment's own text, or the root's — on its own. A part has at most one
//! declaration of a spelling (a second one is its own author error, and the
//! parser reports E0101), so every reference it contains is attributable to the
//! declaration the author actually wrote in that part.
//!
//! This file is the seam that keeps wgslender's AST vocabulary inside the
//! `reflect` module. It returns a small, byte-range-based description of the
//! parsed part; the composition policy lives in `dsl_sjon/hygiene.zig`.
//!
//! ## What is collected
//!
//! - Every module-scope declaration's name, kind, symbol flags, declaration
//!   byte offset, and (for `var`) its `@group`/`@binding` values.
//! - Every identifier *reference*: expression identifiers, type identifiers
//!   (including array sizes and attribute argument expressions), member-access
//!   bases, and local declarations' initializers. Member NAMES are deliberately
//!   absent — `a.depth` carries a string, not a symbol, and hygiene never
//!   renames a struct member.
//! - Every identifier token in the part, for candidate-name reservation. This
//!   over-reserves (references as well as declarations), which is safe: it can
//!   only make a generated name longer, never capture a local.
//!
//! The AST is arena-owned; `Analysis.deinit` frees it in one call.

const std = @import("std");
const wgslender = @import("wgslender");
const Ast = wgslender.Ast;
const Lexer = wgslender.Lexer;
const Parser = wgslender.Parser;

const Allocator = std.mem.Allocator;

const Error = error{ OutOfMemory, ParseFailed };

pub const DeclKind = enum {
    function,
    constant,
    override,
    variable,
    @"struct",
    alias,
    other,
};

pub const Decl = struct {
    name: []const u8,
    kind: DeclKind,
    is_entry_point: bool,
    is_api_facing: bool,
    is_external_binding: bool,
    group: ?u32 = null,
    binding: ?u32 = null,
    /// Byte offset of the declared name in the part's own text.
    loc: u32,
};

pub const isValidIdentifier = wgslender.Edits.isValidWgslIdentifier;

pub const Ref = struct {
    name: []const u8,
    start: u32,
    end: u32,
    /// The declaration offset of the symbol this reference resolved to, or
    /// null for an unresolved hole. A local shadow resolves to the local's
    /// offset, so it is distinguishable from the module-scope declaration.
    target_loc: ?u32 = null,
    target_kind: ?DeclKind = null,
};

pub const Analysis = struct {
    arena: std.heap.ArenaAllocator,
    decls: []const Decl,
    refs: []const Ref,
    identifiers: []const []const u8,
    /// The part did not parse cleanly enough to attribute symbols: at least one
    /// parser/visitor error other than E0102 ("use of undeclared identifier").
    /// E0102 is expected for every cross-part hole a fragment leaves open.
    /// A part flagged here keeps the ordinary WGSL diagnostic: hygiene must
    /// never hide a syntax error or a genuine redeclaration.
    syntax_error: bool,

    pub fn deinit(self: *Analysis) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Parse and describe `source`. Never fails on WGSL errors — the parser
/// recovers and the result is flagged instead — except for OutOfMemory.
pub fn analyze(gpa: Allocator, source: []const u8) Error!Analysis {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const src = try arena.allocSentinel(u8, source.len, 0);
    @memcpy(src, source);

    var tokens = try Lexer.tokenize(arena, src);
    var parser = try Parser.init(arena, src, tokens);
    const module = try parser.parse();
    module.absorbInteriors();

    var syntax_error = false;
    for (parser.errors.items) |err| {
        // E0102 is the visitor's "unresolved name". Every fragment that leaves
        // a hole for the root or a sibling produces one and is still a perfectly
        // analyzable part. Anything else is a real parse/scope error whose
        // ordinary diagnostic must win.
        if (!std.mem.eql(u8, err.code, "E0102")) {
            syntax_error = true;
            break;
        }
    }

    var ctx = Context{
        .arena = arena,
        .source = src,
        .symbols = module.symbols.items,
        .decls = .empty,
        .refs = .empty,
        .identifiers = .empty,
    };
    for (module.declarations.items) |decl| try ctx.walkDecl(decl, true);

    const tags = tokens.items(.tag);
    const starts = tokens.items(.start);
    const ends = tokens.items(.end);
    for (tags, starts, ends) |tag, start, end| {
        if (tag != .ident and tag != .reserved_ident) continue;
        if (end <= start or end > src.len) continue;
        try ctx.identifiers.append(arena, src[start..end]);
    }

    // The module's arena storage stays alive with the Analysis; every returned
    // name/slice borrows from it.
    return .{
        .arena = arena_state,
        .decls = try ctx.decls.toOwnedSlice(arena),
        .refs = try ctx.refs.toOwnedSlice(arena),
        .identifiers = try ctx.identifiers.toOwnedSlice(arena),
        .syntax_error = syntax_error,
    };
}

const Context = struct {
    arena: Allocator,
    source: [:0]const u8,
    symbols: []const Ast.Symbol,
    decls: std.ArrayList(Decl),
    refs: std.ArrayList(Ref),
    identifiers: std.ArrayList([]const u8),

    fn walkDecl(self: *Context, decl: Ast.Decl, module_scope: bool) Error!void {
        if (module_scope) try self.recordDecl(decl);
        switch (decl) {
            .@"const" => |d| {
                if (d.typ) |t| try self.walkType(t);
                if (d.initializer) |e| try self.walkExpr(e);
            },
            .override => |d| {
                try self.walkAttrs(d.attributes.items);
                if (d.typ) |t| try self.walkType(t);
                if (d.initializer) |e| try self.walkExpr(e);
            },
            .@"var" => |d| {
                try self.walkAttrs(d.attributes.items);
                if (d.typ) |t| try self.walkType(t);
                if (d.initializer) |e| try self.walkExpr(e);
            },
            .let => |d| {
                if (d.typ) |t| try self.walkType(t);
                if (d.initializer) |e| try self.walkExpr(e);
            },
            .function => |d| {
                try self.walkAttrs(d.attributes.items);
                for (d.parameters.items) |param| {
                    try self.walkAttrs(param.attributes.items);
                    try self.walkType(param.typ);
                }
                if (d.return_type) |t| try self.walkType(t);
                try self.walkAttrs(d.return_attr.items);
                if (d.body) |body| try self.walkCompound(body);
            },
            .@"struct" => |d| {
                for (d.members.items) |member| {
                    try self.walkAttrs(member.attributes.items);
                    try self.walkType(member.typ);
                }
            },
            .alias => |d| try self.walkType(d.typ),
            .const_assert => |d| try self.walkExpr(d.expr),
        }
    }

    fn recordDecl(self: *Context, decl: Ast.Decl) Error!void {
        const ref = decl.nameRef();
        if (!ref.isValid()) return;
        if (ref.index() >= self.symbols.len) return;
        const sym = self.symbols[ref.index()];
        if (sym.original_name.len == 0 or sym.loc + sym.original_name.len > self.source.len) return;

        var d = Decl{
            .name = sym.original_name,
            .kind = kindOf(sym.kind),
            .is_entry_point = sym.flags.is_entry_point,
            .is_api_facing = sym.flags.is_api_facing,
            .is_external_binding = sym.flags.is_external_binding,
            .loc = sym.loc,
        };
        if (decl == .@"var") {
            d.group = attributeInt(decl.@"var".attributes.items, "group");
            d.binding = attributeInt(decl.@"var".attributes.items, "binding");
        }
        try self.decls.append(self.arena, d);
    }

    fn walkAttrs(self: *Context, attrs: []const Ast.Attribute) Error!void {
        for (attrs) |attr| {
            if (!Ast.attributeArgsResolveSymbols(attr.name)) continue;
            for (attr.args.items) |arg| try self.walkExpr(arg);
        }
    }

    fn walkType(self: *Context, typ: Ast.Type) Error!void {
        switch (typ) {
            .ident => |t| try self.addRef(t.name, t.loc, t.ref),
            .vec => |t| if (t.elem_type) |et| try self.walkType(et),
            .mat => |t| if (t.elem_type) |et| try self.walkType(et),
            .array => |t| {
                if (t.elem_type) |et| try self.walkType(et);
                if (t.size) |sz| try self.walkExpr(sz);
            },
            .ptr => |t| try self.walkType(t.elem_type),
            .atomic => |t| try self.walkType(t.elem_type),
            .sampler, .texture => {},
        }
    }

    fn walkCompound(self: *Context, compound: *const Ast.CompoundStmt) Error!void {
        for (compound.stmts.items) |stmt| try self.walkStmt(stmt);
    }

    fn walkStmt(self: *Context, stmt: Ast.Stmt) Error!void {
        switch (stmt) {
            .compound => |s| try self.walkCompound(s),
            .@"return" => |s| if (s.value) |v| try self.walkExpr(v),
            .@"if" => |s| {
                try self.walkExpr(s.condition);
                try self.walkCompound(s.body);
                if (s.else_branch) |eb| try self.walkStmt(eb);
            },
            .@"switch" => |s| {
                try self.walkExpr(s.expr);
                for (s.cases.items) |case| {
                    for (case.selectors.items) |sel| try self.walkExpr(sel);
                    try self.walkCompound(case.body);
                }
            },
            .@"for" => |s| {
                if (s.init_stmt) |init_s| try self.walkStmt(init_s);
                if (s.condition) |cond| try self.walkExpr(cond);
                if (s.update) |upd| try self.walkStmt(upd);
                try self.walkCompound(s.body);
            },
            .@"while" => |s| {
                try self.walkExpr(s.condition);
                try self.walkCompound(s.body);
            },
            .loop => |s| {
                try self.walkCompound(s.body);
                if (s.continuing) |cont| try self.walkCompound(cont);
            },
            .assign => |s| {
                try self.walkExpr(s.left);
                try self.walkExpr(s.right);
            },
            .phony => |s| try self.walkExpr(s.expr),
            .incr_decr => |s| try self.walkExpr(s.expr),
            .call => |s| try self.walkExpr(.{ .call = s.call }),
            .decl => |s| try self.walkDecl(s.decl, false),
            .@"break", .@"continue", .discard => {},
            .break_if => |s| try self.walkExpr(s.condition),
        }
    }

    fn walkExpr(self: *Context, expr: Ast.Expr) Error!void {
        switch (expr) {
            .ident => |e| try self.addRef(e.name, e.loc, e.ref),
            .member => |e| try self.walkExpr(e.base),
            .call => |e| {
                if (e.func) |f| try self.walkExpr(f);
                if (e.template_type) |t| try self.walkType(t);
                for (e.args.items) |arg| try self.walkExpr(arg);
            },
            .binary => |e| {
                try self.walkExpr(e.left);
                try self.walkExpr(e.right);
            },
            .unary => |e| try self.walkExpr(e.operand),
            .index => |e| {
                try self.walkExpr(e.base);
                try self.walkExpr(e.idx);
            },
            .paren => |e| try self.walkExpr(e.expr),
            .literal => {},
        }
    }

    fn addRef(self: *Context, name: []const u8, loc: u32, ref: Ast.SymbolIndex) Error!void {
        if (name.len == 0 or loc == 0) return;
        const end = loc + @as(u32, @intCast(name.len));
        if (end > self.source.len) return;
        var r = Ref{ .name = name, .start = loc, .end = end };
        if (ref.isValid() and ref.index() < self.symbols.len) {
            const sym = self.symbols[ref.index()];
            if (sym.loc + sym.original_name.len <= self.source.len) {
                r.target_loc = sym.loc;
                r.target_kind = kindOf(sym.kind);
            }
        }
        try self.refs.append(self.arena, r);
    }
};

fn kindOf(kind: Ast.Symbol.Kind) DeclKind {
    return switch (kind) {
        .function => .function,
        .@"const" => .constant,
        .override => .override,
        .@"var" => .variable,
        .@"struct" => .@"struct",
        .alias => .alias,
        else => .other,
    };
}

fn attributeInt(attrs: []const Ast.Attribute, name: []const u8) ?u32 {
    for (attrs) |attr| {
        if (!std.mem.eql(u8, attr.name, name)) continue;
        if (attr.args.items.len == 0) return null;
        const expr = attr.args.items[0];
        if (expr != .literal) return null;
        return std.fmt.parseInt(u32, expr.literal.value, 10) catch null;
    }
    return null;
}

// ============================================================================
// Tests
// ============================================================================
