//! Selection facts: the compile-time/payload facts that choose a capability
//! sub-class owning no opcode of its own.
//!
//! VGPU-02's registry rows are usually reached by an emitted opcode. Some
//! sub-classes are not: the same opcode carries both the supported base form
//! and a narrower form the surface may refuse, and only the fact that SELECTED
//! the narrow form distinguishes them (or the fact is a payload cardinality
//! with no opcode at all). The compiler knows the fact while it walks the
//! forms; the payload reader can re-derive it from the instruction stream (the
//! fact is encoded in the operands/descriptors, never in a new opcode or wire
//! field).
//!
//! This enum is the one closed set both sides spell. `capabilities.zig` maps a
//! fact to the requirement row whose cell it governs; `dsl_sjon/Emitter.zig`
//! records it in `Compiler.CompileInfo`; `cli/inspect/executor.zig` re-derives
//! it from the payload. It lives in the `types` module because both the
//! compiler module and the library/CLI modules import that one instance.

const std = @import("std");

pub const SelectionFact = enum {
    /// The `write-buffer` whose `:data` source is the 20-byte
    /// `pngine-frame-inputs` block (emitted as `write_time_uniform` with size
    /// 20; the 12/16-byte windows stay on `queue.runtime-uniforms.time`).
    runtime_input_frame_indexes,
    /// A `write_texture` with no authored `:size` on a texture whose extent is
    /// only known at execution (canvas- or image-derived). The static writer
    /// cannot name the copy extent, so the row is refused there.
    write_texture_dynamic_extent,
    /// The payload declares more than one `(frame …)`. The static writers
    /// capture one frame; the general executor runs every frame.
    frame_structure_multi,
};

/// The set recorded in `CompileInfo.selection_facts`. `std.EnumSet` gives the
/// closed membership check and leaves the wire untouched.
pub const SelectionFactSet = std.EnumSet(SelectionFact);

/// The widest `write_time_uniform` a fixed-16-byte-block surface can replay
/// without silently dropping the bytes after the block. The 12/16-byte windows
/// stay on `queue.runtime-uniforms.time`; anything wider selects the
/// `queue.runtime-uniforms.frame-indexes` sub-class.
///
/// The emitter, the payload reader and the flat writer all ask THIS predicate
/// instead of spelling `> 16` three times: the boundary is one rule, and the
/// fixtures that pin 16 vs 17 pin all three callers structurally.
pub const TIME_UNIFORM_STATIC_MAX_SIZE: u32 = 16;

pub fn timeUniformSelectsFrameIndexes(size: u32) bool {
    return size > TIME_UNIFORM_STATIC_MAX_SIZE;
}
