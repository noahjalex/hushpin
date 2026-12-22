const std = @import("std");
const core = @import("hushpin_core");

const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]u8,
};

extern "c" fn localtime_r(timer: *const std.c.time_t, result: *Tm) ?*Tm;
extern "c" fn mktime(tm: *Tm) std.c.time_t;

const Cli = struct {
    rc: *core.RecordingCore,
    io: std.Io,
    /// Process-lifetime scratch for argument rewriting.
    arena: std.mem.Allocator,
    home: []const u8,
    args: []const []const u8,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    _ = std.c.umask(0o077); // recordings and transcripts are private, including files AVAssetWriter creates

    const all_args = try init.minimal.args.toSlice(init.arena.allocator());
    if (all_args.len < 2) return usage();

    const home = init.environ_map.get("HOME") orelse return error.HomeDirectoryUnavailable;
    const data_dir = if (init.environ_map.get("HUSHPIN_DATA_DIR")) |dir| try gpa.dupe(u8, dir) else try std.fs.path.join(gpa, &.{ home, ".local", "share", "hushpin" });
    defer gpa.free(data_dir);

    var recording_core = try core.initRecordingCore(gpa, init.io, data_dir);
    defer core.deinitRecordingCore(&recording_core);

    var cli: Cli = .{ .rc = &recording_core, .io = init.io, .arena = init.arena.allocator(), .home = home, .args = all_args[2..] };
    run(&cli, all_args[1]) catch |err| explainAndExit(&cli, err);
}

fn run(cli: *Cli, command: []const u8) !void {
    const commands = .{
        .{ "record", record },     .{ "capture", capture },       .{ "list", list },
        .{ "watch", watch },       .{ "finish", finish },         .{ "cleanup", cleanup },
        .{ "mix", mix },           .{ "transcribe", transcribe },
    };

    inline for (commands) |entry| if (std.mem.eql(u8, command, entry[0])) return entry[1](cli);
    return usage();
}

fn explainAndExit(cli: *Cli, err: anyerror) noreturn {
    switch (err) {
        error.ModelNotFound => fail("Whisper model not found. Download it to {s}/.local/share/whisper.cpp/ (live: {s}, final: {s}) or pass --live-model/--model PATH. Hushpin never downloads models.\n", .{ cli.home, core.default_live_model_file, core.default_batch_model_file }),
        error.CaptureActive => fail("That session is still capturing. Stop it in its recording process first.\n", .{}),
        error.SessionActive => fail("That session is still owned by a capture or processing process.\n", .{}),
        error.SessionNotFound => fail("No such session. Run hushpin list.\n", .{}),
        error.UnownedSessionDirectory => fail("Not a Hushpin-owned session under {s}.\n", .{cli.rc.data_dir}),
        error.CaptureStartFailed => if (@import("builtin").os.tag == .macos)
            fail("Capture did not start. Check microphone and screen-recording permission.\n", .{})
        else
            fail("Capture did not start. Check that PipeWire (`pw-cat`) or PulseAudio (`parec`) is running and audio devices are available.\n", .{}),
        error.Usage => {
            usage() catch {};
            std.process.exit(2);
        },
        else => fail("hushpin: {s}\n", .{@errorName(err)}),
    }
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}

/// Removes `--name VALUE` from args and returns VALUE.
fn takeOption(cli: *Cli, names: []const []const u8) !?[]const u8 {
    for (cli.args, 0..) |arg, index| for (names) |name| if (std.mem.eql(u8, arg, name)) {
        if (index + 1 >= cli.args.len) return error.Usage;
        const value = cli.args[index + 1];
        cli.args = try std.mem.concat(cli.arena, []const u8, &.{ cli.args[0..index], cli.args[index + 2 ..] });
        return value;
    };
    return null;
}

/// Removes a `--flag` from args and reports whether it was present.
fn takeFlag(cli: *Cli, name: []const u8) !bool {
    for (cli.args, 0..) |arg, index| if (std.mem.eql(u8, arg, name)) {
        cli.args = try std.mem.concat(cli.arena, []const u8, &.{ cli.args[0..index], cli.args[index + 1 ..] });
        return true;
    };
    return false;
}

fn noMoreArgs(cli: *Cli) !void {
    if (cli.args.len != 0) return error.Usage;
}

/// Resolves `-s N` (from `hushpin list`), a session id, or a session path; caller owns the directory.
fn takeSession(cli: *Cli) ![]u8 {
    if (try takeOption(cli, &.{ "-s", "--select" })) |value| {
        const number = std.fmt.parseInt(usize, value, 10) catch 0;
        const recordings = try core.getRecentRecordings(cli.rc);
        defer core.deinitRecordings(cli.rc, recordings);
        if (number == 0 or number > recordings.len) fail("No recording {d}. Run hushpin list.\n", .{number});
        return cli.rc.allocator.dupe(u8, recordings[number - 1].directory);
    }

    if (cli.args.len == 0) return error.Usage;
    const session = cli.args[0];
    cli.args = cli.args[1..];
    return core.resolveSessionDirectory(cli.rc, session);
}

fn modelPath(cli: *Cli, option: ?[]const u8, default_file: []const u8) ![]u8 {
    if (option) |path| return cli.rc.allocator.dupe(u8, path);
    return core.defaultModelPath(cli.rc.allocator, cli.home, default_file);
}

fn writeJsonLine(io: std.Io, value: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try std.json.Stringify.value(value, .{}, &stdout.interface);
    try stdout.interface.writeAll("\n");
    try stdout.interface.flush();
}

/// Set by signal handlers (atomic stores only); the owning control loop acts on them.
var interrupted = std.atomic.Value(bool).init(false);
var terminated = std.atomic.Value(bool).init(false);
/// Skips remaining live transcription: SIGTERM/SIGHUP, or Ctrl-C while already stopping.
var defer_live = std.atomic.Value(bool).init(false);
var stopping = std.atomic.Value(bool).init(false);

fn onInterrupt(_: std.posix.SIG) callconv(.c) void {
    if (interrupted.swap(true, .acq_rel) or stopping.load(.acquire)) defer_live.store(true, .release);
}

fn onTerminate(_: std.posix.SIG) callconv(.c) void {
    terminated.store(true, .release);
    defer_live.store(true, .release);
}

/// SIGINT stops (a second one defers live transcription); SIGTERM and SIGHUP (shutdown, closed terminal) stop
/// and put audio first. SIGHUP stays ignored under nohup.
fn installStopSignals() void {
    const interrupt: std.posix.Sigaction = .{ .handler = .{ .handler = onInterrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
    const terminate: std.posix.Sigaction = .{ .handler = .{ .handler = onTerminate }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &interrupt, null);
    std.posix.sigaction(.TERM, &terminate, null);
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, &terminate, &previous);
    if (previous.handler.handler == std.posix.SIG.IGN) std.posix.sigaction(.HUP, &previous, null);
}

/// What a submitted line asks for. Anything else is explained, never echoed.
const LineCommand = enum { stop, retry, unknown };

fn classifyLine(line: []const u8) LineCommand {
    const text = std.mem.trim(u8, line, " \t\r\n");
    if (text.len == 0) return .stop;
    if (std.mem.eql(u8, text, "retry")) return .retry;
    return .unknown;
}

/// Collects stdin bytes into lines without blocking for a newline. Overlong lines count as unknown input.
const LineReader = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,
    overflowed: bool = false,

    /// Returns the command for the line this byte completes, if any.
    fn push(reader: *LineReader, byte: u8) ?LineCommand {
        if (byte == '\n') {
            defer reader.* = .{};
            return if (reader.overflowed) .unknown else classifyLine(reader.buffer[0..reader.len]);
        }
        if (reader.len == reader.buffer.len) reader.overflowed = true else {
            reader.buffer[reader.len] = byte;
            reader.len += 1;
        }
        return null;
    }
};

/// Waits until Return on an empty line, a signal, capture failure, system sleep, or `deadline` ends the recording.
/// Polls stdin with a short timeout, so nothing blocks on partial input. Closed stdin keeps recording.
fn waitForStop(cli: *Cli, session: *core.Session, read_stdin: bool, deadline: ?std.Io.Clock.Timestamp) !core.StopReason {
    var reader: LineReader = .{};
    var stdin_open = read_stdin;
    while (true) {
        if (terminated.load(.acquire)) return .terminated;
        if (interrupted.load(.acquire)) return .interrupted;
        if (core.captureFailed(session)) return .capture_failed;
        if (core.sleepRequested()) return .system_sleep;
        if (deadline) |at| if (at.compare(.lte, std.Io.Clock.awake.now(cli.io).withClock(.awake))) return .duration_elapsed;

        if (!stdin_open) {
            cli.io.sleep(.fromMilliseconds(200), .awake) catch {};
            continue;
        }
        var poll_fd: [1]std.c.pollfd = .{.{ .fd = std.c.STDIN_FILENO, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&poll_fd, 1, 200) <= 0) continue; // timeout or EINTR from a signal
        var bytes: [256]u8 = undefined;
        const count = std.c.read(std.c.STDIN_FILENO, &bytes, bytes.len);
        if (count < 0) {
            if (std.posix.errno(count) == .INTR or std.posix.errno(count) == .AGAIN) continue;
            stdin_open = false;
            continue;
        }
        if (count == 0) {
            std.debug.print("Input closed; still recording. Stop with Ctrl-C or: kill {d}\n", .{std.c.getpid()});
            stdin_open = false;
            continue;
        }
        for (bytes[0..@intCast(count)]) |byte| switch (reader.push(byte) orelse continue) {
            .stop => return .requested,
            .retry => {
                const live = try core.retryLiveTranscription(session);
                std.debug.print("live: {s}{s}\n", .{ @tagName(live), if (live == .failed) "; retrying" else "" });
            },
            .unknown => std.debug.print("Still recording; that input was ignored. To stop, press Return on an empty line (Ctrl-U clears typed text) or press Ctrl-C.{s}\n", .{if (session.live != null) " Type retry and Return to retry failed live transcription." else ""}),
        };
    }
}

/// Stops through the shared cleanup path and reports the outcome. Exits nonzero when capture failed.
fn stopAndReport(session: *core.Session, reason: core.StopReason) !void {
    switch (reason) {
        .capture_failed => std.debug.print("Capture failed; closing the retained audio files...\n", .{}),
        .system_sleep => std.debug.print("The system is going to sleep; ending the recording and closing the audio files...\n", .{}),
        .terminated => std.debug.print("Termination requested; closing the audio files...\n", .{}),
        else => std.debug.print("Stopping capture and closing the audio files...{s}\n", .{if (session.live != null) " Press Ctrl-C to skip remaining live transcription." else ""}),
    }

    stopping.store(true, .release);
    const result = try core.stopSession(session, .{ .reason = reason, .defer_live = &defer_live });
    std.debug.print("capture: {s} ({s})\n", .{ @tagName(result.capture), @tagName(result.reason) });
    if (result.capture_error) |message| std.debug.print("capture error: {s}\n", .{message});
    if (result.cleanup_error) |message| if (result.capture_error == null or !std.mem.eql(u8, message, result.capture_error.?)) std.debug.print("cleanup error: {s}\n", .{message});
    if (result.reason == .system_sleep) std.debug.print("The recording ended at sleep and does not continue after wake.\n", .{});
    if (result.live != .disabled) std.debug.print("live: {s}{s}\n", .{ @tagName(result.live), if (result.live_chunks_pending > 0) " (unfinished chunks kept on disk)" else "" });
    std.debug.print("system: {s}\nmicrophone: {s}\nlog: {s}/recording.log\nNext: hushpin finish {s}\n", .{ result.tracks.system_path, result.tracks.microphone_path, session.directory, session.sessionId() });
    if (result.capture == .failed) std.process.exit(1);
}

fn startOwnedSession(cli: *Cli, options: core.SessionOptions) !*core.Session {
    switch (try core.startSession(cli.rc, options)) {
        .started => |session| return session,
        .already_active => |active| {
            defer active.deinit();
            try writeJsonLine(cli.io, active.value);
            fail("A capture is already active: {s} (pid {d}). Attach with: hushpin watch {s} --json\n", .{ active.value.session_id, active.value.owner_pid, active.value.session_id });
        },
    }
}

fn record(cli: *Cli) !void {
    const live = try takeFlag(cli, "--live");
    const chunk_option = try takeOption(cli, &.{"--chunk-seconds"});
    const model_option = try takeOption(cli, &.{"--live-model"});
    try noMoreArgs(cli);

    const chunk_seconds = if (chunk_option) |value| std.fmt.parseFloat(f64, value) catch return error.Usage else 5;
    if (!(chunk_seconds > 0)) return error.Usage;

    const model = try modelPath(cli, model_option, core.default_live_model_file);
    defer cli.rc.allocator.free(model);

    const session = try startOwnedSession(cli, .{ .live = live, .live_chunk_ms = @intFromFloat(chunk_seconds * 1000), .live_model_path = if (live) model else null });
    defer core.deinitSession(session);
    installStopSignals();
    try writeJsonLine(cli.io, session.descriptor());
    std.debug.print("Recording to {s}.\nPress Return on an empty line or Ctrl-C to stop.{s}\nAttach elsewhere with: hushpin watch {s} --json\n", .{ session.directory, if (live) " Type retry and Return to retry failed live transcription." else "", session.sessionId() });
    try stopAndReport(session, try waitForStop(cli, session, true, null));
}

fn capture(cli: *Cli) !void {
    const seconds: u64 = if (cli.args.len > 0) std.fmt.parseInt(u64, cli.args[0], 10) catch return error.Usage else 5;
    if (cli.args.len > 1) return error.Usage;

    const session = try startOwnedSession(cli, .{});
    defer core.deinitSession(session);
    installStopSignals();

    std.debug.print("recording {s} for {d}s\n", .{ session.directory, seconds });
    const deadline = std.Io.Clock.Timestamp.fromNow(cli.io, .{ .raw = .fromSeconds(@intCast(seconds)), .clock = .awake });
    try stopAndReport(session, try waitForStop(cli, session, false, deadline));
}

fn list(cli: *Cli) !void {
    try noMoreArgs(cli);
    const recordings = try core.getRecentRecordings(cli.rc);
    defer core.deinitRecordings(cli.rc, recordings);

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(cli.io, &buffer);
    const out = &stdout.interface;

    if (recordings.len == 0) try out.print("No recordings in {s}\n", .{cli.rc.data_dir});
    const now_ns = std.Io.Clock.real.now(cli.io).nanoseconds;
    for (recordings, 1..) |files, number| try writeRecordingLine(out, number, files, now_ns);
    try out.flush();
}

/// Emits newline-delimited snapshots, initially and on each revision. Exits 2 if the owner dies mid-stage.
fn watch(cli: *Cli) !void {
    _ = try takeFlag(cli, "--json"); // JSON is the only output format
    const directory = try takeSession(cli);
    defer cli.rc.allocator.free(directory);
    try noMoreArgs(cli);

    var subscription = core.subscribeSession(cli.rc, directory);
    while (subscription.next() catch |err| {
        if (err != error.OwnerLost) return err;
        std.debug.print("hushpin watch: the session owner exited while a stage was in progress; capture or processing was interrupted. The last snapshot is unchanged.\n", .{});
        std.process.exit(2);
    }) |snapshot| {
        defer snapshot.deinit();
        try writeJsonLine(cli.io, snapshot.value);
    }
}

/// Takes an optional output path relative to the command directory, defaulting to a session artifact.
fn takeOutputPath(cli: *Cli, directory: []const u8, default_name: []const u8) ![]const u8 {
    if (cli.args.len > 1) return error.Usage;
    if (cli.args.len == 1) {
        const output = cli.args[0];
        cli.args = cli.args[1..];
        return output;
    }
    return std.fs.path.join(cli.arena, &.{ directory, default_name });
}

fn hasSessionSelection(cli: *const Cli) bool {
    for (cli.args) |arg| if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--select")) return true;
    return false;
}

/// Mixes and transcribes into the session, then optionally exports the completed transcript.
fn finish(cli: *Cli) !void {
    const model = try modelPath(cli, try takeOption(cli, &.{"--model"}), core.default_batch_model_file);
    defer cli.rc.allocator.free(model);
    const directory = try takeSession(cli);
    defer cli.rc.allocator.free(directory);

    const output = try takeOutputPath(cli, directory, "transcript.txt");
    const canonical = try std.fs.path.join(cli.arena, &.{ directory, "transcript.txt" });
    const exporting = !std.mem.eql(u8, output, canonical);
    if (exporting) try core.processing.ensureDistinctOutput(cli.io, output, &.{});

    const transcript = try core.finalizeTranscript(cli.rc, directory, .{ .model_path = model });
    defer cli.rc.allocator.free(transcript);

    if (exporting) {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(cli.io, transcript, cli.rc.allocator, .limited(64 * 1024 * 1024));
        defer cli.rc.allocator.free(bytes);
        try core.processing.writeFileAtomically(cli.rc.allocator, cli.io, output, bytes, false);
    }
    std.debug.print("transcript: {s}\n", .{output});
}

fn cleanup(cli: *Cli) !void {
    const directory = try takeSession(cli);
    defer cli.rc.allocator.free(directory);
    try noMoreArgs(cli);

    try core.cleanupSessionAudio(cli.rc, directory);
    std.debug.print("removed audio from {s}; transcripts are kept\n", .{directory});
}

fn mix(cli: *Cli) !void {
    const allocator = cli.rc.allocator;
    if (hasSessionSelection(cli)) {
        const directory = try takeSession(cli);
        defer allocator.free(directory);
        const output = try takeOutputPath(cli, directory, "audio/mixed.m4a");
        const system = try std.fs.path.join(allocator, &.{ directory, "audio", "system.caf" });
        defer allocator.free(system);
        const microphone = try std.fs.path.join(allocator, &.{ directory, "audio", "microphone.caf" });
        defer allocator.free(microphone);

        try core.mixRecording(cli.rc, .{ .system_path = system, .microphone_path = microphone }, output);
        std.debug.print("mixed: {s}\n", .{output});
        return;
    }

    if (cli.args.len < 3 or cli.args.len > 4) return error.Usage;
    const offset: i64 = if (cli.args.len == 4) std.fmt.parseInt(i64, cli.args[3], 10) catch return error.Usage else 0;
    try core.mixRecording(cli.rc, .{ .system_path = cli.args[1], .microphone_path = cli.args[0], .microphone_offset_ns = offset }, cli.args[2]);
    std.debug.print("mixed: {s}\n", .{cli.args[2]});
}

fn transcribe(cli: *Cli) !void {
    const allocator = cli.rc.allocator;
    if (hasSessionSelection(cli)) {
        const model = try modelPath(cli, try takeOption(cli, &.{"--model"}), core.default_batch_model_file);
        defer allocator.free(model);
        const directory = try takeSession(cli);
        defer allocator.free(directory);
        const output = try takeOutputPath(cli, directory, "transcript.txt");
        const audio = try std.fs.path.join(allocator, &.{ directory, "audio", "mixed.m4a" });
        defer allocator.free(audio);

        if (!core.processing.isNonemptyFile(cli.io, audio)) fail("{s} has no mixed audio. Run hushpin mix first.\n", .{directory});
        if (!core.processing.isNonemptyFile(cli.io, model)) return error.ModelNotFound;

        try core.transcribeRecording(cli.rc, audio, model, output);
        std.debug.print("transcript: {s}\n", .{output});
        return;
    }

    if (cli.args.len != 3) return error.Usage;
    try core.transcribeRecording(cli.rc, cli.args[0], cli.args[1], cli.args[2]);
    std.debug.print("transcript: {s}\n", .{cli.args[2]});
}

test "submitted lines stop, retry, or are explained, including partial and overlong input" {
    var reader: LineReader = .{};
    for ("  \t\r") |byte| try std.testing.expect(reader.push(byte) == null);
    try std.testing.expectEqual(LineCommand.stop, reader.push('\n').?);
    for (" retry ") |byte| _ = reader.push(byte);
    try std.testing.expectEqual(LineCommand.retry, reader.push('\n').?);
    for (":w\x1b[A\x7f") |byte| try std.testing.expect(reader.push(byte) == null); // partial: no newline yet
    try std.testing.expectEqual(LineCommand.unknown, reader.push('\n').?);
    try std.testing.expectEqual(LineCommand.stop, reader.push('\n').?); // the next empty line stops
    for (0..1000) |_| _ = reader.push(' ');
    try std.testing.expectEqual(LineCommand.unknown, reader.push('\n').?); // overlong never stops by truncation
}

fn localTime(ns: i96) Tm {
    const seconds: std.c.time_t = @intCast(@divFloor(ns, std.time.ns_per_s));
    var tm: Tm = undefined;
    _ = localtime_r(&seconds, &tm);
    return tm;
}

/// Writes one `hushpin list` line, e.g. `1. Today, 12:17pm - system-audio + mic (30m ago)`.
fn writeRecordingLine(out: *std.Io.Writer, number: usize, files: core.RecordingFiles, now_ns: i96) !void {
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const started = localTime(files.started_at_ns);
    const now = localTime(now_ns);

    var yesterday = now;
    yesterday.tm_mday -= 1;
    yesterday.tm_hour = 12; // ponytail: noon avoids DST edges when normalizing
    yesterday.tm_isdst = -1;
    _ = mktime(&yesterday);

    try out.print("{d}. ", .{number});
    if (started.tm_year == now.tm_year and started.tm_yday == now.tm_yday) {
        try out.writeAll("Today");
    } else if (started.tm_year == yesterday.tm_year and started.tm_yday == yesterday.tm_yday) {
        try out.writeAll("Yesterday");
    } else {
        try out.print("{s} {d}", .{ months[@intCast(started.tm_mon)], started.tm_mday });
        if (started.tm_year != now.tm_year) try out.print(", {d}", .{started.tm_year + 1900});
    }

    const hour12 = if (@mod(started.tm_hour, 12) == 0) 12 else @mod(started.tm_hour, 12);
    try out.print(", {d}:{d:0>2}{s} - ", .{ hour12, @as(u32, @intCast(started.tm_min)), if (started.tm_hour < 12) "am" else "pm" });

    const labels = [_]struct { []const u8, ?[]u8 }{
        .{ "system-audio", files.system_path },
        .{ "mic", files.microphone_path },
        .{ "mixed-audio", files.mixed_path },
        .{ "live-transcript", files.live_transcript_path },
        .{ "transcript", files.transcript_path },
    };
    var any = false;
    for (labels) |label| if (label[1] != null) {
        if (any) try out.writeAll(" + ");
        try out.writeAll(label[0]);
        any = true;
    };
    if (!any) try out.writeAll("empty");

    const age: u64 = @intCast(@max(0, @divFloor(now_ns - files.started_at_ns, std.time.ns_per_s)));
    if (age < 60) try out.print(" ({d}s ago)\n", .{age})
    else if (age < 60 * 60) try out.print(" ({d}m ago)\n", .{age / 60})
    else if (age < 24 * 60 * 60) try out.print(" ({d}h ago)\n", .{age / 3600})
    else try out.print(" ({d}d ago)\n", .{age / 86400});
}

fn usage() !void {
    std.debug.print(
        \\Usage:
        \\  hushpin record [--live] [--chunk-seconds N] [--live-model PATH]
        \\                                         own one capture; prints the session descriptor
        \\  hushpin watch SESSION|-s N [--json]    newline-delimited session snapshots; no audio capture
        \\  hushpin finish SESSION|-s N [OUTPUT] [--model PATH]
        \\                                         mix + transcribe; optionally export the transcript
        \\  hushpin cleanup SESSION|-s N           delete a stopped session's audio; keep text
        \\  hushpin list
        \\  hushpin capture [seconds]
        \\  hushpin mix -s N [OUTPUT] | mix MIC SYSTEM OUTPUT [MIC_OFFSET_NS]
        \\  hushpin transcribe -s N [OUTPUT] [--model PATH] | transcribe AUDIO MODEL OUTPUT
        \\SESSION is a session id (recording-...) or directory; N is a number from hushpin list.
        \\Selected outputs default to the session; explicit paths are relative to this directory.
        \\finish produces a transcript. Existing outputs are not overwritten.
        \\
    , .{});
}

fn localNs(year: c_int, month: c_int, day: c_int, hour: c_int, minute: c_int) i96 {
    var tm = std.mem.zeroes(Tm);
    tm.tm_year = year - 1900;
    tm.tm_mon = month - 1;
    tm.tm_mday = day;
    tm.tm_hour = hour;
    tm.tm_min = minute;
    tm.tm_isdst = -1;
    return @as(i96, mktime(&tm)) * std.time.ns_per_s;
}

fn expectLine(expected: []const u8, files: core.RecordingFiles, now_ns: i96) !void {
    var buffer: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try writeRecordingLine(&out, 1, files, now_ns);
    try std.testing.expectEqualStrings(expected, out.buffered());
}

test "list line dates, files, and ages" {
    var directory = "dir".*;
    var path = "p".*;
    const now = localNs(2025, 9, 28, 12, 47);
    var files: core.RecordingFiles = .{ .directory = &directory, .started_at_ns = localNs(2025, 9, 28, 12, 17), .system_path = &path, .microphone_path = &path };
    try expectLine("1. Today, 12:17pm - system-audio + mic (30m ago)\n", files, now);

    files = .{ .directory = &directory, .started_at_ns = localNs(2025, 9, 27, 13, 0), .mixed_path = &path };
    try expectLine("1. Yesterday, 1:00pm - mixed-audio (23h ago)\n", files, now);

    files = .{ .directory = &directory, .started_at_ns = localNs(2025, 9, 18, 15, 0), .transcript_path = &path };
    try expectLine("1. Sep 18, 3:00pm - transcript (9d ago)\n", files, now);

    files = .{ .directory = &directory, .started_at_ns = localNs(2024, 12, 31, 0, 5) };
    try expectLine("1. Dec 31, 2024, 12:05am - empty (271d ago)\n", files, now);

    // Yesterday across a year boundary.
    try expectLine("1. Yesterday, 12:05am - empty (1d ago)\n", files, localNs(2025, 1, 1, 9, 0));

    files = .{ .directory = &directory, .started_at_ns = now };
    const cases = [_]struct { i96, []const u8 }{
        .{ 59, "59s" }, .{ 60, "1m" }, .{ 59 * 60, "59m" }, .{ 60 * 60, "1h" },
        .{ 23 * 3600, "23h" }, .{ 24 * 3600, "1d" }, .{ 3 * 86400, "3d" },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        try writeRecordingLine(&out, 1, files, now + case[0] * std.time.ns_per_s);
        const expected = try std.fmt.allocPrint(std.testing.allocator, "({s} ago)\n", .{case[1]});
        defer std.testing.allocator.free(expected);
        try std.testing.expect(std.mem.endsWith(u8, out.buffered(), expected));
    }
}
