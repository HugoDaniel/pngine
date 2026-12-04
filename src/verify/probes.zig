//! Doctor's fail probes (VGPU-04 Task 2).
//!
//! Each required probe has its own id, its own code, and a prescription that
//! names what can honestly be done locally. A probe reports `ok` only when its
//! own stage actually ran AND every stage it depends on ran; a predecessor
//! failure leaves the next probe `skip` with the reason, never a borrowed
//! success. That honesty rule is the defect Task 1's review found, and the
//! reason this module is a state machine over observations rather than a list
//! of optimistic strings.
//!
//! No probe claims to see more than it can:
//! - `readback` says which map/readback failed and that no previous capture may
//!   be substituted;
//! - `cleanup` observes only an in-process close handshake. A process whose
//!   event loop stays alive after close is invisible from inside that process;
//!   only an external timeout/exit-status check can see it, and the evidence
//!   and prescription say so.

const std = @import("std");

pub const code_backend_unavailable = "headless-backend-unavailable";
pub const code_adapter_unavailable = "headless-adapter-unavailable";
pub const code_executor_load_failed = "executor-load-failed";
pub const code_submission_failed = "headless-submission-failed";
pub const code_readback_unavailable = "readback-unavailable";
pub const code_close_timeout = "headless-close-timeout";

pub const backend_message =
    "No installed, runnable headless WebGPU backend is available; no frame was submitted and no pixels were read.";
pub const backend_prescription = "Provide a runnable headless WebGPU backend; this build has none.";

pub const Id = enum {
    backend_discovery,
    adapter_device,
    executor_loading,
    submission,
    readback,
    cleanup,
};

pub fn idName(id: Id) []const u8 {
    return switch (id) {
        .backend_discovery => "backend-discovery",
        .adapter_device => "adapter-device",
        .executor_loading => "executor-loading",
        .submission => "submission",
        .readback => "readback",
        .cleanup => "cleanup",
    };
}

pub const Status = enum { ok, warn, fail, skip };

/// What produced a probe observation. Diagnostics may run the probe chain over
/// a fake; a result that surfaces from one must say `mock` rather than imply
/// real device work.
pub const Device = enum { absent, mock, real };

/// One stage's observation. `not_attempted` is distinct from `failed`: the
/// former must become `skip`, not an optimistic pass.
pub const Stage = enum { not_attempted, failed, ok };
pub const CleanupStage = enum { not_attempted, settled, timed_out };

pub const Probe = struct {
    id: Id,
    status: Status,
    evidence: []const u8,
    /// The environment's own error text, when it has one. The report writer
    /// joins this to `evidence`; kept separate so no allocation is needed.
    detail: []const u8 = "",
    code: ?[]const u8 = null,
    prescription: ?[]const u8 = null,
};

pub const Environment = struct {
    device: Device = .absent,
    backend: enum { absent, present } = .absent,
    adapter: Stage = .not_attempted,
    adapter_detail: []const u8 = "",
    executor: Stage = .not_attempted,
    executor_detail: []const u8 = "",
    submission: Stage = .not_attempted,
    submission_detail: []const u8 = "",
    readback: Stage = .not_attempted,
    readback_detail: []const u8 = "",
    /// The mapped buffer's actual byte length, recorded only when a map
    /// completed. `null` means no map result was observed, not "zero bytes".
    readback_bytes: ?usize = null,
    /// The byte length the capture requires, recorded from the copy extent
    /// the probe asked for. The report compares this with `readback_bytes`
    /// before it claims pixel evidence: a completed map of the right size,
    /// not merely a stage that says `ok`.
    readback_expected_bytes: ?usize = null,
    cleanup: CleanupStage = .not_attempted,
    cleanup_detail: []const u8 = "",
};

/// The environment the built CLI can observe on this host: no backend.
pub const no_backend: Environment = .{};

pub fn run(env: Environment) [6]Probe {
    return .{
        backendProbe(env),
        adapterProbe(env),
        executorProbe(env),
        submissionProbe(env),
        readbackProbe(env),
        cleanupProbe(env),
    };
}

fn backendProbe(env: Environment) Probe {
    return switch (env.backend) {
        .absent => .{
            .id = .backend_discovery,
            .status = .fail,
            .evidence = backend_message,
            .code = code_backend_unavailable,
            .prescription = backend_prescription,
        },
        .present => .{
            .id = .backend_discovery,
            .status = .ok,
            .evidence = "a headless WebGPU backend was discovered",
        },
    };
}

fn adapterProbe(env: Environment) Probe {
    if (env.backend != .present) return skip(.adapter_device, "not attempted: no backend was discovered");
    return switch (env.adapter) {
        .not_attempted => skip(.adapter_device, "not attempted: the adapter/device probe did not run"),
        .failed => .{
            .id = .adapter_device,
            .status = .fail,
            .evidence = "the backend exists but exposed no adapter/device for the requested policy",
            .detail = env.adapter_detail,
            .code = code_adapter_unavailable,
            .prescription = "Request a hardware or software adapter on a host whose headless WebGPU backend provides one; this is an adapter failure, not a missing backend.",
        },
        .ok => .{
            .id = .adapter_device,
            .status = .ok,
            .evidence = "an adapter and device were created",
        },
    };
}

fn executorProbe(env: Environment) Probe {
    if (!(env.backend == .present and env.adapter == .ok)) {
        return skip(.executor_loading, "not attempted: no adapter/device was created");
    }
    return switch (env.executor) {
        .not_attempted => skip(.executor_loading, "not attempted: the executor-loading probe did not run"),
        .failed => .{
            .id = .executor_loading,
            .status = .fail,
            .evidence = "the artifact's executor could not be loaded",
            .detail = env.executor_detail,
            .code = code_executor_load_failed,
            .prescription = "Load an executor this runtime supports, embedded in the artifact or supplied explicitly; this is an executor-loading failure, not an adapter failure.",
        },
        .ok => .{
            .id = .executor_loading,
            .status = .ok,
            .evidence = "the artifact's executor loaded",
        },
    };
}

fn submissionProbe(env: Environment) Probe {
    if (!(env.backend == .present and env.adapter == .ok and env.executor == .ok)) {
        return skip(.submission, "not attempted: no executor was loaded");
    }
    return switch (env.submission) {
        .not_attempted => skip(.submission, "not attempted: the submission probe did not run"),
        .failed => .{
            .id = .submission,
            .status = .fail,
            .evidence = "the queue reported an error for the submitted frame",
            .detail = env.submission_detail,
            .code = code_submission_failed,
            .prescription = "Inspect the queue/device error reported by the backend; a rejected submission is not a pixel mismatch and no readback should be attempted.",
        },
        .ok => .{
            .id = .submission,
            .status = .ok,
            .evidence = "the queue accepted a frame submission",
        },
    };
}

fn readbackProbe(env: Environment) Probe {
    if (!(env.backend == .present and env.adapter == .ok and env.executor == .ok and env.submission == .ok)) {
        return skip(.readback, "not attempted: no successful submission to read back");
    }
    return switch (env.readback) {
        .not_attempted => skip(.readback, "not attempted: the map/readback probe did not run"),
        .failed => .{
            .id = .readback,
            .status = .fail,
            .evidence = "the map/readback failed; no pixels were read and no previous capture may be substituted",
            .detail = env.readback_detail,
            .code = code_readback_unavailable,
            .prescription = "Use a texture/format with a legal copy-to-buffer readback path; a failed map is not a pixel mismatch, and no earlier capture may stand in for it.",
        },
        .ok => .{
            .id = .readback,
            .status = .ok,
            .evidence = "the mapped readback returned bytes",
        },
    };
}

fn cleanupProbe(env: Environment) Probe {
    if (!(env.backend == .present and env.adapter == .ok)) {
        return skip(.cleanup, "not attempted: no device was created to close");
    }
    return switch (env.cleanup) {
        .not_attempted => skip(.cleanup, "not attempted: the close/cleanup probe did not run"),
        .timed_out => .{
            .id = .cleanup,
            .status = .fail,
            .evidence = "the in-process close handshake did not settle within the probe timeout; an in-process probe cannot see a stuck event loop or a process that outlives close — only an external timeout/exit-status check can",
            .detail = env.cleanup_detail,
            .code = code_close_timeout,
            .prescription = "Run the verifier under an external process timeout and check its exit status; the in-process handshake cannot observe its own stalled event loop.",
        },
        .settled => .{
            .id = .cleanup,
            .status = .ok,
            .evidence = "the close handshake settled and the device was released",
        },
    };
}

fn skip(id: Id, evidence: []const u8) Probe {
    return .{ .id = id, .status = .skip, .evidence = evidence };
}

pub fn all_ok(env: Environment) bool {
    for (run(env)) |probe| if (probe.status != .ok) return false;
    return true;
}

/// The first stage after backend discovery that failed, if any. A missing
/// backend alone is "unverified" (this build), not an unhealthy machine.
pub fn firstFailureAfterDiscovery(env: Environment) ?Probe {
    for (run(env)) |probe| {
        if (probe.id == .backend_discovery) continue;
        if (probe.status == .fail) return probe;
    }
    return null;
}

/// Whether a stage after backend discovery failed.
pub fn has_failure_after_discovery(env: Environment) bool {
    return firstFailureAfterDiscovery(env) != null;
}
