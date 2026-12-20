/// Fuzzing test.
///
/// Drives the real CLI entry point (`main.run`) exactly like the integration
/// tests in `main.zig` do — through Config parsing, pattern library
/// compilation, file opening, encoding detection and matching.
///
/// Only the "file" subcommand is exercised: "file" and "stdin" share the
/// same underlying `matchStrings` code path, and mocking stdin reliably is
/// much harder than writing bytes to a temp file, so testing "file" gives
/// the same coverage for a fraction of the complexity.
///
/// Input is decoded through `std.testing.Smith` (same in fuzz and smoke-test modes):
///   1. macro index — `smith.valueRangeAtMost(u8, 0, len(KNOWN_MACROS) - 1)`
///      (`KNOWN_MACROS` is generated from `patterns/*.patterns` in build.zig)
///   2. flags byte  — `smith.value(u8)`; bits0-4 pick CLI options and bits5-7 the
///                    file encoding. The layout lives in `fuzz_encoding.zig`
///                    (`CliFlags`, `FileEncoding`, `flagsByte`), which `build.zig`
///                    shares when it emits the corpus.
///   3. subject     — zero or more chunks until `smith.eos()` returns true:
///        eos=false, chunk_len (1..255), chunk bytes, …, eos=true
///
/// Corpus entries for smoke tests (`zig build test` without `--fuzz`) use Smith
/// wire format and are generated at build time in `build.zig` (`fuzz_corpus.all`).
///
/// Invariants (oracle):
///   - panic / abort are not allowed
///   - memory leak is not allowed (detected by the arena/GPA)
///   - report unexpected CLI errors, compare equivalent file encodings, and
///     check the schema and record count of successful JSONL output
const std = @import("std");
const builtin = @import("builtin");
const app = @import("main.zig");
const encoding = @import("encoding.zig");
const frontend = @import("frontend.zig");
const pattern_macros = @import("fuzz_macros");
const fuzz_corpus = @import("fuzz_corpus");
const fuzz_encoding = @import("fuzz_encoding.zig");

const KNOWN_MACROS = pattern_macros.names;

const WATCHDOG_TIMEOUT_NS: i128 = 5 * std.time.ns_per_s;
const FUZZ_ACTIVE_ROOT = ".zig-cache/tmp/.fuzz-active";

/// Fuzzer context: stores state shared across iterations within a process.
const FuzzCtx = struct {
    tmp_dir: *std.testing.TmpDir,
    watchdog_spawned: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    iteration_start_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
};

threadlocal var fuzz_input_basename_buf: [32]u8 = undefined;
threadlocal var fuzz_input_basename_len: usize = 0;

fn threadInputBasename() [:0]const u8 {
    if (fuzz_input_basename_len == 0) {
        const written = std.mem.print(&fuzz_input_basename_buf, "fuzz_{d}.log", .{
            std.Thread.getCurrentId(),
        }) catch unreachable;
        fuzz_input_basename_buf[written.len] = 0;
        fuzz_input_basename_len = written.len;
    }
    return fuzz_input_basename_buf[0..fuzz_input_basename_len :0];
}

var g_ctx: *FuzzCtx = undefined;
var watchdog_stop = std.atomic.Value(bool).init(false);
var interrupt_requested = std.atomic.Value(bool).init(false);
var interrupt_cleanup_done = std.atomic.Value(bool).init(false);
var active_tmp_dir: ?*std.testing.TmpDir = null;
var active_registry_path: [128]u8 = undefined;
var active_registry_path_len: usize = 0;

const SIGINT_CLEANUP_SUPPORTED = @hasDecl(std.posix, "sigaction") and @hasDecl(std.posix.SIG, "INT");

fn processId() std.posix.pid_t {
    return switch (builtin.target.os.tag) {
        .linux => std.os.linux.getpid(),
        .macos, .ios, .tvos, .watchos, .visionos => blk: {
            const rc = std.c.getpid();
            break :blk @intCast(rc);
        },
        else => @compileError("fuzz temp cleanup unsupported on this OS"),
    };
}

fn isProcessAlive(pid: std.posix.pid_t) bool {
    if (builtin.target.os.tag == .linux) {
        var path_buf: [64]u8 = undefined;
        const path = std.mem.print(&path_buf, "/proc/{d}", .{pid}) catch return true;
        std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return false;
        return true;
    }
    return true;
}

fn cleanupStaleFuzzTmpDirs() void {
    const io = std.testing.io;
    var tmp_root = std.Io.Dir.cwd().openDir(io, ".zig-cache/tmp", .{}) catch return;
    defer tmp_root.close(io);
    var active_root = tmp_root.createDirPathOpen(io, ".fuzz-active", .{
        .open_options = .{ .iterate = true },
    }) catch return;
    defer active_root.close(io);

    var it = active_root.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        if (isProcessAlive(pid)) continue;

        const registry = active_root.readFileAlloc(io, entry.name, std.testing.allocator, .unlimited) catch continue;
        defer std.testing.allocator.free(registry);
        const sub_path = std.mem.trim(u8, registry, " \t\r\n");
        if (sub_path.len == 0) continue;

        tmp_root.deleteTree(io, sub_path) catch {};
        active_root.deleteFile(io, entry.name) catch {};
    }
}

fn registerActiveFuzzTmpDir(tmp_dir: *std.testing.TmpDir) void {
    const io = std.testing.io;
    const pid = processId();
    const written = std.mem.print(
        &active_registry_path,
        FUZZ_ACTIVE_ROOT ++ "/{d}",
        .{pid},
    ) catch return;
    active_registry_path_len = written.len;
    active_tmp_dir = tmp_dir;

    var tmp_root = std.Io.Dir.cwd().openDir(io, ".zig-cache/tmp", .{}) catch return;
    defer tmp_root.close(io);
    var active_root = tmp_root.createDirPathOpen(io, ".fuzz-active", .{}) catch return;
    defer active_root.close(io);

    var pid_buf: [32]u8 = undefined;
    const pid_name = std.mem.print(&pid_buf, "{d}", .{pid}) catch return;
    var registry = active_root.createFile(io, pid_name, .{}) catch return;
    defer registry.close(io);
    var write_buf: [64]u8 = undefined;
    var file_writer = registry.writer(io, &write_buf);
    file_writer.interface.writeAll(tmp_dir.sub_path[0..]) catch {};
    file_writer.interface.flush() catch {};
}

fn unregisterActiveFuzzTmpDir() void {
    if (active_registry_path_len == 0) return;
    const io = std.testing.io;
    std.Io.Dir.cwd().deleteFile(io, active_registry_path[0..active_registry_path_len]) catch {};
    active_registry_path_len = 0;
    active_tmp_dir = null;
}

fn cleanupActiveFuzzTmpDir() void {
    if (active_tmp_dir) |dir| {
        dir.cleanup();
        active_tmp_dir = null;
    }
    unregisterActiveFuzzTmpDir();
}

fn finishAfterInterrupt() noreturn {
    if (interrupt_cleanup_done.swap(true, .release)) std.process.exit(130);
    cleanupActiveFuzzTmpDir();
    std.process.exit(130);
}

const SigintCleanup = if (SIGINT_CLEANUP_SUPPORTED) struct {
    var prev_int: std.posix.Sigaction = undefined;
    var prev_term: std.posix.Sigaction = undefined;
    var installed = false;

    fn interruptHandler(sig: std.posix.SIG) callconv(.c) void {
        _ = sig;
        interrupt_requested.store(true, .release);
    }

    fn install() void {
        const act = std.posix.Sigaction{
            .handler = .{ .handler = interruptHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &act, if (installed) null else &prev_int);
        if (@hasDecl(std.posix.SIG, "TERM")) {
            std.posix.sigaction(.TERM, &act, if (installed) null else &prev_term);
        }
        installed = true;
    }

    fn restore() void {
        if (!installed) return;
        std.posix.sigaction(.INT, &prev_int, null);
        if (@hasDecl(std.posix.SIG, "TERM")) {
            std.posix.sigaction(.TERM, &prev_term, null);
        }
        installed = false;
    }
} else struct {
    fn install() void {}
    fn restore() void {}
};

fn watchdogLoop() void {
    while (!watchdog_stop.load(.acquire)) {
        if (interrupt_requested.load(.acquire)) {
            const start = g_ctx.iteration_start_ns.load(.acquire);
            if (start == 0) finishAfterInterrupt();
        }
        std.Io.sleep(std.testing.io, .{ .nanoseconds = 200 * std.time.ns_per_ms }, .real) catch return;
        if (watchdog_stop.load(.acquire)) return;
        const start = g_ctx.iteration_start_ns.load(.acquire);
        if (start == 0) continue; // no iteration in flight right now
        const now = std.Io.Clock.real.now(std.testing.io);
        if (now.nanoseconds - start > WATCHDOG_TIMEOUT_NS) {
            std.debug.print("WATCHDOG: iteration exceeded timeout, see last 'fuzz input:' line above for the offending bytes\n", .{});
            std.process.abort(); // SIGABRT -> hard crash instead of silent hang
        }
    }
}

/// Single fuzz iteration. Called by fuzzer with mutated bytes.
fn fuzzOne(ctx: *FuzzCtx, smith: *std.testing.Smith) anyerror!void {
    if (interrupt_requested.load(.acquire)) finishAfterInterrupt();

    if (ctx.watchdog_spawned.cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
        g_ctx = ctx;
        // Losing the watchdog means a hung iteration just hangs, which is the very
        // thing it exists to turn into an abort, so say so instead of going quiet.
        if (std.Thread.spawn(.{}, watchdogLoop, .{})) |_| {} else |e| {
            std.debug.print("WATCHDOG: spawn failed ({t}), hang detection is off for this run\n", .{e});
        }
    }
    const now = std.Io.Clock.real.now(std.testing.io);
    ctx.iteration_start_ns.store(@intCast(now.nanoseconds), .release);
    defer ctx.iteration_start_ns.store(0, .release);

    // ── 1. Select pattern ──────────────────────────────────────────────────
    const macro_idx = smith.valueRangeAtMost(u8, 0, KNOWN_MACROS.len - 1);
    const macro = KNOWN_MACROS[macro_idx];

    // var gpa_alloc: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{
    //     .stack_trace_frames = 10,
    // });
    // defer std.debug.assert(gpa_alloc.deinit() == 0);
    // const gpa = gpa_alloc.allocator();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    // ── 2. Select flags and file encoding ──────────────────────────────────
    const flags_byte = smith.value(u8);
    const cli_flags = fuzz_encoding.CliFlags.fromFlagsByte(flags_byte);
    const file_encoding = fuzz_encoding.FileEncoding.fromFlagsByte(flags_byte);

    // ── 3. Subject ─────────────────────────────────────────────────────────
    var subject_list: std.ArrayList(u8) = .empty;
    defer subject_list.deinit(gpa);
    while (!smith.eos()) {
        const len = smith.valueRangeAtMost(u8, 1, 255);
        if (subject_list.items.len + len > 64 * 1024) return error.SkipZigTest;
        const slice = try subject_list.addManyAsSlice(gpa, len);
        smith.bytes(slice);
    }
    try checkFileCase(gpa, ctx.tmp_dir, macro, cli_flags, file_encoding, subject_list.items);
}

fn checkFileCase(
    gpa: std.mem.Allocator,
    tmp_dir: *std.testing.TmpDir,
    macro: []const u8,
    cli_flags: fuzz_encoding.CliFlags,
    file_encoding: fuzz_encoding.FileEncoding,
    subject: []const u8,
) !void {
    const basename = threadInputBasename();
    const file_path = try gpa.printSentinel(
        ".zig-cache/tmp/{s}/{s}",
        .{ tmp_dir.sub_path[0..], basename },
        0,
    );
    defer gpa.free(file_path);

    const macro_z = try gpa.dupeSentinel(u8, macro, 0);
    defer gpa.free(macro_z);

    var argv_list: std.ArrayList([:0]const u8) = .empty;
    defer argv_list.deinit(gpa);
    try argv_list.appendSlice(gpa, &[_][:0]const u8{ "file", "-p", "./patterns/", "-m", macro_z });
    if (cli_flags.info) try argv_list.append(gpa, "-i");
    if (cli_flags.json) try argv_list.append(gpa, "-j");
    if (cli_flags.invert) try argv_list.append(gpa, "-v");
    if (cli_flags.count) try argv_list.append(gpa, "-c");
    if (cli_flags.line_number) try argv_list.append(gpa, "-n");
    try argv_list.append(gpa, file_path);

    const valid_utf8 = std.unicode.utf8ValidateSlice(subject);
    const encodings = [_]fuzz_encoding.FileEncoding{ file_encoding, .utf8_bom, .utf16le, .utf16be, .utf32le, .utf32be, .raw };
    const Result = union(enum) { output: []const u8, rejected: anyerror };
    var reference: ?Result = null;
    defer if (reference) |ref| {
        if (ref == .output) gpa.free(ref.output);
    };

    for (encodings, 0..) |enc, i| {
        // A raw leading BOM gets consumed, and UTF-16LE starting with NUL
        // looks like a UTF-32LE BOM. Exercise them if selected, but don't compare them.
        const ambiguous = switch (enc) {
            .raw => std.mem.startsWith(u8, subject, "\u{feff}"),
            .utf16le => subject.len > 0 and subject[0] == 0,
            else => false,
        };
        if (i != 0 and (!valid_utf8 or enc == file_encoding or ambiguous)) continue;
        errdefer std.debug.print("fuzz file: macro={s} encoding={t}\n", .{ macro, enc });

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const run_allocator = arena.allocator();
        const payload = try fuzz_encoding.encodeSubjectForFile(run_allocator, subject, enc);
        try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = basename, .data = payload });

        // For malformed raw files with a wide BOM (or ambiguous UTF-16LE),
        // the Smith subject's LF bytes don't describe the decoded line count.
        const detected = encoding.detectBomMemory(payload);
        const maybe_malformed_wide = (enc == .utf16le and ambiguous) or (enc == .raw and switch (detected.encoding) {
            .utf16le, .utf16be, .utf32le, .utf32be => true,
            else => false,
        });
        var sink = std.Io.Writer.Allocating.init(run_allocator);
        defer sink.deinit();
        var diagnostics = std.Io.Writer.Discarding.init(&.{});
        const result: Result = if (app.run(run_allocator, &sink.writer, &diagnostics.writer, std.testing.io, argv_list.items)) blk: {
            if (cli_flags.json and !cli_flags.count) {
                const expected_lines = if (maybe_malformed_wide)
                    countWideLines(payload[detected.offset..], detected.encoding)
                else
                    countLines(if (enc == .raw) subject[detected.offset..] else subject);
                try validateJsonl(std.testing.allocator, sink.written(), expected_lines);
            }
            break :blk .{ .output = sink.written() };
        } else |err| blk: {
            const maybe_invalid_utf8 = !valid_utf8 and !maybe_malformed_wide and (enc == .raw or enc == .utf8_bom);
            if (!isExpectedRunError(err, maybe_invalid_utf8, maybe_malformed_wide)) return err;
            break :blk .{ .rejected = err };
        };

        if (!valid_utf8 or ambiguous) continue;
        if (reference) |ref| {
            if (ref == .output and result == .output) {
                try std.testing.expectEqualStrings(ref.output, result.output);
            } else if (ref == .rejected and result == .rejected) {
                try std.testing.expectEqual(ref.rejected, result.rejected);
            } else {
                return error.EncodingResultMismatch;
            }
        } else {
            reference = switch (result) {
                .rejected => result,
                .output => |output| .{ .output = try gpa.dupe(u8, output) },
            };
        }
    }
}

fn isExpectedRunError(err: anyerror, maybe_invalid_utf8: bool, maybe_malformed_wide: bool) bool {
    return switch (err) {
        error.InvalidUtf8 => maybe_invalid_utf8,
        error.InvalidUtf16LineLength,
        error.InvalidUtf32LineLength,
        error.DanglingSurrogateHalf,
        error.ExpectedSecondSurrogateHalf,
        error.UnexpectedSecondSurrogateHalf,
        error.InvalidUtf32,
        => maybe_malformed_wide,
        else => false,
    };
}

fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    return std.mem.countScalar(u8, text, '\n') + @intFromBool(text[text.len - 1] != '\n');
}

fn countWideLines(bytes: []const u8, enc: encoding.Encoding) usize {
    const lf: []const u8 = switch (enc) {
        .utf16le => "\n\x00",
        .utf16be => "\x00\n",
        .utf32le => "\n\x00\x00\x00",
        .utf32be => "\x00\x00\x00\n",
        else => unreachable,
    };
    var count: usize = 0;
    var line_start: usize = 0;
    var pos: usize = 0;
    while (pos + lf.len <= bytes.len) : (pos += lf.len) {
        if (std.mem.eql(u8, bytes[pos..][0..lf.len], lf)) {
            count += 1;
            line_start = pos + lf.len;
        }
    }
    return count + @intFromBool(line_start != bytes.len);
}

fn validateJsonl(gpa: std.mem.Allocator, output: []const u8, expected_lines: usize) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var remaining = output;
    var line_no: usize = 0;
    while (remaining.len != 0) {
        const end = std.mem.findScalar(u8, remaining, '\n') orelse return error.InvalidJsonl;
        const record = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), remaining[0..end], .{});
        defer _ = arena.reset(.retain_capacity);
        remaining = remaining[end + 1 ..];
        line_no += 1;
        if (record != .object) return error.InvalidJsonl;
        const object = record.object;
        const line = object.get("line") orelse return error.InvalidJsonl;
        const matched = object.get("matched") orelse return error.InvalidJsonl;
        const pattern = object.get("pattern") orelse return error.InvalidJsonl;
        const text = object.get("text") orelse return error.InvalidJsonl;
        const properties = object.get("properties") orelse return error.InvalidJsonl;
        if (line != .integer or line.integer != line_no or matched != .bool or
            pattern != .string or text != .string or properties != .object) return error.InvalidJsonl;
        for (properties.object.values()) |value| {
            if (value != .string) return error.InvalidJsonl;
        }
    }
    if (expected_lines != line_no) return error.JsonlRecordCountMismatch;
}

test "fuzz oracle compares Unicode file encodings" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const gpa = std.testing.allocator;
    const subject = "é漢😊\u{010a}\n\n2024\r\nlast";
    try checkFileCase(gpa, &tmp_dir, "GREEDYDATA", .{ .json = true }, .utf16be, subject);
    try checkFileCase(gpa, &tmp_dir, "YEAR", .{ .json = true, .count = true }, .utf32le, subject);
    try checkFileCase(gpa, &tmp_dir, "YEAR", .{ .json = true, .invert = true }, .raw, "\n\n");
    try checkFileCase(gpa, &tmp_dir, "YEAR", .{ .json = true }, .utf8_bom, "");
    try checkFileCase(gpa, &tmp_dir, "YEAR", .{ .json = true }, .raw, "\u{feff}2024");
    try checkFileCase(gpa, &tmp_dir, "YEAR", .{ .json = true }, .utf16le, "\x00\n\x002\x00");
}

test "fuzz oracle requires well-formed JSONL records" {
    const gpa = std.testing.allocator;
    const record = "{\"line\":1,\"matched\":true,\"pattern\":\"YEAR\",\"text\":\"2024\",\"properties\":{\"year\":\"2024\"}}";
    try validateJsonl(gpa, record ++ "\n", 1);
    try std.testing.expectError(error.SyntaxError, validateJsonl(gpa, "!\n", 1));
    try std.testing.expectError(error.InvalidJsonl, validateJsonl(gpa, record, 1));
    try std.testing.expectError(error.InvalidJsonl, validateJsonl(
        gpa,
        "{\"line\":1,\"matched\":0,\"pattern\":\"YEAR\",\"text\":\"2024\",\"properties\":{}}\n",
        1,
    ));
    try std.testing.expectError(error.InvalidJsonl, validateJsonl(
        gpa,
        "{\"line\":1,\"matched\":true,\"pattern\":\"YEAR\",\"text\":\"2024\",\"properties\":{\"year\":2024}}\n",
        1,
    ));
    try std.testing.expectError(error.JsonlRecordCountMismatch, validateJsonl(gpa, record ++ "\n", 2));
}

test "fuzz oracle only allows expected CLI errors" {
    try std.testing.expect(isExpectedRunError(error.InvalidUtf8, true, false));
    try std.testing.expect(!isExpectedRunError(error.InvalidUtf8, false, false));
    try std.testing.expect(isExpectedRunError(error.InvalidUtf32LineLength, false, true));
    try std.testing.expect(!isExpectedRunError(error.InvalidUtf32LineLength, false, false));
    try std.testing.expect(!isExpectedRunError(error.RegexMatchFailed, true, true));
    try std.testing.expect(!isExpectedRunError(error.UnknownMacro, true, true));
    try std.testing.expect(!isExpectedRunError(error.CircularMacro, true, true));
    try std.testing.expect(!isExpectedRunError(error.InvalidRegex, true, true));
    try std.testing.expect(!isExpectedRunError(error.OutOfMemory, true, true));
    try std.testing.expect(!isExpectedRunError(error.WriteError, true, true));
}

test "known macros exist and compile in ./patterns/" {
    const regex = @import("regex.zig");
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var paths_buf = [_][]const u8{"./patterns/"};
    const paths: [][]const u8 = paths_buf[0..];
    try frontend.compileLib(arena.allocator(), std.testing.io, paths);
    defer frontend.deinitLib();

    for (KNOWN_MACROS) |name| {
        errdefer std.debug.print("Built-in macro failed to compile: {s}\n", .{name});
        var prepared = try regex.prepare(gpa, try regex.createPattern(gpa, name), false);
        prepared.deinit();
    }

    var loaded: usize = 0;
    var it = frontend.getPatterns().keyIterator();
    while (it.next()) |key| {
        _ = key.*;
        loaded += 1;
    }
    try std.testing.expectEqual(KNOWN_MACROS.len, loaded);
}

test "fuzz file mode" {
    interrupt_requested.store(false, .release);
    interrupt_cleanup_done.store(false, .release);
    watchdog_stop.store(false, .release);
    cleanupStaleFuzzTmpDirs();

    var tmp_dir = std.testing.tmpDir(.{});
    registerActiveFuzzTmpDir(&tmp_dir);
    SigintCleanup.install();
    defer {
        watchdog_stop.store(true, .release);
        SigintCleanup.restore();
        cleanupActiveFuzzTmpDir();
    }

    var ctx = FuzzCtx{ .tmp_dir = &tmp_dir };

    try std.testing.fuzz(&ctx, fuzzOne, .{
        .corpus = &fuzz_corpus.all,
    });
}
