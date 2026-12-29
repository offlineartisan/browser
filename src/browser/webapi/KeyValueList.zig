// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../js/js.zig");
const h5e = @import("../parser/html5ever.zig");

const String = lp.String;
const Execution = js.Execution;
const Allocator = std.mem.Allocator;

pub fn registerTypes() []const type {
    return &.{
        KeyIterator,
        ValueIterator,
        EntryIterator,
    };
}

const Normalizer = *const fn (Allocator, []const u8) Allocator.Error![]const u8;

pub const Entry = struct {
    name: String,
    value: String,

    pub fn format(self: Entry, writer: *std.Io.Writer) !void {
        return writer.print("{f}: {f}", .{ self.name, self.value });
    }
};

pub const KeyValueList = @This();

_entries: std.ArrayList(Entry) = .empty,

pub const empty: KeyValueList = .{
    ._entries = .empty,
};

pub fn copy(arena: Allocator, original: KeyValueList) !KeyValueList {
    var list = KeyValueList.init();
    try list.ensureTotalCapacity(arena, original.len());
    for (original._entries.items) |entry| {
        try list.appendAssumeCapacity(arena, entry.name.str(), entry.value.str());
    }
    return list;
}

const js_object_dedup_hash_threshold = 16;

pub fn fromJsObject(arena: Allocator, js_obj: js.Object, comptime normalizer: ?Normalizer, local_arena: Allocator) !KeyValueList {
    var it = try js_obj.iterator();

    var list = KeyValueList.init();
    try list.ensureTotalCapacity(arena, it.count);

    const index_keys = comptime normalizer == null;
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    defer if (index_keys) seen.deinit(local_arena);
    const use_hash_index = index_keys and it.count > js_object_dedup_hash_threshold;
    if (use_hash_index) {
        try seen.ensureTotalCapacity(local_arena, it.count);
    }

    while (try it.next()) |kv| {
        const name = kv.name;
        const normalized = if (comptime normalizer) |n| try n(local_arena, name) else name;

        // Two JS keys can map to the same UTF-8 string (e.g. distinct lone
        // surrogates both becoming U+FFFD), and in such cases it's an update,
        // not an append.
        if (comptime normalizer == null) {
            if (use_hash_index) {
                const gop = seen.getOrPutAssumeCapacity(name);
                if (gop.found_existing) {
                    list._entries.items[gop.value_ptr.*].value = try kv.value.toSSOWithAlloc(arena);
                    continue;
                }
                const entry_idx = list._entries.items.len;
                list._entries.appendAssumeCapacity(.{
                    .name = try String.init(arena, normalized, .{}),
                    .value = try kv.value.toSSOWithAlloc(arena),
                });
                // `list._entries` is pre-sized to `it.count`, so this slot's
                // address (including inline SSO bytes) stays stable until return.
                gop.key_ptr.* = list._entries.items[entry_idx].name.str();
                gop.value_ptr.* = entry_idx;
                continue;
            }
            if (list.getEntryPtr(name)) |entry| {
                entry.value = try kv.value.toSSOWithAlloc(arena);
                continue;
            }
        }

        list._entries.appendAssumeCapacity(.{
            .name = try String.init(arena, normalized, .{}),
            .value = try kv.value.toSSOWithAlloc(arena),
        });
    }

    return list;
}

fn getEntryPtr(self: *KeyValueList, name: []const u8) ?*Entry {
    for (self._entries.items) |*entry| {
        if (entry.name.eqlSlice(name)) {
            return entry;
        }
    }
    return null;
}

pub fn fromArray(arena: Allocator, kvs: []const [2][]const u8, comptime normalizer: ?Normalizer, local_arena: Allocator) !KeyValueList {
    var list = KeyValueList.init();
    try list.ensureTotalCapacity(arena, kvs.len);

    for (kvs) |pair| {
        const normalized = if (comptime normalizer) |n| try n(local_arena, pair[0]) else pair[0];

        list._entries.appendAssumeCapacity(.{
            .name = try String.init(arena, normalized, .{}),
            .value = try String.init(arena, pair[1], .{}),
        });
    }
    return list;
}

pub fn init() KeyValueList {
    return .{};
}

pub fn ensureTotalCapacity(self: *KeyValueList, allocator: Allocator, n: usize) !void {
    return self._entries.ensureTotalCapacityPrecise(allocator, n);
}

pub fn get(self: *const KeyValueList, name: []const u8) ?[]const u8 {
    for (self._entries.items) |*entry| {
        if (entry.name.eqlSlice(name)) {
            return entry.value.str();
        }
    }
    return null;
}

pub fn getAll(self: *const KeyValueList, allocator: Allocator, name: []const u8) ![]const []const u8 {
    var arr: std.ArrayList([]const u8) = .empty;
    for (self._entries.items) |*entry| {
        if (entry.name.eqlSlice(name)) {
            try arr.append(allocator, entry.value.str());
        }
    }
    return arr.items;
}

pub fn has(self: *const KeyValueList, name: []const u8, value: ?[]const u8) bool {
    for (self._entries.items) |*entry| {
        if (entry.name.eqlSlice(name)) {
            if (value == null or entry.value.eqlSlice(value.?)) {
                return true;
            }
        }
    }
    return false;
}

pub fn append(self: *KeyValueList, allocator: Allocator, name: []const u8, value: []const u8) !void {
    try self._entries.append(allocator, .{
        .name = try String.init(allocator, name, .{}),
        .value = try String.init(allocator, value, .{}),
    });
}

pub fn appendAssumeCapacity(self: *KeyValueList, allocator: Allocator, name: []const u8, value: []const u8) !void {
    self._entries.appendAssumeCapacity(.{
        .name = try String.init(allocator, name, .{}),
        .value = try String.init(allocator, value, .{}),
    });
}

// Preserve the relative order
pub fn delete(self: *KeyValueList, name: []const u8, value: ?[]const u8) void {
    const entries = self._entries.items;
    var i: usize = 0;
    for (entries) |entry| {
        if (entry.name.eqlSlice(name)) {
            if (value == null or entry.value.eqlSlice(value.?)) {
                continue;
            }
        }
        entries[i] = entry;
        i += 1;
    }
    self._entries.items.len = i;
}

// Update the first match, remove all the others
pub fn set(self: *KeyValueList, allocator: Allocator, name: []const u8, value: []const u8) !void {
    const entries = self._entries.items;
    for (entries, 0..) |*entry, i| {
        if (entry.name.eqlSlice(name) == false) {
            continue;
        }

        // this is our first matching entry, update its value
        entry.value = try String.init(allocator, value, .{});

        // and now delete all other matching entreis
        var w: usize = i + 1;
        for (entries[i + 1 ..]) |later| {
            if (later.name.eqlSlice(name)) {
                continue;
            }
            entries[w] = later;
            w += 1;
        }
        self._entries.items.len = w;
        return;
    }

    // wasn't found, append
    try self.append(allocator, name, value);
}

pub fn len(self: *const KeyValueList) usize {
    return self._entries.items.len;
}

pub fn items(self: *const KeyValueList) []const Entry {
    return self._entries.items;
}

const URLEncodeMode = enum {
    form,
    query,
};

// URL-encode the key-value pairs.
// For UTF-8 charset, does standard percent encoding.
// For legacy charsets, converts to that encoding with NCR fallback for unmappable chars.
pub fn urlEncode(self: *const KeyValueList, comptime mode: URLEncodeMode, allocator_: ?Allocator, charset: []const u8, writer: *std.Io.Writer) !void {
    const entries = self._entries.items;
    if (entries.len == 0) {
        return;
    }

    try urlEncodeEntry(entries[0], mode, allocator_, charset, writer);
    for (entries[1..]) |entry| {
        try writer.writeByte('&');
        try urlEncodeEntry(entry, mode, allocator_, charset, writer);
    }
}

fn urlEncodeEntry(entry: Entry, comptime mode: URLEncodeMode, allocator_: ?Allocator, charset: []const u8, writer: *std.Io.Writer) !void {
    try urlEncodeValue(entry.name.str(), mode, allocator_, charset, writer);
    try writer.writeByte('=');

    if (entry.value.len == 0) {
        return;
    }

    try urlEncodeValue(entry.value.str(), mode, allocator_, charset, writer);
}

// Exposed so FormData (which keeps its own entry list) can reuse the charset/NCR-aware encoder.
pub fn urlEncodeFormValue(value: []const u8, allocator_: ?Allocator, charset: []const u8, writer: *std.Io.Writer) !void {
    return urlEncodeValue(value, .form, allocator_, charset, writer);
}

fn urlEncodeValue(value: []const u8, comptime mode: URLEncodeMode, allocator_: ?Allocator, charset: []const u8, writer: *std.Io.Writer) !void {
    // For UTF-8, do standard percent encoding
    if (std.mem.eql(u8, charset, "UTF-8")) {
        return urlEncodeBytes(value, mode, writer);
    }

    const allocator = allocator_ orelse return urlEncodeBytes(value, mode, writer);

    const enc_info = h5e.encoding_for_label(charset.ptr, charset.len);
    if (!enc_info.isValid()) {
        // Unknown encoding, fall back to UTF-8
        return urlEncodeBytes(value, mode, writer);
    }

    // Calculate max buffer size for encoded output
    // encoding_max_encode_buffer_length doesn't account for NCR expansion,
    // so we need extra space. Each UTF-8 char (1-4 bytes) can become &#NNNNNNN; (10 bytes)
    const base_len = h5e.encoding_max_encode_buffer_length(enc_info.handle.?, value.len);
    if (base_len == 0) {
        return urlEncodeBytes(value, mode, writer);
    }
    // For NCR encoding, each character could expand significantly
    // Use 4x the base buffer to be safe (NCRs are ~10 bytes for a 3-byte UTF-8 char)
    const max_encoded_len = base_len * 4;

    const encode_buf = try allocator.alloc(u8, max_encoded_len);
    defer allocator.free(encode_buf);

    // Encode UTF-8 to legacy encoding with NCR fallback
    const result = h5e.encoding_encode_with_ncr(
        enc_info.handle.?,
        value.ptr,
        value.len,
        encode_buf.ptr,
        encode_buf.len,
    );

    if (!result.isSuccess()) {
        // Encoding failed, fall back to UTF-8
        return urlEncodeBytes(value, mode, writer);
    }

    // Percent-encode the result; '&' and ';' are outside url_encode_unreserved,
    // so NCRs like &#12345; are preserved.
    const encoded_bytes = encode_buf[0..result.bytes_written];
    return urlEncodeBytes(encoded_bytes, mode, writer);
}

const hex_upper = "0123456789ABCDEF";

const url_encode_unreserved: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for ('A'..'Z' + 1) |c| table[c] = true;
    for ('a'..'z' + 1) |c| table[c] = true;
    for ('0'..'9' + 1) |c| table[c] = true;
    table['-'] = true;
    table['.'] = true;
    table['_'] = true;
    table['*'] = true;
    break :blk table;
};

inline fn simdEscapedMask(chunk: @Vector(16, u8)) u16 {
    const V = @Vector(16, u8);
    const digits = (chunk -% @as(V, @splat('0'))) <= @as(V, @splat(9));
    const alphas = ((chunk | @as(V, @splat(0x20))) -% @as(V, @splat('a'))) <= @as(V, @splat(25));
    const dash = chunk == @as(V, @splat('-'));
    const dot = chunk == @as(V, @splat('.'));
    const under = chunk == @as(V, @splat('_'));
    const star = chunk == @as(V, @splat('*'));
    const trues: @Vector(16, bool) = @splat(true);
    const alnum = @select(bool, digits, trues, alphas);
    const punct = @select(bool, dash, trues, @select(bool, dot, trues, @select(bool, under, trues, star)));
    const unres = @select(bool, alnum, trues, punct);
    return ~@as(u16, @bitCast(unres));
}

comptime {
    @setEvalBranchQuota(4000);
    for (0..256) |b| {
        const expected: u16 = if (url_encode_unreserved[b]) 0 else 0xFFFF;
        std.debug.assert(simdEscapedMask(@splat(@as(u8, @intCast(b)))) == expected);
    }
}

/// Percent-encode raw bytes (UTF-8 or legacy-encoded).
/// In `.form` mode, implements the HTML form-data set encoding algorithm's
/// line-ending normalization: every stray CR or LF becomes "%0D%0A", and an
/// existing CRLF pair emits one "%0D%0A".
/// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#url-encoded-form-data
fn urlEncodeBytes(value: []const u8, comptime mode: URLEncodeMode, writer: *std.Io.Writer) !void {
    var i: usize = 0;
    while (i + 16 <= value.len) {
        const chunk: @Vector(16, u8) = value[i..][0..16].*;
        const escaped_mask = simdEscapedMask(chunk);
        if (escaped_mask == 0) {
            i += 16;
            continue;
        }
        i += @ctz(escaped_mask);
        break;
    }
    while (i < value.len and url_encode_unreserved[value[i]]) : (i += 1) {}
    if (i == value.len) {
        return writer.writeAll(value);
    }
    if (i > 0) {
        try writer.writeAll(value[0..i]);
    }

    const max_write = if (comptime mode == .form) 6 else 3;
    while (i < value.len) {
        const dest = writer.unusedCapacitySlice();
        if (dest.len >= max_write) {
            var out_len: usize = 0;
            const limit = dest.len - max_write;
            while (i < value.len and out_len <= limit) : (i += 1) {
                const b = value[i];
                if (url_encode_unreserved[b]) {
                    dest[out_len] = b;
                    out_len += 1;
                } else if (b == ' ') {
                    dest[out_len] = '+';
                    out_len += 1;
                } else if (comptime mode == .form) {
                    if (b == '\r') {
                        dest[out_len..][0..6].* = "%0D%0A".*;
                        out_len += 6;
                        if (i + 1 < value.len and value[i + 1] == '\n') i += 1;
                    } else if (b == '\n') {
                        dest[out_len..][0..6].* = "%0D%0A".*;
                        out_len += 6;
                    } else {
                        dest[out_len] = '%';
                        dest[out_len + 1] = hex_upper[b >> 4];
                        dest[out_len + 2] = hex_upper[b & 0x0f];
                        out_len += 3;
                    }
                } else {
                    dest[out_len] = '%';
                    dest[out_len + 1] = hex_upper[b >> 4];
                    dest[out_len + 2] = hex_upper[b & 0x0f];
                    out_len += 3;
                }
            }
            writer.advance(out_len);
            continue;
        }

        const b = value[i];
        i += 1;
        if (url_encode_unreserved[b]) {
            try writer.writeByte(b);
        } else if (b == ' ') {
            try writer.writeByte('+');
        } else if (comptime mode == .form) {
            if (b == '\r') {
                try writer.writeAll("%0D%0A");
                if (i < value.len and value[i] == '\n') i += 1;
            } else if (b == '\n') {
                try writer.writeAll("%0D%0A");
            } else {
                try writer.writeAll(&.{ '%', hex_upper[b >> 4], hex_upper[b & 0x0f] });
            }
        } else {
            try writer.writeAll(&.{ '%', hex_upper[b >> 4], hex_upper[b & 0x0f] });
        }
    }
}

pub const Iterator = struct {
    index: u32 = 0,
    kv: *KeyValueList,

    // Why? Because whenever an Iterator is created, we need to increment the
    // RC of what it's iterating. And when the iterator is destroyed, we need
    // to decrement it. The generic iterator which will wrap this handles that
    // by using this "list" field. Most things that use the GenericIterator can
    // just set `list: *ZigCollection`, and everything will work. But KeyValueList
    // is being composed by various types, so it can't reference those types.
    // Using *anyopaque here is "dangerous", in that it requires the composer
    // to pass the right value, which normally would be itself (`*Self`), but
    // only because (as of now) everything that uses KeyValueList has no prototype
    list: *anyopaque,

    pub const Entry = struct { []const u8, []const u8 };

    pub fn next(self: *Iterator, _: *const Execution) ?Iterator.Entry {
        const index = self.index;
        const entries = self.kv._entries.items;
        if (index >= entries.len) {
            return null;
        }
        self.index = index + 1;

        const e = &entries[index];
        return .{ e.name.str(), e.value.str() };
    }
};

pub fn iterator(self: *const KeyValueList) Iterator {
    return .{ .list = self };
}

const GenericIterator = @import("collections/iterator.zig").Entry;
pub const KeyIterator = GenericIterator(Iterator, "0");
pub const ValueIterator = GenericIterator(Iterator, "1");
pub const EntryIterator = GenericIterator(Iterator, null);

const testing = @import("../../testing.zig");

test "KeyValueList: urlEncode UTF-8" {
    // Test that UTF-8 characters are properly percent-encoded (not double-encoded)
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "cafe", "café"); // é = C3 A9 in UTF-8

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, null, "UTF-8", &buf.writer);

    // é (U+00E9) in UTF-8 is C3 A9, percent-encoded as %C3%A9
    try testing.expectString("cafe=caf%C3%A9", buf.written());
}

test "KeyValueList: urlEncode .form percent-encodes ~" {
    // '~' is in the application/x-www-form-urlencoded percent-encode set, so it
    // must become %7E in both .form and .query modes (not left literal).
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "q", "a~b");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, null, "UTF-8", &buf.writer);

    try testing.expectString("q=a%7Eb", buf.written());
}

test "KeyValueList: urlEncode UTF-8 CJK" {
    // Test 3-byte UTF-8 characters (Chinese/Japanese)
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "text", "中文"); // 中 = E4 B8 AD, 文 = E6 96 87

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, null, "UTF-8", &buf.writer);

    try testing.expectString("text=%E4%B8%AD%E6%96%87", buf.written());
}

test "KeyValueList: urlEncode GBK with NCR fallback" {
    // Test legacy encoding with NCR fallback for unmappable characters
    // U+3D34 (㴴) is NOT in GBK, should become &#15668;
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "q", "\u{3D34}");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, allocator, "GBK", &buf.writer);

    // &#15668; percent-encoded is %26%2315668%3B
    try testing.expectString("q=%26%2315668%3B", buf.written());
}

test "KeyValueList: urlEncode GBK mappable character" {
    // Test legacy encoding with a character that IS in GBK
    // U+4E2D (中) IS in GBK, should encode to GBK bytes D6 D0
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "q", "中");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, allocator, "GBK", &buf.writer);

    // GBK encoding of 中 is D6 D0, percent-encoded as %D6%D0
    try testing.expectString("q=%D6%D0", buf.written());
}

test "KeyValueList: urlEncode Big5 unmappable character" {
    // U+70A3 (炣) is NOT in Big5, should become &#28835;
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "q", "\u{70A3}");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, allocator, "Big5", &buf.writer);

    // &#28835; percent-encoded is %26%2328835%3B
    try testing.expectString("q=%26%2328835%3B", buf.written());
}

// HTML form-data set encoding algorithm: line endings in entry names and values
// are normalized to CRLF — every stray LF (not preceded by CR) and every stray
// CR (not followed by LF) is replaced with CR+LF before percent-encoding. The
// normalization applies only to .form mode; URLSearchParams (.query) follows
// the URL standard's serializer, which doesn't normalize.
// https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#url-encoded-form-data
test "KeyValueList: urlEncode .form normalizes stray LF to CRLF" {
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "msg", "line1\nline2\nline3");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, null, "UTF-8", &buf.writer);

    try testing.expectString("msg=line1%0D%0Aline2%0D%0Aline3", buf.written());
}

test "KeyValueList: urlEncode .form normalizes stray CR to CRLF" {
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "msg", "line1\rline2");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, null, "UTF-8", &buf.writer);

    try testing.expectString("msg=line1%0D%0Aline2", buf.written());
}

test "KeyValueList: urlEncode .form preserves existing CRLF" {
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "msg", "line1\r\nline2");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, null, "UTF-8", &buf.writer);

    try testing.expectString("msg=line1%0D%0Aline2", buf.written());
}

test "KeyValueList: urlEncode .form handles mixed line endings" {
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    // CR LF, then bare LF, then bare CR -> three CRLF sequences.
    try list.append(allocator, "msg", "a\r\nb\nc\rd");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, null, "UTF-8", &buf.writer);

    try testing.expectString("msg=a%0D%0Ab%0D%0Ac%0D%0Ad", buf.written());
}

test "KeyValueList: urlEncode .form normalizes line endings in entry names" {
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "n\nm", "v");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, null, "UTF-8", &buf.writer);

    try testing.expectString("n%0D%0Am=v", buf.written());
}

test "KeyValueList: urlEncode .form normalizes legacy charsets too" {
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "msg", "a\nb");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.form, allocator, "GBK", &buf.writer);

    try testing.expectString("msg=a%0D%0Ab", buf.written());
}

test "KeyValueList: urlEncode .query does NOT normalize line endings" {
    // URL standard's application/x-www-form-urlencoded serializer (used by
    // URLSearchParams) does not perform CRLF normalization — only the HTML
    // form-data set encoding wrapper does. https://url.spec.whatwg.org/#concept-urlencoded-serializer
    const allocator = testing.arena_allocator;
    var list = KeyValueList.init();
    try list.append(allocator, "msg", "a\nb\rc");

    var buf = std.Io.Writer.Allocating.init(allocator);
    try list.urlEncode(.query, null, "UTF-8", &buf.writer);

    try testing.expectString("msg=a%0Ab%0Dc", buf.written());
}

test "KeyValueList: urlEncode all 256 byte values in .query and .form modes" {
    const allocator = testing.arena_allocator;
    var all_bytes: [256]u8 = undefined;
    for (0..256) |idx| {
        all_bytes[idx] = @intCast(idx);
    }

    var exp_query = std.Io.Writer.Allocating.init(allocator);
    var exp_form = std.Io.Writer.Allocating.init(allocator);
    var i: usize = 0;
    while (i < all_bytes.len) : (i += 1) {
        const b = all_bytes[i];
        const unres = switch (b) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '*' => true,
            else => false,
        };
        if (unres) {
            try exp_query.writer.writeByte(b);
            try exp_form.writer.writeByte(b);
        } else if (b == ' ') {
            try exp_query.writer.writeByte('+');
            try exp_form.writer.writeByte('+');
        } else {
            try exp_query.writer.print("%{X:0>2}", .{b});
            if (b == '\n' or b == '\r') {
                try exp_form.writer.writeAll("%0D%0A");
            } else {
                try exp_form.writer.print("%{X:0>2}", .{b});
            }
        }
    }

    var got_query = std.Io.Writer.Allocating.init(allocator);
    try urlEncodeBytes(&all_bytes, .query, &got_query.writer);
    try testing.expectString(exp_query.written(), got_query.written());

    var got_form = std.Io.Writer.Allocating.init(allocator);
    try urlEncodeBytes(&all_bytes, .form, &got_form.writer);
    try testing.expectString(exp_form.written(), got_form.written());
}

test "KeyValueList: urlEncode SIMD boundaries and CRLF lane straddles" {
    const allocator = testing.arena_allocator;
    const unres_64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

    // Pure unreserved prefixes around 16-byte vector boundaries
    for ([_]usize{ 0, 1, 15, 16, 17, 31, 32, 33, 64 }) |n| {
        var got = std.Io.Writer.Allocating.init(allocator);
        try urlEncodeBytes(unres_64[0..n], .query, &got.writer);
        try testing.expectString(unres_64[0..n], got.written());
    }

    // First escaped byte at lanes 0, 15, 16, 31
    for ([_]usize{ 0, 15, 16, 31 }) |pos| {
        var input: [36]u8 = undefined;
        @memcpy(&input, unres_64[0..36]);
        input[pos] = '~';

        var expected = std.Io.Writer.Allocating.init(allocator);
        try expected.writer.writeAll(input[0..pos]);
        try expected.writer.writeAll("%7E");
        try expected.writer.writeAll(input[pos + 1 ..]);

        var got = std.Io.Writer.Allocating.init(allocator);
        try urlEncodeBytes(&input, .query, &got.writer);
        try testing.expectString(expected.written(), got.written());
    }

    // CRLF pair straddling 16-byte boundary (CR at byte 15, LF at byte 16), plus trailing CR
    const crlf_straddle = "0123456789abcde\r\nfghijklmnopqrs\r\nt\r\r\n\n\r";
    var got_form = std.Io.Writer.Allocating.init(allocator);
    try urlEncodeBytes(crlf_straddle, .form, &got_form.writer);
    try testing.expectString("0123456789abcde%0D%0Afghijklmnopqrs%0D%0At%0D%0A%0D%0A%0D%0A%0D%0A", got_form.written());

    var got_query = std.Io.Writer.Allocating.init(allocator);
    try urlEncodeBytes(crlf_straddle, .query, &got_query.writer);
    try testing.expectString("0123456789abcde%0D%0Afghijklmnopqrs%0D%0At%0D%0D%0A%0A%0D", got_query.written());
}

test "KeyValueList: urlEncode exact fixed and unbuffered writers" {
    const allocator = testing.arena_allocator;
    const sample = "prefix0123456789 a~b&c;d\r\ne\nf\rg\r";
    const exp_query = "prefix0123456789+a%7Eb%26c%3Bd%0D%0Ae%0Af%0Dg%0D";
    const exp_form = "prefix0123456789+a%7Eb%26c%3Bd%0D%0Ae%0D%0Af%0D%0Ag%0D%0A";

    // Exact-size fixed buffer exercises the < max_write tail fallback
    var fixed_q_buf: [exp_query.len]u8 = undefined;
    var fixed_q = std.Io.Writer.fixed(&fixed_q_buf);
    try urlEncodeBytes(sample, .query, &fixed_q);
    try testing.expectString(exp_query, fixed_q.buffered());

    var fixed_f_buf: [exp_form.len]u8 = undefined;
    var fixed_f = std.Io.Writer.fixed(&fixed_f_buf);
    try urlEncodeBytes(sample, .form, &fixed_f);
    try testing.expectString(exp_form, fixed_f.buffered());

    // 0-byte unbuffered writer forces the fallback path on every byte
    const UnbufferedWriter = struct {
        alloc: Allocator,
        list: std.ArrayList(u8) = .empty,
        interface: std.Io.Writer,

        fn init(a: Allocator) @This() {
            return .{
                .alloc = a,
                .interface = .{
                    .vtable = &.{ .drain = drain },
                    .buffer = &.{},
                },
            };
        }

        fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("interface", io_w));
            var total: usize = 0;
            for (data[0 .. data.len - 1]) |slice| {
                self.list.appendSlice(self.alloc, slice) catch return error.WriteFailed;
                total += slice.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| {
                self.list.appendSlice(self.alloc, last) catch return error.WriteFailed;
                total += last.len;
            }
            return total;
        }
    };

    var unbuf_q = UnbufferedWriter.init(allocator);
    try urlEncodeBytes(sample, .query, &unbuf_q.interface);
    try testing.expectString(exp_query, unbuf_q.list.items);

    var unbuf_f = UnbufferedWriter.init(allocator);
    try urlEncodeBytes(sample, .form, &unbuf_f.interface);
    try testing.expectString(exp_form, unbuf_f.list.items);
}
