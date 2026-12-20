const std = @import("std");
const builtin = @import("builtin");
const front = @import("frontend.zig");
const matcher = @import("matcher.zig");
const line_reader = @import("line_reader.zig");
const encoding = @import("encoding.zig");
const configuration = @import("configuration.zig");
const yazap = @import("yazap");

const utf8_console = if (builtin.target.os.tag == .windows)
    @import("utf8_console.zig")
else
    struct {
        pub fn setupConsole() void {}
    };

pub fn main(init: std.process.Init) !void {
    utf8_console.setupConsole();
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    var stderr_writer = std.Io.File.stderr().writer(init.io, &.{});

    const gpa = init.arena.allocator();

    const args = try init.minimal.args.toSlice(gpa);
    run(gpa, stdout, &stderr_writer.interface, init.io, args[1..]) catch { // skip exe itself
        stdout.flush() catch {}; // the exit code already reports the failure
        std.process.exit(1);
    };
    stdout.flush() catch |e| {
        // A failed flush means output was lost, so it must not exit successfully.
        std.log.err("Failed to write output: {}", .{e});
        std.process.exit(1);
    };
}

/// Runs one command with separate writers for results and diagnostics.
pub fn run(gpa: std.mem.Allocator, writer: *std.Io.Writer, diagnostics: *std.Io.Writer, io: std.Io, argv: []const [:0]const u8) !void {
    var config = try configuration.Config.init(gpa, io, argv);
    defer config.deinit();

    const sel = config.selected() orelse return;
    try config.loadPatterns(diagnostics, sel.matches);
    switch (sel.cmd) {
        .string => stringAction(gpa, writer, sel.matches) catch |err| return reportFailure(diagnostics, "string match", err),
        .file => fileAction(gpa, writer, io, sel.matches) catch |err| return reportFailure(diagnostics, "file match", err),
        .stdin => stdinAction(gpa, writer, io, sel.matches) catch |err| return reportFailure(diagnostics, "stdin match", err),
        .macro => try macroAction(gpa, writer, diagnostics, sel.matches),
    }
}

fn reportFailure(writer: *std.Io.Writer, comptime context: []const u8, err: anyerror) !void {
    try writer.print("Failed {s}: {}\n", .{ context, err });
    return err;
}

fn stringAction(gpa: std.mem.Allocator, writer: *std.Io.Writer, cmd: yazap.ArgMatches) !void {
    const macro = try configuration.getMacro(cmd);
    const str = configuration.getStringArgValue(cmd) orelse return;
    try matchString(gpa, writer, macro, str, configuration.outputFlags(cmd, false));
}

fn fileAction(gpa: std.mem.Allocator, writer: *std.Io.Writer, io: std.Io, cmd: yazap.ArgMatches) !void {
    const macro = try configuration.getMacro(cmd);
    const path = configuration.getPathArgValue(cmd) orelse return;
    try matchFile(gpa, writer, io, macro, path, configuration.outputFlags(cmd, true));
}

fn stdinAction(gpa: std.mem.Allocator, writer: *std.Io.Writer, io: std.Io, cmd: yazap.ArgMatches) !void {
    const macro = try configuration.getMacro(cmd);
    try matchStdin(gpa, writer, io, macro, configuration.outputFlags(cmd, true));
}

fn macroAction(gpa: std.mem.Allocator, writer: *std.Io.Writer, diagnostics: *std.Io.Writer, cmd: yazap.ArgMatches) !void {
    if (configuration.getMacroArgValue(cmd)) |macro| {
        showMacroRegex(gpa, writer, macro) catch |e| return reportFailure(diagnostics, "show macro", e);
    } else {
        listAllMacros(gpa, writer) catch |e| return reportFailure(diagnostics, "list macros", e);
    }
}

fn matchString(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    macro: []const u8,
    subject: []const u8,
    flags: matcher.OutputFlags,
) !void {
    var match = try matcher.Matcher.init(gpa, writer, macro, false);
    defer match.deinit();
    try match.matchString(subject, flags);
}

fn matchFile(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    macro: []const u8,
    path: []const u8,
    flags: matcher.OutputFlags,
) !void {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);
    const stat = try file.stat(io);
    var file_buffer: [64 * 1024]u8 = undefined;
    var file_reader = file.reader(io, &file_buffer);
    const reader = &file_reader.interface;
    const detection = try line_reader.probeFileEncoding(reader, stat.size);
    try file_reader.seekTo(detection.offset);
    try matchReader(gpa, writer, macro, reader, flags, detection.encoding);
}

fn matchStdin(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    macro: []const u8,
    flags: matcher.OutputFlags,
) !void {
    var file_buffer: [16384]u8 = undefined;
    var file_reader = std.Io.File.stdin().reader(io, &file_buffer);
    try matchReader(gpa, writer, macro, &file_reader.interface, flags, null);
}

fn matchReader(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    macro: []const u8,
    reader: *std.Io.Reader,
    flags: matcher.OutputFlags,
    file_encoding: ?encoding.Encoding,
) !void {
    var match = try matcher.Matcher.init(gpa, writer, macro, true);
    defer match.deinit();
    try match.matchStrings(reader, flags, file_encoding);
}

fn showMacroRegex(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    macro: []const u8,
) !void {
    var match = try matcher.Matcher.init(gpa, writer, macro, false);
    defer match.deinit();
    try match.showRegex();
}

fn listAllMacros(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
) !void {
    var it = front.getPatterns().keyIterator();
    var macros: std.ArrayList([]const u8) = try .initCapacity(gpa, it.len);
    while (it.next()) |item| {
        try macros.append(gpa, item.*);
    }
    std.mem.sort([]const u8, macros.items, {}, stringLessThan);
    for (macros.items) |item| {
        try writer.print("{s}\n", .{item});
    }
}

fn stringLessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

test {
    _ = @import("integration_test.zig");
}
