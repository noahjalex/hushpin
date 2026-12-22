//! Linux capture and power backend implementing `capture-backend.zig`.
//! Delegates audio hardware capture, resampling, channel conversion, and default-device routing to
//! PipeWire (`pw-cat`) or PulseAudio/pipewire-pulse (`parec`), writes standard 48 kHz 16-bit PCM
//! CAF archives and 16 kHz mono float WAV live chunks, and watches systemd-logind for system sleep.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("capture-backend.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const archive_sample_rate: u32 = 48_000;
const archive_sample_rate_f: f64 = 48_000.0;
const live_sample_rate: u32 = 16_000;
const live_sample_rate_f: f64 = 16_000.0;
const decimation_factor: usize = archive_sample_rate / live_sample_rate; // exact 3:1
const caf_header_bytes: usize = 68;
const wav_header_bytes: usize = 44;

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

const CaptureTool = enum {
    pw_cat,
    parec,
};

/// Minimal Apple Core Audio Format (.caf) writer for 48 kHz 16-bit signed little-endian PCM.
const CafWriter = struct {
    file: ?Io.File = null,
    channels: u32,
    data_bytes: u64 = 0,

    fn open(io: Io, path: []const u8, channels: u32) !CafWriter {
        var file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        errdefer file.close(io);

        var header: [caf_header_bytes]u8 = undefined;
        buildCafHeader(&header, channels, -1);
        try file.writeStreamingAll(io, &header);
        return .{ .file = file, .channels = channels, .data_bytes = 0 };
    }

    fn append(self: *CafWriter, io: Io, pcm: []const u8) !void {
        if (pcm.len == 0) return;
        const file = self.file orelse return error.WriterClosed;
        try file.writeStreamingAll(io, pcm);
        self.data_bytes += pcm.len;
    }

    fn close(self: *CafWriter, io: Io) !void {
        const file = self.file orelse return;
        self.file = null;
        defer file.close(io);

        var size_buf: [8]u8 = undefined;
        const chunk_size: i64 = @intCast(4 + self.data_bytes);
        std.mem.writeInt(i64, &size_buf, chunk_size, .big);
        // `data` chunk size lives at offset 8 (file header) + 44 (desc chunk) + 4 ("data") = 56.
        try file.writePositionalAll(io, &size_buf, 56);
        try file.sync(io);
    }

    fn cancel(self: *CafWriter, io: Io) void {
        const file = self.file orelse return;
        self.file = null;
        file.close(io);
    }
};

fn buildCafHeader(out: *[caf_header_bytes]u8, channels: u32, data_chunk_size: i64) void {
    // File header (8 bytes)
    @memcpy(out[0..4], "caff");
    std.mem.writeInt(u16, out[4..6], 1, .big); // mFileVersion
    std.mem.writeInt(u16, out[6..8], 0, .big); // mFileFlags

    // Audio Description chunk `desc` (12-byte header + 32-byte body = 44 bytes)
    @memcpy(out[8..12], "desc");
    std.mem.writeInt(i64, out[12..20], 32, .big);
    std.mem.writeInt(u64, out[20..28], @bitCast(archive_sample_rate_f), .big); // mSampleRate
    @memcpy(out[28..32], "lpcm"); // mFormatID
    std.mem.writeInt(u32, out[32..36], 2, .big); // kCAFLinearPCMFormatFlagIsLittleEndian
    std.mem.writeInt(u32, out[36..40], 2 * channels, .big); // mBytesPerPacket
    std.mem.writeInt(u32, out[40..44], 1, .big); // mFramesPerPacket
    std.mem.writeInt(u32, out[44..48], channels, .big); // mChannelsPerFrame
    std.mem.writeInt(u32, out[48..52], 16, .big); // mBitsPerChannel

    // Audio Data chunk `data` (12-byte header + 4-byte edit count = 16 bytes)
    @memcpy(out[52..56], "data");
    std.mem.writeInt(i64, out[56..64], data_chunk_size, .big);
    std.mem.writeInt(u32, out[64..68], 0, .big); // mEditCount
}

fn buildLiveWavHeader(out: *[wav_header_bytes]u8, data_bytes: u32) void {
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + data_bytes, .little);
    @memcpy(out[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 3, .little); // IEEE float
    std.mem.writeInt(u16, out[22..24], 1, .little); // mono
    std.mem.writeInt(u32, out[24..28], live_sample_rate, .little);
    std.mem.writeInt(u32, out[28..32], live_sample_rate * 4, .little);
    std.mem.writeInt(u16, out[32..34], 4, .little);
    std.mem.writeInt(u16, out[34..36], 32, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_bytes, .little);
}

const LiveTrack = struct {
    name: []const u8,
    channels: u32,
    file: ?Io.File = null,
    chunk: i64 = -1,
    /// Up to 2 leftover 48 kHz mono-mixed float samples between calls so 3:1 decimation stays aligned.
    carry: [decimation_factor]f32 = @splat(0),
    carry_len: usize = 0,

    fn closeChunk(self: *LiveTrack, io: Io) void {
        if (self.file) |file| file.close(io);
        self.file = null;
        self.chunk = -1;
    }

    /// Downmixes 48 kHz s16le (1 or 2 channels) and decimates 3:1 into 16 kHz mono f32.
    fn decimate(self: *LiveTrack, gpa: Allocator, pcm: []const u8) ![]f32 {
        const frame_bytes: usize = self.channels * 2;
        const frames = pcm.len / frame_bytes;
        const total = self.carry_len + frames;
        const out_frames = total / decimation_factor;
        const out = try gpa.alloc(f32, out_frames);
        errdefer gpa.free(out);

        var out_index: usize = 0;
        var frame_index: usize = 0;
        while (frame_index < frames) : (frame_index += 1) {
            const base = frame_index * frame_bytes;
            const sample: f32 = if (self.channels == 2) blk: {
                const left: f32 = @floatFromInt(std.mem.readInt(i16, pcm[base..][0..2], .little));
                const right: f32 = @floatFromInt(std.mem.readInt(i16, pcm[base + 2 ..][0..2], .little));
                break :blk (left + right) * (0.5 / 32768.0);
            } else blk: {
                const mono: f32 = @floatFromInt(std.mem.readInt(i16, pcm[base..][0..2], .little));
                break :blk mono / 32768.0;
            };

            self.carry[self.carry_len] = sample;
            self.carry_len += 1;
            if (self.carry_len == decimation_factor) {
                out[out_index] = (self.carry[0] + self.carry[1] + self.carry[2]) / 3.0;
                out_index += 1;
                self.carry_len = 0;
            }
        }
        return out;
    }
};

const PendingChunk = struct {
    timestamp: f64,
    pcm: []u8,
};

const LinuxSession = struct {
    allocator: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    log_file: ?Io.File = null,

    system_writer: CafWriter,
    microphone_writer: CafWriter,
    system_path: []u8,
    microphone_path: []u8,

    live_dir: ?[]u8 = null,
    live_chunk_frames: i64 = 0,
    live_end_frame: i64 = 0,
    live_system: LiveTrack = .{ .name = "system", .channels = 2 },
    live_microphone: LiveTrack = .{ .name = "microphone", .channels = 1 },

    writers_started: bool = false,
    origin_seconds: f64 = 0,
    microphone_end_seconds: f64 = 0,
    pending_system: std.ArrayList(PendingChunk) = .empty,
    pending_microphone: ?PendingChunk = null,

    stopped: bool = false,
    stop_error: ?[]u8 = null,
    failure: ?[]u8 = null,
    microphone_device: ?[]u8 = null,
    microphone_problem: ?[]u8 = null,

    state_atomic: std.atomic.Value(u8) = .init(@intFromEnum(api.State.recording)),
    live_chunks_ready: std.atomic.Value(u64) = .init(0),
    live_failed: std.atomic.Value(bool) = .init(false),
    last_microphone_sample_ns: std.atomic.Value(i64) = .init(0),
    closing: std.atomic.Value(bool) = .init(false),
    stream_ended: std.atomic.Value(bool) = .init(false),

    started_at: Io.Timestamp,
    system_child: ?std.process.Child = null,
    microphone_child: ?std.process.Child = null,
    system_thread: ?std.Thread = null,
    microphone_thread: ?std.Thread = null,

    fn create(allocator: Allocator, io: Io, config: api.StartConfig, error_buffer: []u8) ?*LinuxSession {
        const self = allocator.create(LinuxSession) catch {
            api.copyZString(error_buffer, "out of memory");
            return null;
        };

        var live_dir: ?[]u8 = null;
        var live_chunk_frames: i64 = 0;
        if (config.live_chunk_dir) |dir| {
            live_chunk_frames = @intFromFloat(@round(config.live_chunk_seconds * live_sample_rate_f));
            if (live_chunk_frames <= 0) {
                allocator.destroy(self);
                api.copyZString(error_buffer, "live chunk duration must be positive");
                return null;
            }
            live_dir = allocator.dupe(u8, dir) catch {
                allocator.destroy(self);
                api.copyZString(error_buffer, "out of memory");
                return null;
            };
        }
        errdefer if (live_dir) |d| allocator.free(d);

        const system_path = allocator.dupe(u8, config.system_path) catch {
            if (live_dir) |d| allocator.free(d);
            allocator.destroy(self);
            api.copyZString(error_buffer, "out of memory");
            return null;
        };
        const microphone_path = allocator.dupe(u8, config.microphone_path) catch {
            allocator.free(system_path);
            if (live_dir) |d| allocator.free(d);
            allocator.destroy(self);
            api.copyZString(error_buffer, "out of memory");
            return null;
        };

        const log_file = Io.Dir.cwd().createFile(io, config.log_path, .{ .truncate = true, .permissions = .fromMode(0o600) }) catch null;

        var system_writer = CafWriter.open(io, system_path, 2) catch |err| {
            if (log_file) |f| f.close(io);
            allocator.free(microphone_path);
            allocator.free(system_path);
            if (live_dir) |d| allocator.free(d);
            allocator.destroy(self);
            var msg_buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "cannot open system CAF writer: {s}", .{@errorName(err)}) catch "cannot open system CAF writer";
            api.copyZString(error_buffer, msg);
            return null;
        };
        const microphone_writer = CafWriter.open(io, microphone_path, 1) catch |err| {
            system_writer.cancel(io);
            if (log_file) |f| f.close(io);
            allocator.free(microphone_path);
            allocator.free(system_path);
            if (live_dir) |d| allocator.free(d);
            allocator.destroy(self);
            var msg_buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "cannot open microphone CAF writer: {s}", .{@errorName(err)}) catch "cannot open microphone CAF writer";
            api.copyZString(error_buffer, msg);
            return null;
        };

        self.* = .{
            .allocator = allocator,
            .io = io,
            .log_file = log_file,
            .system_writer = system_writer,
            .microphone_writer = microphone_writer,
            .system_path = system_path,
            .microphone_path = microphone_path,
            .live_dir = live_dir,
            .live_chunk_frames = live_chunk_frames,
            .started_at = Io.Clock.awake.now(io),
        };
        return self;
    }

    fn logLine(self: *LinuxSession, line: []const u8) void {
        const file = self.log_file orelse return;
        const sec: i64 = @intCast(@divFloor(Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));
        var buf: [512]u8 = undefined;
        const formatted = std.fmt.bufPrint(&buf, "{d} {s}\n", .{ sec, line }) catch return;
        file.writeStreamingAll(self.io, formatted) catch {};
    }

    fn markFailureLocked(self: *LinuxSession, message: []const u8) void {
        if (self.failure == null) {
            self.failure = self.allocator.dupe(u8, message) catch null;
        }
        self.state_atomic.store(@intFromEnum(api.State.failed), .release);
        self.logLine(message);
    }

    fn markFailure(self: *LinuxSession, message: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.markFailureLocked(message);
    }

    fn setMicrophoneStatus(self: *LinuxSession, device: ?[]const u8, problem: ?[]const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (device) |d| {
            if (self.microphone_device) |old| self.allocator.free(old);
            self.microphone_device = self.allocator.dupe(u8, d) catch null;
        }
        if (self.microphone_problem) |old| self.allocator.free(old);
        self.microphone_problem = if (problem) |p| self.allocator.dupe(u8, p) catch null else null;
        if (problem) |p| self.logLine(p);
    }

    fn startRealCapture(self: *LinuxSession, error_buffer: []u8) bool {
        const tool = detectCaptureTool(self.allocator, self.io) orelse {
            api.copyZString(error_buffer, "no Linux audio capture tool found (install pipewire-utils for pw-cat or pipewire-pulse/pulseaudio-utils for parec)");
            return false;
        };

        var monitor_owned: ?[]u8 = null;
        defer if (monitor_owned) |m| self.allocator.free(m);

        const system_argv: []const []const u8 = switch (tool) {
            .pw_cat => &.{ "pw-cat", "--record", "--raw", "--rate=48000", "--channels=2", "--format=s16", "-P", "{ stream.capture.sink = true }", "-" },
            .parec => blk: {
                monitor_owned = resolveDefaultMonitor(self.allocator, self.io);
                const device = monitor_owned orelse "@DEFAULT_MONITOR@";
                break :blk &.{ "parec", "--raw", "--format=s16le", "--rate=48000", "--channels=2", "--latency-msec=100", "--device", device };
            },
        };

        const mic_argv: []const []const u8 = switch (tool) {
            .pw_cat => &.{ "pw-cat", "--record", "--raw", "--rate=48000", "--channels=1", "--format=s16", "-" },
            .parec => &.{ "parec", "--raw", "--format=s16le", "--rate=48000", "--channels=1", "--latency-msec=100", "--device", "@DEFAULT_SOURCE@" },
        };

        self.system_child = std.process.spawn(self.io, .{
            .argv = system_argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }) catch |err| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "cannot start system audio capture ({s}): {s}", .{ @tagName(tool), @errorName(err) }) catch "cannot start system audio capture";
            api.copyZString(error_buffer, msg);
            return false;
        };

        const mic_name = resolveDefaultSourceName(self.allocator, self.io);
        defer if (mic_name) |m| self.allocator.free(m);
        self.setMicrophoneStatus(mic_name orelse "system default", null);

        if (std.process.spawn(self.io, .{
            .argv = mic_argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        })) |child| {
            self.microphone_child = child;
        } else |err| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "microphone capture did not start ({s}); recording system audio with microphone silence", .{@errorName(err)}) catch "microphone capture did not start";
            self.setMicrophoneStatus(null, msg);
        }

        self.started_at = Io.Clock.awake.now(self.io);

        self.system_thread = std.Thread.spawn(.{}, readerLoop, .{ self, false }) catch |err| {
            self.killChildren();
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "cannot spawn system audio reader thread: {s}", .{@errorName(err)}) catch "cannot spawn system audio reader thread";
            api.copyZString(error_buffer, msg);
            return false;
        };

        if (self.microphone_child != null) {
            self.microphone_thread = std.Thread.spawn(.{}, readerLoop, .{ self, true }) catch null;
        }

        if (builtin.os.tag == .linux) {
            powerWatchStart(self.io);
            powerInhibitAcquire(self.io);
        }

        var log_buf: [256]u8 = undefined;
        const log_msg = std.fmt.bufPrint(&log_buf, "capture started via {s} (system audio and microphone {s})", .{ @tagName(tool), mic_name orelse "system default" }) catch "capture started";
        self.logLine(log_msg);
        return true;
    }

    fn readerLoop(self: *LinuxSession, microphone: bool) void {
        const channels: usize = if (microphone) 1 else 2;
        const frame_bytes: usize = channels * 2;
        // ~20 ms chunks at 48 kHz
        const chunk_bytes: usize = (archive_sample_rate / 50) * frame_bytes;
        var buf: [3840]u8 = undefined;
        const slice = buf[0..chunk_bytes];

        const pipe = if (microphone)
            (if (self.microphone_child) |child| child.stdout else null)
        else
            (if (self.system_child) |child| child.stdout else null);
        const file = pipe orelse return;

        var carry: [4]u8 = undefined;
        var carry_len: usize = 0;

        while (!self.closing.load(.acquire)) {
            const n = file.readStreaming(self.io, &.{slice[carry_len..]}) catch |err| {
                if (!self.closing.load(.acquire)) {
                    if (microphone) {
                        var msg_buf: [160]u8 = undefined;
                        const msg = std.fmt.bufPrint(&msg_buf, "microphone read failed: {s}", .{@errorName(err)}) catch "microphone read failed";
                        self.setMicrophoneStatus(null, msg);
                    } else {
                        self.stream_ended.store(true, .release);
                        var msg_buf: [160]u8 = undefined;
                        const msg = std.fmt.bufPrint(&msg_buf, "system audio capture read failed: {s}", .{@errorName(err)}) catch "system audio capture read failed";
                        self.markFailure(msg);
                    }
                }
                return;
            };
            if (n == 0) {
                if (!self.closing.load(.acquire)) {
                    if (microphone) {
                        self.setMicrophoneStatus(null, "microphone capture stream ended; writing silence until stop");
                    } else {
                        self.stream_ended.store(true, .release);
                        self.markFailure("system audio capture stream ended unexpectedly");
                    }
                }
                return;
            }

            if (carry_len > 0) @memcpy(slice[0..carry_len], carry[0..carry_len]);
            const total = carry_len + n;
            const aligned = (total / frame_bytes) * frame_bytes;
            carry_len = total - aligned;
            if (carry_len > 0) @memcpy(carry[0..carry_len], slice[aligned..total]);
            if (aligned == 0) continue;

            const elapsed_ns = self.started_at.durationTo(Io.Clock.awake.now(self.io)).nanoseconds;
            const duration_seconds = @as(f64, @floatFromInt(aligned / frame_bytes)) / archive_sample_rate_f;
            const ts_seconds = @max(0.0, (@as(f64, @floatFromInt(elapsed_ns)) / @as(f64, std.time.ns_per_s)) - duration_seconds);
            self.appendSample(microphone, ts_seconds, slice[0..aligned]);
        }
    }

    fn appendSample(self: *LinuxSession, microphone: bool, timestamp_seconds: f64, pcm: []const u8) void {
        if (self.closing.load(.acquire) or pcm.len == 0) return;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closing.load(.acquire)) return;

        if (microphone) {
            self.last_microphone_sample_ns.store(@intCast(Io.Clock.awake.now(self.io).nanoseconds), .release);
            if (!self.writers_started) {
                if (self.pending_microphone) |old| self.allocator.free(old.pcm);
                const copy = self.allocator.dupe(u8, pcm) catch return;
                self.pending_microphone = .{ .timestamp = timestamp_seconds, .pcm = copy };
                self.startWritersIfReadyLocked(false);
            } else {
                self.appendMicrophoneLocked(timestamp_seconds, pcm);
                self.appendLiveLocked(&self.live_microphone, timestamp_seconds, pcm);
            }
        } else {
            if (!self.writers_started) {
                const copy = self.allocator.dupe(u8, pcm) catch return;
                self.pending_system.append(self.allocator, .{ .timestamp = timestamp_seconds, .pcm = copy }) catch {
                    self.allocator.free(copy);
                    return;
                };
                self.startWritersIfReadyLocked(false);
            } else {
                self.appendSystemLocked(timestamp_seconds, pcm);
            }
        }
    }

    fn startWritersIfReadyLocked(self: *LinuxSession, force: bool) void {
        if (self.writers_started) return;
        const first_sys: ?f64 = if (self.pending_system.items.len > 0) self.pending_system.items[0].timestamp else null;
        const first_mic: ?f64 = if (self.pending_microphone) |m| m.timestamp else null;
        if (first_sys == null and first_mic == null) return;

        if (!force) {
            const sys_start = first_sys orelse return;
            if (first_mic == null) {
                const sys_last = self.pending_system.items[self.pending_system.items.len - 1].timestamp;
                if (sys_last - sys_start < 1.0) return;
                self.logLine("no microphone audio yet; recording system audio and writing microphone silence until it arrives");
            }
        }

        const origin = if (first_sys != null and first_mic != null)
            @min(first_sys.?, first_mic.?)
        else
            first_sys orelse first_mic.?;

        self.origin_seconds = origin;
        self.microphone_end_seconds = origin;
        self.writers_started = true;

        if (self.pending_microphone) |mic| {
            self.pending_microphone = null;
            defer self.allocator.free(mic.pcm);
            self.appendMicrophoneLocked(mic.timestamp, mic.pcm);
            self.appendLiveLocked(&self.live_microphone, mic.timestamp, mic.pcm);
        }
        for (self.pending_system.items) |sys| {
            defer self.allocator.free(sys.pcm);
            self.appendSystemLocked(sys.timestamp, sys.pcm);
        }
        self.pending_system.clearRetainingCapacity();
    }

    fn appendSystemLocked(self: *LinuxSession, timestamp_seconds: f64, pcm: []const u8) void {
        self.system_writer.append(self.io, pcm) catch |err| {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "system audio writer failed: {s}", .{@errorName(err)}) catch "system audio writer failed";
            self.markFailureLocked(msg);
            return;
        };
        self.appendLiveLocked(&self.live_system, timestamp_seconds, pcm);
        // Keep microphone archive within 1 s of system timeline so missing mic becomes silence.
        self.padMicrophoneUntilLocked(timestamp_seconds - 1.0);
    }

    fn appendMicrophoneLocked(self: *LinuxSession, timestamp_seconds: f64, pcm: []const u8) void {
        const frames = pcm.len / 2;
        const duration = @as(f64, @floatFromInt(frames)) / archive_sample_rate_f;
        if ((timestamp_seconds + duration) - self.microphone_end_seconds < -0.02) return;
        self.padMicrophoneUntilLocked(timestamp_seconds);
        self.microphone_writer.append(self.io, pcm) catch |err| {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "microphone audio writer failed: {s}", .{@errorName(err)}) catch "microphone audio writer failed";
            self.markFailureLocked(msg);
            return;
        };
        self.microphone_end_seconds += duration;
    }

    fn padMicrophoneUntilLocked(self: *LinuxSession, target_seconds: f64) void {
        if (!self.writers_started) return;
        var zeros: [48000]u8 = @splat(0); // 0.5 s of 48 kHz mono s16le silence
        while (true) {
            const gap = target_seconds - self.microphone_end_seconds;
            if (gap <= 0.02) break;
            const frames: usize = @intFromFloat(@round(@min(gap, 0.5) * archive_sample_rate_f));
            if (frames == 0) break;
            const byte_count = frames * 2;
            self.microphone_writer.append(self.io, zeros[0..byte_count]) catch |err| {
                var buf: [160]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "microphone audio writer failed: {s}", .{@errorName(err)}) catch "microphone audio writer failed";
                self.markFailureLocked(msg);
                return;
            };
            self.microphone_end_seconds += @as(f64, @floatFromInt(frames)) / archive_sample_rate_f;
        }
    }

    fn liveChunkPath(self: *LinuxSession, chunk: i64, track: *const LiveTrack, partial: bool) ![]u8 {
        const dir = self.live_dir orelse return error.NoLiveDir;
        return std.fmt.allocPrint(self.allocator, "{s}/chunk-{d:0>6}-{s}.wav{s}", .{
            dir,
            @as(u64, @intCast(chunk + 1)),
            track.name,
            if (partial) ".partial" else "",
        });
    }

    fn failLiveLocked(self: *LinuxSession, step: []const u8, err: anyerror) void {
        if (!self.live_failed.swap(true, .acq_rel)) {
            var buf: [200]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "live chunk {s} failed: {s}; archive capture continues", .{ step, @errorName(err) }) catch "live chunk failed";
            self.logLine(msg);
        }
        self.live_system.closeChunk(self.io);
        self.live_microphone.closeChunk(self.io);
    }

    fn publishLiveChunkLocked(self: *LinuxSession, chunk: i64, frames: i64) bool {
        const tracks = [_]*LiveTrack{ &self.live_system, &self.live_microphone };
        for (tracks) |track| {
            if (track.chunk == chunk) track.closeChunk(self.io);

            const partial = self.liveChunkPath(chunk, track, true) catch |err| {
                self.failLiveLocked("path", err);
                return false;
            };
            defer self.allocator.free(partial);

            const final_path = self.liveChunkPath(chunk, track, false) catch |err| {
                self.failLiveLocked("path", err);
                return false;
            };
            defer self.allocator.free(final_path);

            var file = Io.Dir.cwd().createFile(self.io, partial, .{ .truncate = false, .read = true, .permissions = .fromMode(0o600) }) catch |err| {
                self.failLiveLocked("open", err);
                return false;
            };
            var header: [wav_header_bytes]u8 = undefined;
            buildLiveWavHeader(&header, @intCast(frames * 4));
            const total_len: u64 = wav_header_bytes + @as(u64, @intCast(frames)) * 4;
            file.setLength(self.io, total_len) catch |err| {
                file.close(self.io);
                self.failLiveLocked("truncate", err);
                return false;
            };
            file.writePositionalAll(self.io, &header, 0) catch |err| {
                file.close(self.io);
                self.failLiveLocked("header", err);
                return false;
            };
            file.close(self.io);

            Io.Dir.cwd().rename(partial, .cwd(), final_path, self.io) catch |err| {
                self.failLiveLocked("publish", err);
                return false;
            };
        }

        self.live_chunks_ready.store(@intCast(chunk + 1), .release);
        return true;
    }

    fn appendLiveLocked(self: *LinuxSession, track: *LiveTrack, timestamp_seconds: f64, pcm: []const u8) void {
        if (self.live_dir == null or self.live_failed.load(.acquire)) return;

        const samples = track.decimate(self.allocator, pcm) catch |err| {
            self.failLiveLocked("decimate", err);
            return;
        };
        defer self.allocator.free(samples);
        if (samples.len == 0) return;

        var data: []const f32 = samples;
        var position: i64 = @intFromFloat(@round((timestamp_seconds - self.origin_seconds) * live_sample_rate_f));
        if (position < 0) {
            const skip: usize = @intCast(-position);
            if (skip >= data.len) return;
            data = data[skip..];
            position = 0;
        }

        var published: i64 = @intCast(self.live_chunks_ready.load(.acquire));
        while (data.len > 0) {
            const chunk = @divFloor(position, self.live_chunk_frames);
            const offset = position - chunk * self.live_chunk_frames;
            const frames: i64 = @min(@as(i64, @intCast(data.len)), self.live_chunk_frames - offset);
            const frames_u: usize = @intCast(frames);
            if (chunk >= published) {
                if (track.chunk != chunk) {
                    track.closeChunk(self.io);
                    const partial = self.liveChunkPath(chunk, track, true) catch |err| {
                        self.failLiveLocked("path", err);
                        return;
                    };
                    defer self.allocator.free(partial);
                    track.file = Io.Dir.cwd().createFile(self.io, partial, .{ .truncate = false, .read = true, .permissions = .fromMode(0o600) }) catch |err| {
                        self.failLiveLocked("open", err);
                        return;
                    };
                    track.chunk = chunk;
                }
                const byte_slice = std.mem.sliceAsBytes(data[0..frames_u]);
                const file_offset: u64 = wav_header_bytes + @as(u64, @intCast(offset)) * 4;
                track.file.?.writePositionalAll(self.io, byte_slice, file_offset) catch |err| {
                    self.failLiveLocked("write", err);
                    return;
                };
                self.live_end_frame = @max(self.live_end_frame, position + frames);
            }
            data = data[frames_u..];
            position += frames;
        }

        const grace: i64 = live_sample_rate / 2;
        while ((published + 1) * self.live_chunk_frames + grace <= self.live_end_frame) {
            if (!self.publishLiveChunkLocked(published, self.live_chunk_frames)) return;
            published += 1;
        }
    }

    fn finishLiveLocked(self: *LinuxSession) void {
        if (self.live_dir == null) return;
        var published: i64 = @intCast(self.live_chunks_ready.load(.acquire));
        while (!self.live_failed.load(.acquire) and published * self.live_chunk_frames < self.live_end_frame) {
            const remaining = @min(self.live_chunk_frames, self.live_end_frame - published * self.live_chunk_frames);
            if (!self.publishLiveChunkLocked(published, remaining)) break;
            published += 1;
        }
        self.live_system.closeChunk(self.io);
        self.live_microphone.closeChunk(self.io);
    }

    fn killChildren(self: *LinuxSession) void {
        if (self.system_child) |*child| {
            child.kill(self.io);
            self.system_child = null;
        }
        if (self.microphone_child) |*child| {
            child.kill(self.io);
            self.microphone_child = null;
        }
    }

    fn stopSession(self: *LinuxSession, error_buffer: []u8) bool {
        if (self.stopped) {
            if (self.stop_error) |msg| {
                api.copyZString(error_buffer, msg);
                return true;
            }
            return false;
        }
        self.stopped = true;
        self.closing.store(true, .release);

        self.killChildren();
        if (self.system_thread) |thread| {
            thread.join();
            self.system_thread = null;
        }
        if (self.microphone_thread) |thread| {
            thread.join();
            self.microphone_thread = null;
        }

        var problems: std.ArrayList([]const u8) = .empty;
        defer problems.deinit(self.allocator);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.startWritersIfReadyLocked(true);
        const any_audio = self.writers_started;
        if (any_audio) {
            const system_end = self.origin_seconds + (@as(f64, @floatFromInt(self.system_writer.data_bytes / 4)) / archive_sample_rate_f);
            self.padMicrophoneUntilLocked(system_end);
            self.finishLiveLocked();

            self.system_writer.close(self.io) catch {
                problems.append(self.allocator, "system audio file did not close") catch {};
            };
            self.microphone_writer.close(self.io) catch {
                problems.append(self.allocator, "microphone audio file did not close") catch {};
            };
        } else {
            self.system_writer.cancel(self.io);
            self.microphone_writer.cancel(self.io);
            self.live_system.closeChunk(self.io);
            self.live_microphone.closeChunk(self.io);
            problems.append(self.allocator, "no audio arrived before stop") catch {};
        }

        if (self.state_atomic.load(.acquire) != @intFromEnum(api.State.failed)) {
            self.state_atomic.store(@intFromEnum(api.State.stopped), .release);
        }

        if (problems.items.len > 0) {
            self.stop_error = std.mem.join(self.allocator, "; ", problems.items) catch null;
            if (self.stop_error) |msg| {
                self.logLine(msg);
                api.copyZString(error_buffer, msg);
            } else {
                api.copyZString(error_buffer, "capture stop failed");
            }
            return true;
        }
        return false;
    }

    fn destroy(self: *LinuxSession) void {
        var ignored: [64]u8 = undefined;
        if (!self.stopped) _ = self.stopSession(&ignored);

        for (self.pending_system.items) |item| self.allocator.free(item.pcm);
        self.pending_system.deinit(self.allocator);
        if (self.pending_microphone) |item| self.allocator.free(item.pcm);
        if (self.log_file) |f| f.close(self.io);
        if (self.live_dir) |d| self.allocator.free(d);
        if (self.stop_error) |s| self.allocator.free(s);
        if (self.failure) |f| self.allocator.free(f);
        if (self.microphone_device) |d| self.allocator.free(d);
        if (self.microphone_problem) |p| self.allocator.free(p);
        self.allocator.free(self.system_path);
        self.allocator.free(self.microphone_path);
        self.allocator.destroy(self);
    }
};

fn detectCaptureTool(allocator: Allocator, io: Io) ?CaptureTool {
    const has_pw_cat = commandInPath(allocator, io, "pw-cat");
    const has_parec = commandInPath(allocator, io, "parec");
    if (has_pw_cat and pipewireSocketExists(allocator, io)) return .pw_cat;
    if (has_parec) return .parec;
    if (has_pw_cat) return .pw_cat;
    return null;
}

fn pipewireSocketExists(allocator: Allocator, io: Io) bool {
    const runtime_dir = getEnv("XDG_RUNTIME_DIR") orelse return false;
    const socket_path = std.fs.path.join(allocator, &.{ runtime_dir, "pipewire-0" }) catch return false;
    defer allocator.free(socket_path);
    Io.Dir.cwd().access(io, socket_path, .{}) catch return false;
    return true;
}

fn commandInPath(allocator: Allocator, io: Io, name: []const u8) bool {
    const path_env = getEnv("PATH") orelse return false;
    var iter = std.mem.splitScalar(u8, path_env, ':');
    while (iter.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fs.path.join(allocator, &.{ dir, name }) catch continue;
        defer allocator.free(full);
        Io.Dir.cwd().access(io, full, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
}

fn getEnv(name: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.sliceTo(value, 0);
}

fn runShortCommand(allocator: Allocator, io: Io, argv: []const []const u8) ?[]u8 {
    var child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore }) catch return null;
    defer child.kill(io);
    var buf: [512]u8 = undefined;
    var total: usize = 0;
    if (child.stdout) |stdout| {
        while (total < buf.len) {
            const n = stdout.readStreaming(io, &.{buf[total..]}) catch break;
            if (n == 0) break;
            total += n;
        }
    }
    const term = child.wait(io) catch return null;
    if (term != .exited or term.exited != 0) return null;
    const trimmed = std.mem.trim(u8, buf[0..total], " \t\r\n");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

fn resolveDefaultMonitor(allocator: Allocator, io: Io) ?[]u8 {
    const sink = runShortCommand(allocator, io, &.{ "pactl", "get-default-sink" }) orelse return null;
    defer allocator.free(sink);
    return std.fmt.allocPrint(allocator, "{s}.monitor", .{sink}) catch null;
}

fn resolveDefaultSourceName(allocator: Allocator, io: Io) ?[]u8 {
    return runShortCommand(allocator, io, &.{ "pactl", "get-default-source" });
}

// --- Linux systemd-logind sleep watcher (best-effort; degrades cleanly to no-op) ---

var power_watch_started = std.atomic.Value(bool).init(false);
var power_sleep_requested = std.atomic.Value(bool).init(false);
var power_inhibit_pid = std.atomic.Value(std.c.pid_t).init(0);

fn powerWatchStart(io: Io) void {
    if (power_watch_started.swap(true, .acq_rel)) return;
    const thread = std.Thread.spawn(.{}, powerMonitorThread, .{io}) catch return;
    thread.detach();
}

fn powerMonitorThread(io: Io) void {
    var child = std.process.spawn(io, .{
        .argv = &.{ "gdbus", "monitor", "--system", "--dest", "org.freedesktop.login1", "--object-path", "/org/freedesktop/login1" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return;
    defer child.kill(io);
    const stdout = child.stdout orelse return;
    var buf: [512]u8 = undefined;
    while (true) {
        const n = stdout.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        if (std.mem.indexOf(u8, buf[0..n], "PrepareForSleep (true,)") != null) {
            power_sleep_requested.store(true, .release);
        }
    }
}

fn powerInhibitAcquire(io: Io) void {
    if (power_inhibit_pid.load(.acquire) != 0) return;
    const child = std.process.spawn(io, .{
        .argv = &.{ "systemd-inhibit", "--what=sleep", "--mode=delay", "--who=hushpin", "--why=Closing audio files", "sleep", "infinity" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    if (child.id) |pid| power_inhibit_pid.store(pid, .release);
}

fn sleepRequested() bool {
    return power_sleep_requested.load(.acquire);
}

fn allowSleep() void {
    const pid = power_inhibit_pid.swap(0, .acq_rel);
    if (pid > 0) {
        _ = std.c.kill(pid, std.posix.SIG.TERM);
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
    }
}

// --- Backend VTable entry points ---

fn wrap(session: ?*LinuxSession) ?api.CaptureSession {
    const ptr = session orelse return null;
    return .{ .ptr = @ptrCast(ptr), .vtable = &session_vtable };
}

fn unwrap(ptr: *anyopaque) *LinuxSession {
    return @ptrCast(@alignCast(ptr));
}

fn start(allocator: Allocator, io: Io, config: api.StartConfig, error_buffer: []u8) ?api.CaptureSession {
    const session = LinuxSession.create(allocator, io, config, error_buffer) orelse return null;
    if (!session.startRealCapture(error_buffer)) {
        session.destroy();
        return null;
    }
    return wrap(session);
}

fn testStart(allocator: Allocator, io: Io, config: api.StartConfig, error_buffer: []u8) ?api.CaptureSession {
    return wrap(LinuxSession.create(allocator, io, config, error_buffer));
}

fn stop(ptr: *anyopaque, error_buffer: []u8) bool {
    return unwrap(ptr).stopSession(error_buffer);
}

fn state(ptr: *anyopaque) api.State {
    return @enumFromInt(unwrap(ptr).state_atomic.load(.acquire));
}

fn copyFailure(ptr: *anyopaque, buffer: []u8) bool {
    const self = unwrap(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const msg = self.failure orelse return false;
    api.copyZString(buffer, msg);
    return true;
}

fn microphoneStatus(ptr: *anyopaque, device: []u8, problem: []u8) bool {
    const self = unwrap(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    api.copyZString(device, self.microphone_device orelse "");
    api.copyZString(problem, self.microphone_problem orelse "");
    return self.microphone_problem != null;
}

fn microphoneAvailable(ptr: *anyopaque) bool {
    const self = unwrap(ptr);
    const last = self.last_microphone_sample_ns.load(.acquire);
    if (last == 0) return false;
    const now: i64 = @intCast(Io.Clock.awake.now(self.io).nanoseconds);
    return (now - last) < 2 * std.time.ns_per_s;
}

fn liveChunksReady(ptr: *anyopaque) u64 {
    return unwrap(ptr).live_chunks_ready.load(.acquire);
}

fn liveFailed(ptr: *anyopaque) bool {
    return unwrap(ptr).live_failed.load(.acquire);
}

fn deinit(ptr: *anyopaque) void {
    unwrap(ptr).destroy();
}

fn testFeed(ptr: *anyopaque, microphone: bool, start_seconds: f64, seconds: f64) void {
    const self = unwrap(ptr);
    const channels: usize = if (microphone) 1 else 2;
    const frames_per_step: usize = archive_sample_rate / 10; // 0.1 s steps
    const steps: usize = @intFromFloat(@round(seconds * 10.0));
    const buf = self.allocator.alloc(u8, frames_per_step * channels * 2) catch return;
    defer self.allocator.free(buf);

    for (0..steps) |step| {
        for (0..frames_per_step) |f| {
            const sample_f = 0.1 * @sin(@as(f64, @floatFromInt(f)) * 0.05);
            const sample_i16: i16 = @intFromFloat(sample_f * 32767.0);
            for (0..channels) |ch| {
                const off = (f * channels + ch) * 2;
                std.mem.writeInt(i16, buf[off..][0..2], sample_i16, .little);
            }
        }
        const ts = start_seconds + @as(f64, @floatFromInt(step)) / 10.0;
        self.appendSample(microphone, ts, buf);
    }
}

fn testFail(ptr: *anyopaque, message: [:0]const u8, stream_ended: bool) void {
    const self = unwrap(ptr);
    if (stream_ended) self.stream_ended.store(true, .release);
    self.markFailure(message);
}

// --- Unit tests (run on every OS, including macOS, so the Linux backend is always verified) ---

test "linux backend writes valid CAF archives with microphone silence padding and live WAV chunks" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;

    const dir = ".zig-cache/hushpin-linux-backend-test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir ++ "/live");

    var err_buf: [256]u8 = @splat(0);
    const session = backend.testStart(gpa, io, .{
        .system_path = dir ++ "/system.caf",
        .microphone_path = dir ++ "/microphone.caf",
        .log_path = dir ++ "/recording.log",
        .live_chunk_dir = dir ++ "/live",
        .live_chunk_seconds = 1.0,
    }, &err_buf) orelse return error.TestUnexpectedResult;
    defer session.deinit();

    session.testFeed(false, 0.0, 3.0); // system audio alone for 3 s
    session.testFeed(true, 3.0, 2.0); // late mic joins at 3 s
    session.testFeed(false, 3.0, 2.0);

    var stop_err: [256]u8 = @splat(0);
    try testing.expect(!session.stop(&stop_err));
    try testing.expectEqual(api.State.stopped, session.state());
    try testing.expectEqual(@as(u64, 5), session.liveChunksReady());
    try testing.expect(!session.liveFailed());

    const sys_stat = try Io.Dir.cwd().statFile(io, dir ++ "/system.caf", .{});
    const mic_stat = try Io.Dir.cwd().statFile(io, dir ++ "/microphone.caf", .{});
    const sys_sec = @as(f64, @floatFromInt(sys_stat.size - caf_header_bytes)) / (48000.0 * 4.0);
    const mic_sec = @as(f64, @floatFromInt(mic_stat.size - caf_header_bytes)) / (48000.0 * 2.0);
    try testing.expectApproxEqAbs(@as(f64, 5.0), sys_sec, 0.25);
    try testing.expectApproxEqAbs(@as(f64, 5.0), mic_sec, 0.25);

    // Verify chunk 1 WAV header & size (16 kHz mono float32 = 64000 bytes + 44 header)
    const wav_stat = try Io.Dir.cwd().statFile(io, dir ++ "/live/chunk-000001-system.wav", .{});
    try testing.expectEqual(@as(u64, wav_header_bytes + 16000 * 4), wav_stat.size);
}

test "linux backend preserves first capture failure across repeated stop calls" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;

    const dir = ".zig-cache/hushpin-linux-failure-test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);

    var err_buf: [256]u8 = @splat(0);
    const session = backend.testStart(gpa, io, .{
        .system_path = dir ++ "/system.caf",
        .microphone_path = dir ++ "/microphone.caf",
        .log_path = dir ++ "/recording.log",
    }, &err_buf) orelse return error.TestUnexpectedResult;
    defer session.deinit();

    session.testFeed(false, 0.0, 1.2);
    session.testFail("first failure", true);
    session.testFail("second failure", false);
    try testing.expectEqual(api.State.failed, session.state());

    var stop_err: [256]u8 = @splat(0);
    try testing.expect(!session.stop(&stop_err));
    try testing.expect(!session.stop(&stop_err)); // idempotent

    var fail_buf: [256]u8 = @splat(0);
    try testing.expect(session.copyFailure(&fail_buf));
    try testing.expectEqualStrings("first failure", std.mem.sliceTo(&fail_buf, 0));
}
