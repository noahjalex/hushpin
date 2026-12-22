//! Platform-neutral capture and system-power backend interface.
//! Backends (macOS ScreenCaptureKit, Linux PipeWire/PulseAudio, or test doubles) implement
//! `Backend` and `CaptureSession` so `recording-core.zig` stays portable and backend-agnostic.
const std = @import("std");
const builtin = @import("builtin");

pub const State = enum(u8) {
    recording = 0,
    stopped = 2,
    failed = 3,
};

pub const StartConfig = struct {
    system_path: [:0]const u8,
    microphone_path: [:0]const u8,
    log_path: [:0]const u8,
    /// When non-null, live chunks are written as 16 kHz mono float WAV files named
    /// `chunk-NNNNNN-{system,microphone}.wav` sharing the archive's session-relative timeline.
    live_chunk_dir: ?[:0]const u8 = null,
    live_chunk_seconds: f64 = 5.0,
};

pub const CaptureSession = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Idempotent and bounded: stops the stream unless it already ended, then always tries to
        /// close the archive tracks and final partial live chunk. Returns true only on cleanup
        /// problems (written into `error_buffer` as a NUL-terminated string).
        stop: *const fn (ptr: *anyopaque, error_buffer: []u8) bool,
        state: *const fn (ptr: *anyopaque) State,
        /// Copies the first capture failure into `buffer` (NUL-terminated). Returns true if present.
        copyFailure: *const fn (ptr: *anyopaque, buffer: []u8) bool,
        /// Copies the followed microphone name and latest switching problem (NUL-terminated).
        /// Returns true when a problem is present.
        microphoneStatus: *const fn (ptr: *anyopaque, device: []u8, problem: []u8) bool,
        /// True when a microphone buffer arrived within the last two seconds.
        microphoneAvailable: *const fn (ptr: *anyopaque) bool,
        /// Number of finalized live chunks; chunks 1..N are complete on disk.
        liveChunksReady: *const fn (ptr: *anyopaque) u64,
        /// True when a live chunk could not be written; archive capture continues.
        liveFailed: *const fn (ptr: *anyopaque) bool,
        deinit: *const fn (ptr: *anyopaque) void,
        /// Test support: appends synthetic system (`microphone=false`) or microphone audio.
        testFeed: *const fn (ptr: *anyopaque, microphone: bool, start_seconds: f64, seconds: f64) void,
        /// Test support: injects a capture failure (as a stream stop when `stream_ended` is true).
        testFail: *const fn (ptr: *anyopaque, message: [:0]const u8, stream_ended: bool) void,
    };

    pub fn stop(self: CaptureSession, error_buffer: []u8) bool {
        return self.vtable.stop(self.ptr, error_buffer);
    }

    pub fn state(self: CaptureSession) State {
        return self.vtable.state(self.ptr);
    }

    pub fn copyFailure(self: CaptureSession, buffer: []u8) bool {
        return self.vtable.copyFailure(self.ptr, buffer);
    }

    pub fn microphoneStatus(self: CaptureSession, device: []u8, problem: []u8) bool {
        return self.vtable.microphoneStatus(self.ptr, device, problem);
    }

    pub fn microphoneAvailable(self: CaptureSession) bool {
        return self.vtable.microphoneAvailable(self.ptr);
    }

    pub fn liveChunksReady(self: CaptureSession) u64 {
        return self.vtable.liveChunksReady(self.ptr);
    }

    pub fn liveFailed(self: CaptureSession) bool {
        return self.vtable.liveFailed(self.ptr);
    }

    pub fn deinit(self: CaptureSession) void {
        self.vtable.deinit(self.ptr);
    }

    pub fn testFeed(self: CaptureSession, microphone: bool, start_seconds: f64, seconds: f64) void {
        self.vtable.testFeed(self.ptr, microphone, start_seconds, seconds);
    }

    pub fn testFail(self: CaptureSession, message: [:0]const u8, stream_ended: bool) void {
        self.vtable.testFail(self.ptr, message, stream_ended);
    }
};

pub const Backend = struct {
    start: *const fn (allocator: std.mem.Allocator, io: std.Io, config: StartConfig, error_buffer: []u8) ?CaptureSession,
    testStart: *const fn (allocator: std.mem.Allocator, io: std.Io, config: StartConfig, error_buffer: []u8) ?CaptureSession,
    sleepRequested: *const fn () bool,
    allowSleep: *const fn () void,
};

pub fn defaultBackend() Backend {
    return switch (builtin.os.tag) {
        .macos => @import("capture-macos.zig").backend,
        .linux => @import("capture-linux.zig").backend,
        else => @compileError("unsupported OS for hushpin capture backend: " ++ @tagName(builtin.os.tag)),
    };
}

/// Writes `message` as a NUL-terminated string into `buffer`, truncating cleanly if needed.
pub fn copyZString(buffer: []u8, message: []const u8) void {
    if (buffer.len == 0) return;
    const count = @min(message.len, buffer.len - 1);
    @memcpy(buffer[0..count], message[0..count]);
    buffer[count] = 0;
}
