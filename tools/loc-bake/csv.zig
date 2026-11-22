//! RFC 4180 CSV: quoted cells may hold commas, quotes (`""`) and line breaks. LF and CRLF both end a row.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Row = struct {
    /// One-based line where the row starts.
    line: u32,
    cells: []const []const u8,
};

pub const Error = error{ OutOfMemory, UnterminatedQuote, StrayQuote };

pub const Failure = struct { line: u32 = 0 };

/// Rows of the document. Cells are slices of `bytes` when unquoted and arena copies when quoted. A leading UTF-8
/// BOM is skipped and rows that are entirely empty are dropped.
pub fn parse(a: Allocator, bytes_in: []const u8, failure: *Failure) Error![]const Row {
    var bytes = bytes_in;
    if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes = bytes[3..];
    var rows: std.ArrayList(Row) = .empty;
    var cells: std.ArrayList([]const u8) = .empty;
    var line: u32 = 1;
    var row_line: u32 = 1;
    var i: usize = 0;
    while (i < bytes.len) {
        cells.clearRetainingCapacity();
        row_line = line;
        // One row.
        while (true) {
            if (i < bytes.len and bytes[i] == '"') {
                const quote_line = line;
                var cell: std.ArrayList(u8) = .empty;
                i += 1;
                while (true) {
                    if (i >= bytes.len) {
                        failure.line = quote_line;
                        return error.UnterminatedQuote;
                    }
                    const c = bytes[i];
                    if (c == '"') {
                        if (i + 1 < bytes.len and bytes[i + 1] == '"') {
                            try cell.append(a, '"');
                            i += 2;
                            continue;
                        }
                        i += 1;
                        break;
                    }
                    // A CRLF line break inside a quoted cell is one '\n', as it is between rows.
                    if (c == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') {
                        i += 1;
                        continue;
                    }
                    if (c == '\n') line += 1;
                    try cell.append(a, c);
                    i += 1;
                }
                try cells.append(a, cell.items);
                if (i < bytes.len and bytes[i] != ',' and bytes[i] != '\n' and bytes[i] != '\r') {
                    failure.line = line;
                    return error.StrayQuote;
                }
            } else {
                const start = i;
                while (i < bytes.len and bytes[i] != ',' and bytes[i] != '\n' and bytes[i] != '\r') : (i += 1) {
                    if (bytes[i] == '"') {
                        failure.line = line;
                        return error.StrayQuote;
                    }
                }
                try cells.append(a, bytes[start..i]);
            }
            if (i < bytes.len and bytes[i] == ',') {
                i += 1;
                continue;
            }
            break;
        }
        if (i < bytes.len and bytes[i] == '\r') i += 1;
        if (i < bytes.len and bytes[i] == '\n') i += 1;
        line += 1;
        if (cells.items.len == 1 and cells.items[0].len == 0) continue;
        try rows.append(a, .{ .line = row_line, .cells = try a.dupe([]const u8, cells.items) });
    }
    return rows.items;
}

test "quotes, commas, line breaks and CRLF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failure: Failure = .{};
    const rows = try parse(arena.allocator(), "Key,en,vi\r\na,\"x, \"\"y\"\"\",\n\nb,\"two\nlines\",z\nc,,", &failure);
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqualStrings("x, \"y\"", rows[1].cells[1]);
    try std.testing.expectEqual(@as(usize, 3), rows[1].cells.len);
    try std.testing.expectEqualStrings("", rows[1].cells[2]);
    try std.testing.expectEqual(@as(u32, 4), rows[2].line);
    try std.testing.expectEqualStrings("two\nlines", rows[2].cells[1]);
    try std.testing.expectEqual(@as(u32, 6), rows[3].line);
    try std.testing.expectEqual(@as(usize, 3), rows[3].cells.len);
}

test "malformed quotes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failure: Failure = .{};
    try std.testing.expectError(error.UnterminatedQuote, parse(arena.allocator(), "a,\"b\n", &failure));
    try std.testing.expectEqual(@as(u32, 1), failure.line);
    try std.testing.expectError(error.StrayQuote, parse(arena.allocator(), "a\nb\"c,d\n", &failure));
    try std.testing.expectEqual(@as(u32, 2), failure.line);
    try std.testing.expectError(error.StrayQuote, parse(arena.allocator(), "\"a\"b,c\n", &failure));
}

test "CRLF inside a quoted cell becomes LF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failure: Failure = .{};
    const rows = try parse(arena.allocator(), "Key,en\r\na,\"one\r\ntwo\"\r\n", &failure);
    try std.testing.expectEqualStrings("one\ntwo", rows[1].cells[1]);
}
