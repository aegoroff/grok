const std = @import("std");
const encoding = @import("encoding.zig");

pub const LineReader = struct {
    reader: *std.Io.Reader,
    /// Fixed file encoding, or null for stdin (detect BOM per line).
    file_encoding: ?encoding.Encoding,
    current_encoding: encoding.Encoding,

    pub fn init(reader: *std.Io.Reader, file_encoding: ?encoding.Encoding) LineReader {
        return .{
            .reader = reader,
            .file_encoding = file_encoding,
            .current_encoding = file_encoding orelse .unknown,
        };
    }

    /// Reads the next line, decoding to UTF-8. Returns null at EOF.
    /// The caller owns the returned slice.
    pub fn readLine(self: *LineReader, gpa: std.mem.Allocator) !?[]const u8 {
        if (self.file_encoding == null) {
            // stdin can be a concatenation of files in different encodings.
            const detected = try encoding.detectBomReader(self.reader);
            if (detected.encoding != .unknown) {
                self.current_encoding = detected.encoding;
                self.reader.toss(detected.offset);
            }
        }

        return switch (self.current_encoding) {
            .utf16le => self.readWideLine(gpa, u16, .little),
            .utf16be => self.readWideLine(gpa, u16, .big),
            .utf32le => self.readWideLine(gpa, u32, .little),
            .utf32be => self.readWideLine(gpa, u32, .big),
            .utf8, .unknown => self.readByteLine(gpa),
        };
    }

    fn readByteLine(self: *LineReader, gpa: std.mem.Allocator) !?[]const u8 {
        var aw = std.Io.Writer.Allocating.init(gpa);
        defer aw.deinit();
        _ = self.reader.streamDelimiter(&aw.writer, '\n') catch |err| switch (err) {
            error.EndOfStream => return if (aw.written().len == 0) null else try aw.toOwnedSlice(),
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };
        self.reader.toss(1);
        return try aw.toOwnedSlice();
    }

    fn readWideLine(
        self: *LineReader,
        gpa: std.mem.Allocator,
        comptime Unit: type,
        comptime endian: std.builtin.Endian,
    ) !?[]const u8 {
        const size = @sizeOf(Unit);
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(gpa);

        while (true) {
            const available = self.reader.peekGreedy(size) catch |err| switch (err) {
                error.EndOfStream => {
                    if (self.reader.bufferedLen() != 0) {
                        return if (Unit == u16) error.InvalidUtf16LineLength else error.InvalidUtf32LineLength;
                    }
                    if (raw.items.len == 0) return null;
                    break;
                },
                else => return err,
            };
            const aligned_len = available.len - available.len % size;
            var end: usize = 0;
            while (end < aligned_len) : (end += size) {
                if (std.mem.readInt(Unit, available[end..][0..size], endian) == '\n') break;
            }
            try raw.appendSlice(gpa, available[0..end]);
            const found = end < aligned_len;
            self.reader.toss(if (found) end + size else end);
            if (found) break;
        }

        return if (Unit == u16)
            try encoding.convertRawUtf16ToUtf8(gpa, raw.items, self.current_encoding)
        else
            try encoding.convertRawUtf32ToUtf8(gpa, raw.items, self.current_encoding);
    }
};

/// Probes the first bytes of a file for BOM. Advances `reader`; seek to
/// `result.offset` before reading lines.
pub fn probeFileEncoding(reader: *std.Io.Reader, file_size: u64) !encoding.DetectResult {
    if (file_size < 2) {
        return .{ .encoding = .utf8, .offset = 0 };
    }
    const min = @min(file_size, 4);
    const encoding_buffer = try reader.take(min);
    var result = encoding.detectBomMemory(encoding_buffer);
    if (result.encoding == .unknown) result.encoding = .utf8;
    return result;
}

const testing = std.testing;

fn expectLines(liner: *LineReader, expected: []const []const u8) !void {
    for (expected) |want| {
        const line = try liner.readLine(testing.allocator) orelse return error.TestUnexpectedResult;
        defer testing.allocator.free(line);
        try testing.expectEqualStrings(want, line);
    }
    try testing.expectEqual(null, try liner.readLine(testing.allocator));
}

const wide_cases = [_]struct { enc: encoding.Encoding, bom: []const u8, data: []const u8 }{
    .{ .enc = .utf16le, .bom = "\xff\xfe", .data = "A\x00\x3d\xd8\x0a\xdeB\x00\n\x00\n\x002\x000\x002\x006\x00" },
    .{ .enc = .utf16be, .bom = "\xfe\xff", .data = "\x00A\xd8\x3d\xde\x0a\x00B\x00\n\x00\n\x002\x000\x002\x006" },
    .{ .enc = .utf32le, .bom = "\xff\xfe\x00\x00", .data = "A\x00\x00\x00\x0a\xf6\x01\x00B\x00\x00\x00\n\x00\x00\x00\n\x00\x00\x002\x00\x00\x000\x00\x00\x002\x00\x00\x006\x00\x00\x00" },
    .{ .enc = .utf32be, .bom = "\x00\x00\xfe\xff", .data = "\x00\x00\x00A\x00\x01\xf6\x0a\x00\x00\x00B\x00\x00\x00\n\x00\x00\x00\n\x00\x00\x002\x00\x00\x000\x00\x00\x002\x00\x00\x006" },
};

test "wide lines preserve embedded LF bytes, empty lines and a final line without LF" {
    for (wide_cases) |case| {
        var reader = std.Io.Reader.fixed(case.data);
        var liner = LineReader.init(&reader, case.enc);
        try expectLines(&liner, &.{ "A😊B", "", "2026" });
    }
}

const BytewiseReader = struct {
    remaining: []const u8,
    reader: std.Io.Reader,

    fn init(data: []const u8, buffer: []u8) BytewiseReader {
        return .{ .remaining = data, .reader = .{
            .vtable = &.{ .stream = stream },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        } };
    }

    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *BytewiseReader = @fieldParentPtr("reader", reader);
        if (self.remaining.len == 0) return error.EndOfStream;
        const n = try writer.write(limit.sliceConst(self.remaining[0..1]));
        self.remaining = self.remaining[n..];
        return n;
    }
};

test "stdin detects split BOMs and consumes complete split delimiters" {
    for (wide_cases) |case| {
        const data = try std.mem.concat(testing.allocator, u8, &.{ "x\n", case.bom, case.data });
        defer testing.allocator.free(data);
        var buf: [5]u8 = undefined;
        var input = BytewiseReader.init(data, &buf);
        var liner = LineReader.init(&input.reader, null);
        try expectLines(&liner, &.{ "x", "A😊B", "", "2026" });
    }
}

test "truncated wide unit at EOF is not treated as a delimiter" {
    for (wide_cases) |case| {
        const malformed = case.data[0 .. case.data.len - 1];
        var reader = std.Io.Reader.fixed(malformed);
        var liner = LineReader.init(&reader, case.enc);
        for (0..2) |_| testing.allocator.free((try liner.readLine(testing.allocator)).?);
        const err = switch (case.enc) {
            .utf16le, .utf16be => error.InvalidUtf16LineLength,
            else => error.InvalidUtf32LineLength,
        };
        try testing.expectError(err, liner.readLine(testing.allocator));
    }
}
