const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");

const ErrorReporter = @import("fehler").ErrorReporter;
const Diagnostic = @import("fehler").Diagnostic;
const Severity = @import("fehler").Severity;
const SourceRange = @import("fehler").SourceRange;

pub const Info = struct {
    data: [*c]const u8,
    reference: [*c]const u8,
    part: Part,
};

pub const Part = enum { literal, reference };

var allocator: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var composition: std.ArrayList(Info) = .empty;
var current_file: ?[]const u8 = null;
var current_source: ?[]const u8 = null;
var definitions: std.StringHashMap(std.ArrayList(Info)) = undefined;
var lib_initialized: bool = false;
var lib_mutex: std.Io.Mutex = .init;

fn freeInfo(info: Info) void {
    allocator.free(std.mem.span(info.data));
    if (info.reference) |r| {
        allocator.free(std.mem.span(r));
    }
}

fn freeMacro(macro: *c.macro_t) void {
    allocator.free(std.mem.span(macro.name));
    if (macro.property != null) {
        allocator.free(std.mem.span(macro.property));
    }
    allocator.destroy(macro);
}

fn freeMacroDefinition(list: *std.ArrayList(Info)) void {
    for (list.items) |info| {
        freeInfo(info);
    }
    list.deinit(allocator);
}

pub export fn fend_free_string(str: [*c]const u8) void {
    if (str != null) allocator.free(std.mem.span(str));
}

pub export fn fend_free_macro(macro: ?*c.macro_t) void {
    if (macro) |m| freeMacro(m);
}

pub fn getPattern(key: []const u8) error{UnknownMacro}!std.ArrayList(Info) {
    return definitions.get(key) orelse error.UnknownMacro;
}

pub fn getPatterns() std.StringHashMap(std.ArrayList(Info)) {
    return definitions;
}

pub fn compileLib(gpa: std.mem.Allocator, stdio: std.Io, paths: ?[][]const u8) !void {
    try lib_mutex.lock(stdio);
    defer lib_mutex.unlock(stdio);

    if (lib_initialized) deinitLibUnlocked();
    allocator = gpa;
    io = stdio;
    definitions = std.StringHashMap(std.ArrayList(Info)).init(allocator);
    lib_initialized = true;
    if (paths) |path_arg| {
        if (path_arg.len == 0) {
            try compileDefault();
        } else {
            for (path_arg) |path| {
                const dir = openPatternDir(path) catch |err| switch (err) {
                    error.NotDir => {
                        try compileFile(path);
                        continue;
                    },
                    else => return err,
                };
                try compileDir(dir);
            }
        }
    } else {
        try compileDefault();
    }
}

/// Releases everything compileLib accumulated in the global pattern table.
/// Safe to call even if compileLib was never invoked (e.g. bad-args test path).
pub fn deinitLib() void {
    if (!lib_initialized) return;
    lib_mutex.lock(io) catch return;
    defer lib_mutex.unlock(io);
    deinitLibUnlocked();
}

fn deinitLibUnlocked() void {
    if (!lib_initialized) return;

    var it = definitions.iterator();
    while (it.next()) |entry| {
        freeMacroDefinition(entry.value_ptr);

        const key = entry.key_ptr.*;
        allocator.free(key.ptr[0 .. key.len + 1]); // +1: compensate sentinel byte, lost under `slice[0..len]` in fend_on_definition_end
    }
    definitions.deinit();
    lib_initialized = false;
}

fn compileDefault() !void {
    if (builtin.target.os.tag == .linux) {
        try compileDir(try openPatternDir("/usr/share/grok/patterns"));
        return;
    }

    const lib_path = try std.process.executableDirPathAlloc(io, allocator);
    defer allocator.free(lib_path);
    try compileDir(try openPatternDir(lib_path));
}

fn openPatternDir(path: []const u8) std.Io.Dir.OpenError!std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
}

fn compileDir(dir: std.Io.Dir) !void {
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".patterns")) {
            const path = try entry.dir.realPathFileAlloc(io, entry.basename, allocator);
            defer allocator.free(path);
            try compileFile(path);
        }
    }
}

fn compileFile(path: []const u8) !void {
    current_file = path;
    defer current_file = null;

    var file_buffer: [64 * 1024]u8 = undefined;
    var file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch {
        std.log.warn("Failed to open file: {s}", .{path});
        return error.UnknownPatternFile;
    };
    defer file.close(io);

    var memory = std.Io.Writer.Allocating.init(allocator);
    defer memory.deinit();
    var file_reader = file.reader(io, &file_buffer);
    _ = file_reader.interface.streamRemaining(&memory.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };

    const source = memory.written();
    current_source = source;
    defer current_source = null;

    const buffer = try initScanner(allocator, source);
    defer allocator.free(buffer);
    defer _ = c.yylex_destroy();
    errdefer {
        freeMacroDefinition(&composition);
        composition = .empty;
    }

    // Initialize location tracking BEFORE scanning
    c.yyset_lineno(1);
    c.yycolumn = 1;
    c.yylloc.first_line = 1;
    c.yylloc.last_line = 1;
    c.yylloc.first_column = 1;
    c.yylloc.last_column = 1;
    c.yyerror_flag = 0; // Reset error flag
    c.fend_oom_flag = 0;

    const result = c.yyparse();
    if (c.fend_oom_flag != 0 or result == 2) return error.OutOfMemory;
    if (result != 0) {
        std.log.warn("Failed to parse file: {s} at line {d}", .{ path, c.yylineno });
        return error.InvalidPatternFile;
    }
}

fn initScanner(gpa: std.mem.Allocator, source: []const u8) ![]u8 {
    // Preserve yy_scan_string's first-NUL boundary and Flex's signed length limit.
    const input = std.mem.sliceTo(source, 0);
    if (input.len > std.math.maxInt(c_int)) return error.InvalidPatternFile;

    // Flex mutates the buffer and requires two trailing NULs. Keep the original
    // for diagnostics and avoid a libc allocation per file on repeated scans.
    const buffer = try std.mem.concat(gpa, u8, &.{ input, "\x00\x00" });
    errdefer gpa.free(buffer);
    _ = c.yy_scan_buffer(buffer.ptr, buffer.len) orelse return error.InvalidPatternFile;
    return buffer;
}

test "Flex scans the caller's buffer without a second copy" {
    const buffer = try initScanner(std.testing.allocator, "# comment\n");
    defer std.testing.allocator.free(buffer);
    defer _ = c.yylex_destroy();

    try std.testing.expectEqual(c.COMMENT, c.yylex());
    try std.testing.expect(c.yytext == buffer.ptr);
}

pub export fn fend_on_literal(str: [*c]const u8) void {
    composition.append(allocator, Info{
        .data = str,
        .reference = null,
        .part = .literal,
    }) catch {
        fend_free_string(str);
        c.fend_signal_oom();
    };
}

pub export fn fend_on_definition_end(str: [*c]const u8) void {
    if (c.fend_oom_flag != 0) {
        fend_free_string(str);
        return;
    }

    const slice = std.mem.span(str);
    const len = slice.len;
    const key = slice[0..len];

    if (definitions.getPtr(key)) |old| {
        freeMacroDefinition(old);
        old.* = composition;
        composition = .empty;
        allocator.free(slice.ptr[0 .. len + 1]);
        return;
    }

    definitions.put(key, composition) catch {
        // Neither the key nor the composition reached the table.
        freeMacroDefinition(&composition);
        composition = .empty;
        fend_free_string(str);
        c.fend_signal_oom();
        return;
    };
    composition = .empty; // Ownership moved to definitions.
}

pub export fn fend_strdup(str: [*c]const u8) [*c]const u8 {
    const slice = std.mem.span(str);
    const mem = allocator.allocSentinel(u8, slice.len, 0) catch {
        c.fend_signal_oom();
        return null;
    };
    @memcpy(mem[0..slice.len], slice);
    return @ptrCast(mem.ptr);
}

pub export fn fend_on_macro(name: [*c]u8, property: [*c]u8) ?*c.macro_t {
    const ptr = allocator.create(c.macro_t) catch {
        fend_free_string(name);
        fend_free_string(property);
        c.fend_signal_oom();
        return null;
    };
    ptr.* = c.macro_t{
        .name = name,
        .property = property,
    };
    return ptr;
}

pub export fn fend_on_grok(m: ?*c.macro_t) void {
    const macro = m.?;
    composition.append(allocator, Info{
        .data = macro.name,
        .reference = macro.property,
        .part = .reference,
    }) catch {
        freeMacro(macro); // frees name, property and the macro itself
        c.fend_signal_oom();
        return;
    };
    allocator.destroy(macro);
}

export fn fend_print_error(
    first_line: c_int,
    first_column: c_int,
    last_line: c_int,
    last_column: c_int,
    message: [*:0]const u8,
) callconv(.c) void {
    if (current_file) |path| {
        var reporter = ErrorReporter.init(allocator);
        defer reporter.deinit();

        const source = current_source orelse {
            std.log.warn("No source text for file: {s}", .{path});
            return;
        };

        reporter.addSource(path, source) catch |e| {
            std.log.warn("Add source '{s}' failed with: {}", .{ path, e });
            return;
        };

        const diagnostic = Diagnostic.init(.err, std.mem.span(message))
            .withRange(SourceRange.span(
            path,
            @intCast(first_line),
            @intCast(first_column),
            @intCast(last_line),
            @intCast(last_column),
        ));

        reporter.report(diagnostic);
    } else {
        std.log.warn("An errror occured during library compilation: {s}", .{std.mem.span(message)});
    }
}

test "fend_signal_oom sets parser flag" {
    c.fend_oom_flag = 0;
    c.fend_signal_oom();
    try std.testing.expect(c.fend_oom_flag != 0);
}

test "trailing percent is a literal before LF, CRLF, and EOF" {
    const gpa = std.testing.allocator;
    const regex = @import("regex.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "percent.patterns",
        .data = "LF rate%\nCRLF ratio%\r\nEOF %",
    });
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/percent.patterns", .{tmp.sub_path});
    defer gpa.free(path);
    var paths = [_][]const u8{path};
    defer deinitLib();
    try compileLib(gpa, std.testing.io, &paths);

    const cases = .{ .{ "LF", "rate%" }, .{ "CRLF", "ratio%" }, .{ "EOF", "%" } };
    inline for (cases) |case| {
        var pattern = try regex.createPattern(gpa, case[0]);
        defer pattern.deinit(gpa);
        try std.testing.expectEqualStrings(case[1], pattern.regex);
    }
}

test "compileLib preserves a pattern parse error from a directory" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "valid.patterns", .data = "VALID literal\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.patterns", .data = "" });
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(path);
    const valid_path = try std.fmt.allocPrint(gpa, "{s}/valid.patterns", .{path});
    defer gpa.free(valid_path);
    var paths = [_][]const u8{ valid_path, path };
    defer deinitLib();
    try std.testing.expectError(error.InvalidPatternFile, compileLib(gpa, std.testing.io, &paths));
    const valid = try getPattern("VALID");
    try std.testing.expectEqualStrings("literal", std.mem.span(valid.items[0].data));
}

test "compileLib releases unfinished definitions after a syntax error" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/invalid.patterns", .{tmp.sub_path});
    defer gpa.free(path);
    var paths = [_][]const u8{path};

    for ([_][]const u8{ "BAD prefix%{MONTH:1name}\n", "BAD prefix%{MONTH:field", "BAD prefix%{MONTH" }) |invalid| {
        const source = try std.mem.concat(gpa, u8, &.{ "MONTH a\n", invalid });
        defer gpa.free(source);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "invalid.patterns", .data = source });
        defer deinitLib();
        try std.testing.expectError(error.InvalidPatternFile, compileLib(gpa, std.testing.io, &paths));
        try std.testing.expectError(error.UnknownMacro, getPattern("BAD"));
        const month = try getPattern("MONTH");
        try std.testing.expectEqualStrings("a", std.mem.span(month.items[0].data));
    }
}

test "built-in TIME and EMAILADDRESS match boundary cases" {
    const gpa = std.testing.allocator;
    const regex = @import("regex.zig");
    var paths = [_][]const u8{"./patterns/"};
    defer deinitLib();
    try compileLib(gpa, std.testing.io, &paths);

    var time = try regex.prepare(gpa, try regex.createPattern(gpa, "TIME"), false);
    defer time.deinit();
    try std.testing.expect((try time.match("at 23:59:60", false)).matched);
    try std.testing.expect(!(try time.match("123:59:60", false)).matched);
    try std.testing.expect(!(try time.match("23:59:609", false)).matched);
    try std.testing.expect(!(try time.match("23:59", false)).matched);

    var email = try regex.prepare(gpa, try regex.createPattern(gpa, "EMAILADDRESS"), false);
    defer email.deinit();
    try std.testing.expect((try email.match("a@example.com", false)).matched);
    try std.testing.expect((try email.match("user+tag@example.com", false)).matched);
    try std.testing.expect(!(try email.match("@example.com", false)).matched);
}

test "compileLib/deinitLib loop has no GPA leak" {
    var gpa_state: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const gpa = gpa_state.allocator();
    var paths_buf = [_][]const u8{"./patterns/"};
    const paths: [][]const u8 = paths_buf[0..];

    for (0..5) |_| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try compileLib(arena.allocator(), std.testing.io, paths);
        deinitLib();
    }

    try std.testing.expectEqual(@as(usize, 0), gpa_state.deinit());
}

test "duplicate macro definition has no GPA leak" {
    var gpa_state: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const gpa = gpa_state.allocator();
    var paths_buf = [_][]const u8{"./test_assets/duplicate_macro.patterns"};
    const paths: [][]const u8 = paths_buf[0..];

    try compileLib(gpa, std.testing.io, paths);
    const pattern = try getPattern("DUP");
    try std.testing.expectEqualStrings("literal-only", std.mem.span(pattern.items[0].data));
    deinitLib();

    try std.testing.expectEqual(@as(usize, 0), gpa_state.deinit());
}

test "fend_on_grok frees the macro once when composition append fails" {
    var gpa_state: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const gpa = gpa_state.allocator();

    allocator = gpa;
    composition = .empty;
    c.fend_oom_flag = 0;

    const name = fend_strdup("NAME");
    const macro = fend_on_macro(@constCast(name), null).?;

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    allocator = failing.allocator();
    fend_on_grok(macro);
    allocator = gpa;

    try std.testing.expect(c.fend_oom_flag != 0);
    try std.testing.expectEqual(@as(usize, 0), gpa_state.deinit());
}

test "fend_on_literal frees the literal when composition append fails" {
    var gpa_state: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const gpa = gpa_state.allocator();

    allocator = gpa;
    composition = .empty;
    c.fend_oom_flag = 0;

    const str = fend_strdup("LITERAL");

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    allocator = failing.allocator();
    fend_on_literal(str);
    allocator = gpa;

    try std.testing.expect(c.fend_oom_flag != 0);
    try std.testing.expectEqual(@as(usize, 0), gpa_state.deinit());
}

test "fend_on_definition_end frees key and composition when put fails" {
    var gpa_state: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const gpa = gpa_state.allocator();

    allocator = gpa;
    composition = .empty;
    c.fend_oom_flag = 0;

    // A definition that carries one literal, so the list buffer is in play too.
    fend_on_literal(fend_strdup("BODY"));
    const key = fend_strdup("SOMEMACRO");

    // StringHashMap captures its allocator at init, so the table must be built
    // on the failing one for put() to fail.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    definitions = std.StringHashMap(std.ArrayList(Info)).init(failing.allocator());
    allocator = failing.allocator();
    fend_on_definition_end(key);
    allocator = gpa;
    definitions.deinit();

    try std.testing.expect(c.fend_oom_flag != 0);
    try std.testing.expectEqual(@as(usize, 0), composition.items.len);
    try std.testing.expectEqual(@as(usize, 0), gpa_state.deinit());
}

test "compileLib reports OutOfMemory when the file buffer cannot grow" {
    var paths = [_][]const u8{"./test_assets/duplicate_macro.patterns"};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    defer deinitLib();
    try std.testing.expectError(error.OutOfMemory, compileLib(failing.allocator(), std.testing.io, &paths));
}

test "compileLib does not replace a macro with an incomplete definition on OutOfMemory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "oom.patterns",
        .data = "BASE a\nMIX original\nMIX x%{BASE}x%{BASE}x%{BASE}x%{BASE}x%{BASE}x%{BASE}\n",
    });
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/oom.patterns", .{tmp.sub_path});
    defer std.testing.allocator.free(path);
    var paths = [_][]const u8{path};

    var fail_index: usize = 1;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        defer deinitLib();
        compileLib(failing.allocator(), std.testing.io, &paths) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            const previous = getPattern("MIX") catch continue;
            try std.testing.expectEqual(@as(usize, 1), previous.items.len);
            try std.testing.expectEqualStrings("original", std.mem.span(previous.items[0].data));
            continue;
        };
        const replacement = try getPattern("MIX");
        try std.testing.expectEqual(@as(usize, 12), replacement.items.len);
        break;
    }
}
