pub const Matcher = @This();

const std = @import("std");
const regex = @import("regex.zig");
const encoding = @import("encoding.zig");
const line_reader = @import("line_reader.zig");
const printer = @import("printer.zig");

allocator: std.mem.Allocator,
prepared: regex.Prepared,
print: printer.Printer,

pub const OutputFlags = printer.OutputFlags;

/// `jit` should be set when many subjects will be matched; see `regex.prepare`.
pub fn init(gpa: std.mem.Allocator, writer: *std.Io.Writer, macro: []const u8, jit: bool) !Matcher {
    const pattern = try regex.createPattern(gpa, macro);
    const prepared = try regex.prepare(gpa, pattern, jit);
    return .{
        .allocator = gpa,
        .prepared = prepared,
        .print = printer.Printer.init(writer, macro),
    };
}

/// Matches single string specified in `str` argument
pub fn matchString(self: *Matcher, str: []const u8, flags: OutputFlags) !void {
    const result = try self.prepared.match(str, printer.needsProperties(flags));
    _ = try self.print.printResult(1, result, flags);
}

pub fn showRegex(self: *const Matcher) !void {
    try self.print.printRegex(self.prepared.regex);
}

pub fn deinit(self: *Matcher) void {
    self.prepared.deinit();
}

/// Reads strings separated by \n from `reader` and matches them
pub fn matchStrings(
    self: *Matcher,
    reader: *std.Io.Reader,
    flags: OutputFlags,
    file_encoding: ?encoding.Encoding, // null means reading from stdin
) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();

    var line_no: usize = 0;
    var match_counter: u64 = 0;

    const loop_allocator = arena.allocator();
    const want_properties = printer.needsProperties(flags);
    var liner = line_reader.LineReader.init(reader, file_encoding);

    while (try liner.readLine(loop_allocator)) |line| {
        // Each iteration is wrapped in a block so that defer statements execute
        // at the end of the iteration, not at the end of the function
        defer _ = arena.reset(.retain_capacity);

        line_no += 1;
        const result = try self.prepared.match(line, want_properties);
        if (try self.print.printResult(line_no, result, flags)) {
            match_counter += 1;
        }
    }

    if (flags.count) {
        try self.print.printCount(match_counter);
    }
}

test "Unicode captures are JSON strings and invalid UTF-8 produces no record" {
    const front = @import("frontend.zig");
    const gpa = std.testing.allocator;
    front.deinitLib();
    defer front.deinitLib();
    var paths = [_][]const u8{"./test_assets/regex.patterns"};
    try front.compileLib(gpa, std.testing.io, &paths);

    for ([_]bool{ false, true }) |jit| {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var matcher = try init(gpa, &writer, "UNICODE", jit);
        defer matcher.deinit();

        for ([_][]const u8{ "é", "🙂" }) |subject| {
            writer.end = 0;
            try matcher.matchString(subject, .{ .json = true });
            const parsed = try std.json.parseFromSlice(struct {
                text: []const u8,
                properties: struct { value: []const u8 },
            }, gpa, writer.buffered(), .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            try std.testing.expectEqualStrings(subject, parsed.value.text);
            try std.testing.expectEqualStrings(subject, parsed.value.properties.value);
        }

        writer.end = 0;
        try std.testing.expectError(error.InvalidUtf8, matcher.matchString("a\xff", .{ .json = true }));
        try std.testing.expectError(error.InvalidUtf8, matcher.matchString("\xc3", .{ .invert_match = true }));
        try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    }
}
