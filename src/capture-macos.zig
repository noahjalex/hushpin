//! macOS capture and power backend adapter over the ScreenCaptureKit/IOKit Objective-C bridge.
const std = @import("std");
const api = @import("capture-backend.zig");

const c = struct {
    const HushpinCapture = opaque {};

    extern "c" fn hushpin_capture_start(
        system_path: [*:0]const u8,
        microphone_path: [*:0]const u8,
        log_path: [*:0]const u8,
        live_chunk_dir: ?[*:0]const u8,
        live_chunk_seconds: f64,
        error_buffer: [*]u8,
        error_buffer_len: usize,
    ) ?*HushpinCapture;
    extern "c" fn hushpin_capture_stop(capture: *HushpinCapture, error_buffer: [*]u8, error_buffer_len: usize) c_int;
    extern "c" fn hushpin_capture_state(capture: *HushpinCapture) c_int;
    extern "c" fn hushpin_capture_copy_failure(capture: *HushpinCapture, buffer: [*]u8, length: usize) c_int;
    extern "c" fn hushpin_capture_microphone_status(capture: *HushpinCapture, device: [*]u8, device_len: usize, problem: [*]u8, problem_len: usize) c_int;
    extern "c" fn hushpin_capture_microphone_available(capture: *HushpinCapture) c_int;
    extern "c" fn hushpin_capture_live_chunks_ready(capture: *HushpinCapture) c_longlong;
    extern "c" fn hushpin_capture_live_failed(capture: *HushpinCapture) c_int;
    extern "c" fn hushpin_capture_deinit(capture: *HushpinCapture) void;
    extern "c" fn hushpin_capture_test_start(
        system_path: [*:0]const u8,
        microphone_path: [*:0]const u8,
        log_path: [*:0]const u8,
        live_chunk_dir: ?[*:0]const u8,
        live_chunk_seconds: f64,
        error_buffer: [*]u8,
        error_buffer_len: usize,
    ) ?*HushpinCapture;
    extern "c" fn hushpin_capture_test_feed(capture: *HushpinCapture, microphone: c_int, start_seconds: f64, seconds: f64) void;
    extern "c" fn hushpin_capture_test_fail(capture: *HushpinCapture, message: [*:0]const u8, stream_ended: c_int) void;
    extern "c" fn hushpin_power_sleep_requested() c_int;
    extern "c" fn hushpin_power_allow_sleep() void;
};

pub const backend: api.Backend = .{
    .start = start,
    .testStart = testStart,
    .sleepRequested = sleepRequested,
    .allowSleep = allowSleep,
};

const session_vtable: api.CaptureSession.VTable = .{
    .stop = stop,
    .state = state,
    .copyFailure = copyFailure,
    .microphoneStatus = microphoneStatus,
    .microphoneAvailable = microphoneAvailable,
    .liveChunksReady = liveChunksReady,
    .liveFailed = liveFailed,
    .deinit = deinit,
    .testFeed = testFeed,
    .testFail = testFail,
};

fn wrap(handle: ?*c.HushpinCapture) ?api.CaptureSession {
    const ptr = handle orelse return null;
    return .{ .ptr = @ptrCast(ptr), .vtable = &session_vtable };
}

fn unwrap(ptr: *anyopaque) *c.HushpinCapture {
    return @ptrCast(@alignCast(ptr));
}

fn start(_: std.mem.Allocator, _: std.Io, config: api.StartConfig, error_buffer: []u8) ?api.CaptureSession {
    return wrap(c.hushpin_capture_start(
        config.system_path.ptr,
        config.microphone_path.ptr,
        config.log_path.ptr,
        if (config.live_chunk_dir) |dir| dir.ptr else null,
        config.live_chunk_seconds,
        error_buffer.ptr,
        error_buffer.len,
    ));
}

fn testStart(_: std.mem.Allocator, _: std.Io, config: api.StartConfig, error_buffer: []u8) ?api.CaptureSession {
    return wrap(c.hushpin_capture_test_start(
        config.system_path.ptr,
        config.microphone_path.ptr,
        config.log_path.ptr,
        if (config.live_chunk_dir) |dir| dir.ptr else null,
        config.live_chunk_seconds,
        error_buffer.ptr,
        error_buffer.len,
    ));
}

fn stop(ptr: *anyopaque, error_buffer: []u8) bool {
    return c.hushpin_capture_stop(unwrap(ptr), error_buffer.ptr, error_buffer.len) != 0;
}

fn state(ptr: *anyopaque) api.State {
    return switch (c.hushpin_capture_state(unwrap(ptr))) {
        2 => .stopped,
        3 => .failed,
        else => .recording,
    };
}

fn copyFailure(ptr: *anyopaque, buffer: []u8) bool {
    return c.hushpin_capture_copy_failure(unwrap(ptr), buffer.ptr, buffer.len) != 0;
}

fn microphoneStatus(ptr: *anyopaque, device: []u8, problem: []u8) bool {
    return c.hushpin_capture_microphone_status(unwrap(ptr), device.ptr, device.len, problem.ptr, problem.len) != 0;
}

fn microphoneAvailable(ptr: *anyopaque) bool {
    return c.hushpin_capture_microphone_available(unwrap(ptr)) != 0;
}

fn liveChunksReady(ptr: *anyopaque) u64 {
    return @intCast(@max(0, c.hushpin_capture_live_chunks_ready(unwrap(ptr))));
}

fn liveFailed(ptr: *anyopaque) bool {
    return c.hushpin_capture_live_failed(unwrap(ptr)) != 0;
}

fn deinit(ptr: *anyopaque) void {
    c.hushpin_capture_deinit(unwrap(ptr));
}

fn testFeed(ptr: *anyopaque, microphone: bool, start_seconds: f64, seconds: f64) void {
    c.hushpin_capture_test_feed(unwrap(ptr), if (microphone) 1 else 0, start_seconds, seconds);
}

fn testFail(ptr: *anyopaque, message: [:0]const u8, stream_ended: bool) void {
    c.hushpin_capture_test_fail(unwrap(ptr), message.ptr, if (stream_ended) 1 else 0);
}

fn sleepRequested() bool {
    return c.hushpin_power_sleep_requested() != 0;
}

fn allowSleep() void {
    c.hushpin_power_allow_sleep();
}
