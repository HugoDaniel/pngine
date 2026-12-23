//! Compile diagnostics sink for the SJON frontend.
//!
//! Lifted out of `Emitter.zig` because it is the frontend's *published* error
//! type, not emitter internals: `wasm_compiler.zig` (the editor's WASM entry)
//! and `cli/validate.zig` both hold a `Diag` and read nothing else from the
//! emitter, yet importing it dragged in the whole ~5,900-line walk.
//!
//! `Emitter.Diag` and `Compiler.Diag` remain as re-exports, so every existing
//! call site — and the negative-test suite that asserts on domains and entry
//! shapes — is untouched by the move.
//!
//! ## Invariants
//! - Freestanding-safe: fixed capacity, one packed message arena, NO heap. The
//!   editor's WASM build depends on this.
//! - Overflow is surfaced (`dropped`), never a silent cap.

const std = @import("std");

/// Sink for domain-labeled compile diagnostics — two overlaid views:
///
///  1. **First-writer headline** (`.set`/`.message()`/`.domain`). The DEEPEST,
///     most-specific Emitter check that fires first wins this slot. The CLI human
///     output + the WASM `error_buffer` read it so the editor can say "WGSL error
///     in shader 'X': …" instead of the opaque error-class string. A SJON-
///     structural reject is resolved earlier (in `Host.validateDocument`, before
///     the Emitter) and DOES NOT touch this headline — so `.set` stays false for
///     structural rejects, keeping "WGSL ⇒ .wgsl, SJON ⇒ .sjon" honest and the
///     negative-test invariant (`!diag.set` for a schema reject) intact.
///
///  2. **Collect-all list** (`entries`) — every reported diagnostic, structured
///     (severity + optional 1-based line/col + optional code/shader) for the JSON
///     squiggle channel (`writeJson`). Fed by BOTH the Emitter's `report()` (as an
///     UNLOCATED entry — its span lands in R2b) and `addLocated()` (the SJON
///     structural stream, which already carries real spans). Freestanding-safe:
///     fixed capacity, one packed message arena, NO heap. Overflow bumps
///     `dropped` (surfaced, never a silent cap).
///
/// Null on the golden/parity paths (unused there).
pub const Diag = struct {
    // ---- First-writer headline (unchanged public surface) ----
    /// The failing domain. Meaningful only when `set`.
    domain: Domain = .sjon,
    /// Length of the captured headline message in `buf`.
    len: usize = 0,
    /// True once an Emitter check has reported — first (deepest) writer wins.
    set: bool = false,
    /// Inline headline storage — one line is far under 512 bytes; an over-long
    /// message is truncated cleanly (no heap, freestanding-safe).
    buf: [512]u8 = undefined,

    // ---- Collect-all list (R2 diagnostics infrastructure) ----
    entries: [MAX_ENTRIES]Entry = undefined,
    count: u32 = 0,
    arena: [ARENA_BYTES]u8 = undefined,
    arena_len: u32 = 0,
    /// Diagnostics dropped on capacity/arena overflow (surfaced, not silent).
    dropped: u32 = 0,
    /// Advisories deliberately NOT reported, because they are findings about an
    /// imported library rather than about this document (see the emitter's
    /// `warnAssembledDiagnostic`). Counted rather than discarded: "silent by
    /// default" is the point, "invisible" is not, so `validate --verbose` and
    /// the `--json` envelope can both say how many there were.
    suppressed: u32 = 0,

    pub const Domain = enum { sjon, wgsl };
    pub const Severity = enum { err, warning };
    pub const MAX_ENTRIES = 64;
    pub const ARENA_BYTES = 16 * 1024;

    /// Where `intern` put a string: `len == 0` when the arena had no room.
    const Interned = struct { off: u32, len: u32 };

    /// A resolved 1-based source location handed to `reportAt` (the Emitter
    /// cross-validation checks in R2b). `end_line == 0` marks a point diagnostic.
    /// The Emitter's `locate` produces these from a `tree.spanOf` byte span,
    /// rebased into user coordinates; a WGSL-internal check passes shader-relative
    /// line/col directly (paired with a `shader` tag that routes to the WGSL view).
    pub const Located = struct {
        line: u32,
        col: u32,
        end_line: u32 = 0,
        end_col: u32 = 0,
        /// The FILE `line`/`col` are relative to, when they are not relative to
        /// the document. Empty for the ordinary case, which is every position
        /// the author can see in their own source.
        ///
        /// A `(wgsl :file …)` fragment's text lives outside the document, so a
        /// finding in it has a real position that is real *somewhere else*.
        /// An advisory on a successful compile has no headline to fall back to,
        /// so dropping it means `--strict` can exit 1 with an empty
        /// `diagnostics` array; an ERROR had a headline, but dropping its
        /// location still lost what the human message carries. Carrying the
        /// path keeps both entries and keeps them honest.
        file: []const u8 = "",
    };

    /// One collected diagnostic. `line == 0` means UNLOCATED — surfaced via the
    /// headline/`error_buffer`, omitted from the JSON squiggle channel (an Emitter
    /// cross-validation message keeps `line == 0` until R2b threads its span). All
    /// text (message/code/shader) is copied into `arena` — the source `[]const u8`
    /// may be borrowed from a to-be-freed validation arena, so it cannot be
    /// referenced later.
    pub const Entry = struct {
        domain: Domain,
        severity: Severity,
        line: u32 = 0, // 1-based; 0 == unlocated
        col: u32 = 0, // 1-based
        end_line: u32 = 0, // 0 == point diagnostic (omit endLine/endColumn)
        end_col: u32 = 0,
        code_off: u32 = 0,
        code_len: u32 = 0, // 0 == absent
        /// A structured field path (`$.dependencies.foo.version`), for a
        /// diagnostic whose evidence is a location in a non-SJON document
        /// (the package manifest). Empty for the ordinary diagnostic.
        path_off: u32 = 0,
        path_len: u32 = 0, // 0 == absent
        shader_off: u32 = 0,
        shader_len: u32 = 0, // 0 == absent (WGSL module name, routes to WGSL view)
        file_off: u32 = 0,
        file_len: u32 = 0, // 0 == absent; when set, line/col are inside THAT file
        /// The file a read-failure diagnostic is ABOUT, as the document spelled
        /// it — distinct from `file`, which is the document the finding is IN.
        /// Absent for every diagnostic that is not about a named file.
        requested_off: u32 = 0,
        requested_len: u32 = 0, // 0 == absent
        msg_off: u32 = 0,
        msg_len: u32 = 0,
    };

    pub fn message(self: *const Diag) []const u8 {
        return self.buf[0..self.len];
    }

    /// Copy `s` into the message arena; returns `(off, len)`. Overflow → len 0
    /// (the field reads as absent) — never partial/garbage.
    fn intern(self: *Diag, s: []const u8) Interned {
        if (s.len == 0) return .{ .off = 0, .len = 0 };
        if (self.arena_len + s.len > ARENA_BYTES) return .{ .off = 0, .len = 0 };
        const off = self.arena_len;
        @memcpy(self.arena[off..][0..s.len], s);
        self.arena_len += @intCast(s.len);
        return .{ .off = off, .len = @intCast(s.len) };
    }

    fn sliceOf(self: *const Diag, off: u32, len: u32) []const u8 {
        return self.arena[off..][0..len];
    }

    fn append(self: *Diag, e: Entry) void {
        std.debug.assert(self.count <= MAX_ENTRIES);
        if (self.count >= MAX_ENTRIES) {
            self.dropped += 1;
            return;
        }
        self.entries[self.count] = e;
        self.count += 1;
    }

    /// Record a domain-tagged headline message with NO source location — the
    /// unlocated, no-shader special case of `reportAt`. First writer wins the
    /// `.message()` headline; the collect-all entry stays `line == 0` (omitted from
    /// the JSON squiggle channel). Signature unchanged so existing call sites — and
    /// the genuinely-unlocatable check (a used-but-unbound binding has no SJON node)
    /// — compile untouched.
    pub fn report(self: *Diag, domain: Domain, comptime fmt: []const u8, args: anytype) void {
        self.reportAt(domain, null, "", fmt, args);
    }

    /// Record a domain-tagged headline message WITH an optional source location
    /// (the R2b Emitter cross-validation checks). Same first-writer headline as
    /// `report` (the CLI human line + WASM `error_buffer` read `.message()`), plus a
    /// collect-all entry that is LOCATED when `loc` is non-null (→ an editor
    /// squiggle) and carries an optional `shader` tag — a non-empty tag (a WGSL
    /// module name) routes the entry to the editor's WGSL view with shader-relative
    /// line/col; an empty tag squiggles the SJON source at `loc`.
    pub fn reportAt(
        self: *Diag,
        domain: Domain,
        loc: ?Located,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        if (loc) |l| {
            std.debug.assert(l.line >= 1);
            std.debug.assert(l.col >= 1);
        }
        var tmp: [512]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, fmt, args) catch "diagnostic message too long";
        // First-writer headline (unchanged semantics — the deepest check wins).
        if (!self.set) {
            @memcpy(self.buf[0..s.len], s);
            self.len = s.len;
            self.domain = domain;
            self.set = true;
        }
        self.collect(domain, .err, loc, shader, "", "", "", s);
    }

    /// `reportAtCode` for a refusal whose evidence is a FIELD PATH in another
    /// document (a package manifest). The path is composed into the headline
    /// (so the author sees it in both `diagnose`'s stderr fallback and
    /// `validate`'s human line) and interned as a structured `path` in the
    /// JSON diagnostic. `fmt`/`args` are the raw message; the path is appended
    /// once, as `message [path]`, matching the verification suite's
    /// `field 'x' [cases[0]…]` rendering rather than inventing a second shape.
    pub fn reportAtCodePath(
        self: *Diag,
        domain: Domain,
        loc: ?Located,
        code: []const u8,
        path: []const u8,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        std.debug.assert(code.len > 0);
        std.debug.assert(path.len > 0);
        if (loc) |l| {
            std.debug.assert(l.line >= 1);
            std.debug.assert(l.col >= 1);
        }
        var raw_buf: [1024]u8 = undefined;
        const raw = std.fmt.bufPrint(&raw_buf, fmt, args) catch "diagnostic message too long";
        // `raw` and `path` are bounded at 1,024 and 512; the combined message
        // is at most 1,539. The headline buffer is only 512, so a long pair is
        // truncated there (never past its end) but the collect-all entry keeps
        // the whole message and the structured path.
        var tmp: [1024 + 512 + 8]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{s} [{s}]", .{ raw, path }) catch raw;
        if (!self.set) {
            const n = @min(s.len, self.buf.len);
            @memcpy(self.buf[0..n], s[0..n]);
            self.len = n;
            self.domain = domain;
            self.set = true;
        }
        self.collect(domain, .err, loc, shader, code, "", path, s);
    }

    /// `reportAt` with a stable diagnostic code: the same first-writer headline
    /// and located entry, plus the `code` field the JSON squiggle channel
    /// carries. Codes are short snake_case identifiers owned by the check that
    /// emits them (VGPU-09's one-time `:init` refusals are the first Emitter
    /// checks to carry one); an empty code is the ordinary no-code entry.
    pub fn reportAtCode(
        self: *Diag,
        domain: Domain,
        loc: ?Located,
        code: []const u8,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        self.reportCoded(domain, loc, code, "", shader, fmt, args);
    }

    /// A coded finding's headline and located entry. `requested` is the file
    /// the finding is about, when it is one; it is stored ahead of the entry's
    /// context (shader tag, field path, naming document) so that a sink running
    /// out of room loses context before it loses the path.
    fn reportCoded(
        self: *Diag,
        domain: Domain,
        loc: ?Located,
        code: []const u8,
        requested: []const u8,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        std.debug.assert(code.len > 0);
        if (loc) |l| {
            std.debug.assert(l.line >= 1);
            std.debug.assert(l.col >= 1);
        }
        var tmp: [512]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, fmt, args) catch "diagnostic message too long";
        if (!self.set) {
            @memcpy(self.buf[0..s.len], s);
            self.len = s.len;
            self.domain = domain;
            self.set = true;
        }
        self.collect(domain, .err, loc, shader, code, requested, "", s);
    }

    /// `reportAtCode` for a finding ABOUT a file the document names: the same
    /// headline and located entry, plus the requested path as a structured
    /// `requestedPath` beside the code. A watcher reads where to look without
    /// parsing the message, and the `file` on `loc` (when set) still names the
    /// imported document the naming form was written in.
    pub fn reportAtCodeRequested(
        self: *Diag,
        domain: Domain,
        loc: ?Located,
        code: []const u8,
        requested: []const u8,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        std.debug.assert(requested.len > 0);
        self.reportCoded(domain, loc, code, requested, shader, fmt, args);
    }

    /// Attach `requested` as the structured `requestedPath` of the entry a
    /// reporter appended since `before`. The entry is the one just appended; a
    /// sink that dropped it has nothing to tag, and `dropped` already says so.
    /// Lets any reporter — `reportAtCodePath` included — carry the file its
    /// finding is about. A path the arena has no room for is left out rather
    /// than truncated or refused: the entry keeps its code and its sentence,
    /// and the attempt record still lists the path in full.
    pub fn tagRequested(self: *Diag, before: u32, requested: []const u8) void {
        std.debug.assert(requested.len > 0);
        std.debug.assert(before <= self.count);
        if (self.count == before) return;
        const r = self.intern(requested);
        self.entries[self.count - 1].requested_off = r.off;
        self.entries[self.count - 1].requested_len = r.len;
        std.debug.assert(self.entries[self.count - 1].requested_len <= self.arena_len);
    }

    /// Record a WARNING-severity diagnostic (advisory — the uniform-table
    /// collision/drop notes). Appends a collect-all entry only; NEVER touches
    /// the first-writer headline — `.set`/`.buf` are the ERROR channel
    /// (validate.zig prints `message()` only on failure and the WASM
    /// `error_buffer` reads it as the compile error), so a warning must not
    /// claim it. Surfaces via `writeJson` (`"severity":"warning"`) when located,
    /// and via the caller's own rendering otherwise.
    pub fn warnAt(
        self: *Diag,
        domain: Domain,
        loc: ?Located,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        if (loc) |l| {
            std.debug.assert(l.line >= 1);
            std.debug.assert(l.col >= 1);
        }
        var tmp: [512]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, fmt, args) catch "diagnostic message too long";
        self.collect(domain, .warning, loc, shader, "", "", "", s);
    }

    /// Shared collect-all append for `reportAt`/`warnAt`: intern the formatted
    /// message + shader tag, entry located iff `loc` is present.
    fn collect(self: *Diag, domain: Domain, severity: Severity, loc: ?Located, shader: []const u8, code: []const u8, requested: []const u8, path: []const u8, s: []const u8) void {
        const m = self.intern(s);
        // The arena filled up. An entry whose message did not fit reads to every
        // consumer as a diagnostic with no text — `writeJson` emits
        // `"message":""` and the human loop prints a blank line, both
        // indistinguishable from a well-formed empty one. Count it against
        // `dropped` instead, which is the field that already means "this report
        // is a prefix" and which `--strict` already fails on. The `.buf`
        // headline is a separate fixed buffer, so the first ERROR still has its
        // text however full this arena is (§438).
        if (s.len > 0 and m.len == 0) {
            self.dropped += 1;
            return;
        }
        const c = self.intern(code);
        const r = self.intern(requested);
        const sh = self.intern(shader);
        const p = self.intern(path);
        var e: Entry = .{
            .domain = domain,
            .severity = severity,
            .code_off = c.off,
            .code_len = c.len,
            .path_off = p.off,
            .path_len = p.len,
            .requested_off = r.off,
            .requested_len = r.len,
            .shader_off = sh.off,
            .shader_len = sh.len,
            .msg_off = m.off,
            .msg_len = m.len,
        };
        if (loc) |l| {
            e.line = l.line;
            e.col = l.col;
            e.end_line = l.end_line;
            e.end_col = l.end_col;
            const fl = self.intern(l.file);
            e.file_off = fl.off;
            e.file_len = fl.len;
        }
        self.append(e);
    }

    /// The interned message text of a collect-all `Entry` (structured read surface
    /// for a consumer that walks `entries` directly rather than via `writeJson`).
    pub fn entryMessage(self: *const Diag, e: Entry) []const u8 {
        return self.sliceOf(e.msg_off, e.msg_len);
    }

    /// The interned WGSL-module tag of a collect-all `Entry` (empty when the entry
    /// squiggles the SJON source rather than the WGSL view).
    pub fn entryShader(self: *const Diag, e: Entry) []const u8 {
        return self.sliceOf(e.shader_off, e.shader_len);
    }

    /// The file `Entry.line`/`col` are relative to, or empty when they are
    /// relative to the document (the ordinary case).
    pub fn entryFile(self: *const Diag, e: Entry) []const u8 {
        return self.sliceOf(e.file_off, e.file_len);
    }

    /// The interned diagnostic code of a collect-all `Entry` — the SJON
    /// `Ast.Diagnostic.Code` tag name for a structural entry, empty for an
    /// Emitter-phase one (those carry no code). The read side of what
    /// `writeJson` already emits, for a consumer walking `entries` directly.
    pub fn entryCode(self: *const Diag, e: Entry) []const u8 {
        return self.sliceOf(e.code_off, e.code_len);
    }

    /// The interned field path of a collect-all `Entry` (empty for the
    /// ordinary diagnostic). This is the structured half of what
    /// `reportAtCodePath` puts in the message.
    pub fn entryPath(self: *const Diag, e: Entry) []const u8 {
        return self.sliceOf(e.path_off, e.path_len);
    }

    /// The file a read-failure `Entry` is about (empty for an ordinary
    /// diagnostic). The read side of the JSON channel's `requestedPath`.
    pub fn entryRequested(self: *const Diag, e: Entry) []const u8 {
        return self.sliceOf(e.requested_off, e.requested_len);
    }

    /// Record a LOCATED diagnostic (the SJON structural stream today; the Emitter
    /// checks in R2b). 1-based line/col into the USER source; `end_line == 0` marks
    /// a point diagnostic. Appends to the collect-all list only — does NOT touch
    /// the first-writer headline (structural rejects keep `.set == false`).
    pub fn addLocated(
        self: *Diag,
        domain: Domain,
        severity: Severity,
        line: u32,
        col: u32,
        end_line: u32,
        end_col: u32,
        code: []const u8,
        shader: []const u8,
        msg: []const u8,
    ) void {
        std.debug.assert(line >= 1);
        std.debug.assert(col >= 1);
        const c = self.intern(code);
        const sh = self.intern(shader);
        const m = self.intern(msg);
        self.append(.{
            .domain = domain,
            .severity = severity,
            .line = line,
            .col = col,
            .end_line = end_line,
            .end_col = end_col,
            .code_off = c.off,
            .code_len = c.len,
            .shader_off = sh.off,
            .shader_len = sh.len,
            .msg_off = m.off,
            .msg_len = m.len,
        });
    }

    /// `addLocated` for a position inside a file that is NOT the document — an
    /// imported `.sjon` (05), where `line`/`col` are relative to `file`.
    ///
    /// Separate from `addLocated` rather than a tenth parameter on it, because
    /// almost every caller has no file to name and a defaulted `file` argument
    /// is the kind of slot that gets filled in by accident.
    pub fn addLocatedIn(
        self: *Diag,
        domain: Domain,
        severity: Severity,
        line: u32,
        col: u32,
        end_line: u32,
        end_col: u32,
        code: []const u8,
        shader: []const u8,
        file: []const u8,
        msg: []const u8,
    ) void {
        std.debug.assert(line >= 1);
        std.debug.assert(col >= 1);
        const c = self.intern(code);
        const sh = self.intern(shader);
        const fl = self.intern(file);
        const m = self.intern(msg);
        self.append(.{
            .domain = domain,
            .severity = severity,
            .line = line,
            .col = col,
            .end_line = end_line,
            .end_col = end_col,
            .code_off = c.off,
            .code_len = c.len,
            .shader_off = sh.off,
            .shader_len = sh.len,
            .file_off = fl.off,
            .file_len = fl.len,
            .msg_off = m.off,
            .msg_len = m.len,
        });
    }

    /// 1-based (line, column) of byte `offset` within `source`. Column counts
    /// UTF-8 bytes from the line start (the editor consumes 1-based line/col and
    /// clamps). Bounded scan; an offset past the end clamps to the final position.
    pub fn lineColOf(source: []const u8, offset: u32) struct { line: u32, col: u32 } {
        var line: u32 = 1;
        var col: u32 = 1;
        const end: u32 = @min(offset, @as(u32, @intCast(source.len)));
        var i: u32 = 0;
        while (i < end) : (i += 1) {
            if (source[i] == '\n') {
                line += 1;
                col = 1;
            } else {
                col += 1;
            }
        }
        return .{ .line = line, .col = col };
    }

    /// Serialize the LOCATED collect-all entries as an `InputDiagnostic[]` JSON
    /// array — the editor's codemirror-setup.ts shape: 1-based
    /// `{severity, line, column, endLine?, endColumn?, code?, shader?, message}`.
    /// Unlocated entries (`line == 0`) are omitted (they surface via the headline).
    /// Writes into `out`; returns bytes written, never exceeding `out.len`. On tight
    /// space it degrades to a clean empty array (`[]`) rather than truncated
    /// (invalid) JSON — the editor's `JSON.parse` catch also tolerates it.
    /// The entries `writeJson` drops: the ones with NO source location.
    ///
    /// They are not squiggles and never were — a finding about a WGSL binding
    /// (`@group(0) @binding(3) is beyond the wire cap`) has no SJON node to
    /// point at, and neither does "this module's reflection failed". But they
    /// ARE counted by `validate --strict`, which meant a CI run could exit 1
    /// against `{"status":"ok","diagnostics":[],"dropped":0}` — a failing
    /// command and a clean report with nothing joining them (§438).
    ///
    /// A separate array rather than `line: 0` entries in `diagnostics`, because
    /// an editor walking that array turns each entry into a squiggle and line 0
    /// is not a position. Same object shape minus `line`/`column`.
    pub fn writeJsonUnlocated(self: *const Diag, out: []u8) u32 {
        std.debug.assert(out.len >= 2);
        var w = JsonWriter{ .out = out };
        w.byte('[');
        var first = true;
        var idx: u32 = 0;
        while (idx < self.count) : (idx += 1) {
            const e = self.entries[idx];
            if (e.line != 0) continue; // located → already in `diagnostics`
            if (!first) w.byte(',');
            first = false;
            w.raw("{\"severity\":\"");
            w.raw(if (e.severity == .warning) "warning" else "error");
            w.byte('"');
            if (e.code_len != 0) {
                w.raw(",\"code\":\"");
                w.jsonStr(self.sliceOf(e.code_off, e.code_len));
                w.byte('"');
            }
            if (e.path_len != 0) {
                w.raw(",\"path\":\"");
                w.jsonStr(self.sliceOf(e.path_off, e.path_len));
                w.byte('"');
            }
            if (e.shader_len != 0) {
                w.raw(",\"shader\":\"");
                w.jsonStr(self.sliceOf(e.shader_off, e.shader_len));
                w.byte('"');
            }
            if (e.requested_len != 0) {
                w.raw(",\"requestedPath\":\"");
                w.jsonStr(self.sliceOf(e.requested_off, e.requested_len));
                w.byte('"');
            }
            w.raw(",\"message\":\"");
            w.jsonStr(self.sliceOf(e.msg_off, e.msg_len));
            w.raw("\"}");
        }
        w.byte(']');
        if (w.overflowed) {
            out[0] = '[';
            out[1] = ']';
            return 2;
        }
        return w.pos;
    }

    pub fn writeJson(self: *const Diag, out: []u8) u32 {
        std.debug.assert(out.len >= 2);
        var w = JsonWriter{ .out = out };
        w.byte('[');
        var first = true;
        var idx: u32 = 0;
        while (idx < self.count) : (idx += 1) {
            const e = self.entries[idx];
            if (e.line == 0) continue; // unlocated → not a squiggle
            if (!first) w.byte(',');
            first = false;
            w.raw("{\"severity\":\"");
            w.raw(if (e.severity == .warning) "warning" else "error");
            w.raw("\",\"line\":");
            w.num(e.line);
            w.raw(",\"column\":");
            w.num(e.col);
            if (e.end_line != 0) {
                w.raw(",\"endLine\":");
                w.num(e.end_line);
                w.raw(",\"endColumn\":");
                w.num(e.end_col);
            }
            if (e.code_len != 0) {
                w.raw(",\"code\":\"");
                w.jsonStr(self.sliceOf(e.code_off, e.code_len));
                w.byte('"');
            }
            if (e.path_len != 0) {
                w.raw(",\"path\":\"");
                w.jsonStr(self.sliceOf(e.path_off, e.path_len));
                w.byte('"');
            }
            if (e.shader_len != 0) {
                w.raw(",\"shader\":\"");
                w.jsonStr(self.sliceOf(e.shader_off, e.shader_len));
                w.byte('"');
            }
            if (e.file_len != 0) {
                w.raw(",\"file\":\"");
                w.jsonStr(self.sliceOf(e.file_off, e.file_len));
                w.byte('"');
            }
            if (e.requested_len != 0) {
                w.raw(",\"requestedPath\":\"");
                w.jsonStr(self.sliceOf(e.requested_off, e.requested_len));
                w.byte('"');
            }
            w.raw(",\"message\":\"");
            w.jsonStr(self.sliceOf(e.msg_off, e.msg_len));
            w.raw("\"}");
        }
        w.byte(']');
        if (w.overflowed) {
            out[0] = '[';
            out[1] = ']';
            return 2;
        }
        return w.pos;
    }

    /// Bounded JSON emitter over a fixed `out` buffer. Never writes past `out.len`;
    /// records `overflowed` so `writeJson` can fall back to a valid empty array.
    const JsonWriter = struct {
        out: []u8,
        pos: u32 = 0,
        overflowed: bool = false,

        fn byte(self: *JsonWriter, c: u8) void {
            if (self.pos < self.out.len) {
                self.out[self.pos] = c;
                self.pos += 1;
            } else self.overflowed = true;
        }
        fn raw(self: *JsonWriter, s: []const u8) void {
            for (s) |c| self.byte(c);
        }
        fn num(self: *JsonWriter, n: u32) void {
            var b: [10]u8 = undefined;
            // A value, not a message: emitting nothing here would produce
            // `"line":` — invalid JSON, indistinguishable from a parser bug on
            // the reading side. The buffer is exactly wide enough.
            const s = std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable; // u32 max is 10 digits
            self.raw(s);
        }
        fn jsonStr(self: *JsonWriter, s: []const u8) void {
            for (s) |c| switch (c) {
                '"' => self.raw("\\\""),
                '\\' => self.raw("\\\\"),
                '\n' => self.raw("\\n"),
                '\r' => self.raw("\\r"),
                '\t' => self.raw("\\t"),
                else => if (c < 0x20) {
                    var b: [8]u8 = undefined;
                    const esc = std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch unreachable; // "\\u00XX" is 6 chars
                    self.raw(esc);
                } else self.byte(c),
            };
        }
    };
};
