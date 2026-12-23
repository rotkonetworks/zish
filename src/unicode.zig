//! unicode.zig — UTF-8 boundary helpers, display-width lookup, ANSI-aware
//! width measurement, and width-bounded prefix truncation.
//!
//! Display-width tables and the deduplicated 2-level BMP lookup table are
//! adapted from szn's char_width.zig; ANSI-aware width/truncation helpers are
//! adapted from szn's status.zig. Zero dependencies beyond `std`, zero heap
//! allocations, zero mutable globals.

const std = @import("std");

// ── UTF-8 byte-boundary helpers ──

/// Byte length of the UTF-8 sequence starting at `pos`. Returns 0 at end of
/// slice and 1 for any invalid, truncated, overlong, surrogate, or out-of-range
/// sequence (strict RFC 3629) so callers always make forward progress and never
/// swallow following bytes.
pub fn utf8CharLen(text: []const u8, pos: usize) usize {
    if (pos >= text.len) return 0;
    const b0 = text[pos];
    if (b0 < 0x80) return 1;
    const expected: usize = std.unicode.utf8ByteSequenceLength(b0) catch return 1;
    if (pos + expected > text.len) return 1;
    _ = std.unicode.utf8Decode(text[pos .. pos + expected]) catch return 1;
    return expected;
}

/// Start byte index of the UTF-8 character immediately before `pos`.
pub fn utf8PrevChar(text: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    const end = @min(pos, text.len);
    var i = end - 1;
    var cont: usize = 0;
    while (i > 0 and cont < 3 and (text[i] & 0xC0) == 0x80) {
        i -= 1;
        cont += 1;
    }
    if (cont > 0 and utf8CharLen(text, i) == end - i) return i;
    return end - 1;
}

/// Start byte index of the UTF-8 character immediately after `pos`.
pub fn utf8NextChar(text: []const u8, pos: usize) usize {
    if (pos >= text.len) return text.len;
    return pos + utf8CharLen(text, pos);
}

/// Snap `idx` down to the start of the UTF-8 character containing it.
/// Valid boundaries (0, len, ASCII, valid lead bytes, orphan continuations)
/// are returned unchanged.
pub fn utf8FloorBoundary(text: []const u8, idx: usize) usize {
    const clamped = @min(idx, text.len);
    if (clamped == 0 or clamped == text.len) return clamped;
    if ((text[clamped] & 0xC0) != 0x80) return clamped;
    var i = clamped;
    var steps: usize = 0;
    while (i > 0 and steps < 4 and (text[i] & 0xC0) == 0x80) {
        i -= 1;
        steps += 1;
    }
    if (i < clamped) {
        if (i + utf8CharLen(text, i) > clamped) return i;
        if (text[i] >= 0xC2 and text[i] <= 0xF4) {
            const expected: usize = std.unicode.utf8ByteSequenceLength(text[i]) catch return clamped;
            if (i + expected > clamped and i + expected > text.len) return i;
        }
    }
    return clamped;
}

/// Number of UTF-8 characters (with malformed bytes counted as 1 each) in `text`.
pub fn utf8CodepointCount(text: []const u8) usize {
    var i: usize = 0;
    var count: usize = 0;
    while (i < text.len) {
        i += utf8CharLen(text, i);
        count += 1;
    }
    return count;
}

// ── Display-width tables (2-level deduplicated BMP + supplementary search) ──

const WidthRange = struct {
    start: u21,
    end: u21,
    width: u2,
};

fn searchTable(key: u21, ranges: []const WidthRange) bool {
    if (ranges.len == 0) return false;
    if (key < ranges[0].start or key > ranges[ranges.len - 1].end) return false;
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (key < ranges[mid].start) {
            hi = mid;
        } else if (key > ranges[mid].end) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

// Packs 4 x 2-bit widths per byte (64 bytes per 256-codepoint page) and
// deduplicates identical pages at comptime (~4 KiB total rodata). Replaces
// up to 3 binary searches per BMP codepoint with 2 L1 array loads.
fn comptimePaintRange(pages: *[256][64]u8, start_cp: u32, end_cp: u32, width: u2) void {
    const fill_byte: u8 = @as(u8, width) * 0x55;
    var cp: u32 = start_cp;
    while (cp <= end_cp) {
        if ((cp & 0xFF) == 0 and cp + 255 <= end_cp) {
            @memset(&pages[cp >> 8], fill_byte);
            cp += 256;
        } else {
            const page = cp >> 8;
            const low = cp & 0xFF;
            const byte_idx = low >> 2;
            const shift: u3 = @intCast((low & 3) * 2);
            pages[page][byte_idx] = (pages[page][byte_idx] & ~(@as(u8, 3) << shift)) | (@as(u8, width) << shift);
            cp += 1;
        }
    }
}

const bmp_raw_pages: [256][64]u8 = blk: {
    @setEvalBranchQuota(200_000);
    var pages: [256][64]u8 = undefined;
    for (&pages) |*p| @memset(p, 0x55); // default width 1

    // Paint in reverse precedence order so zero_width wins over wide/emoji,
    // matching the reference lookup order.
    for (emoji_presentation_ranges) |r| {
        if (r.start <= 0xFFFF) {
            const s = @max(@as(u32, r.start), 0x0300);
            const e = @min(@as(u32, r.end), 0xFFFF);
            if (s <= e) comptimePaintRange(&pages, s, e, 2);
        }
    }
    for (wide_ranges) |r| {
        if (r.start <= 0xFFFF) {
            const s = @max(@as(u32, r.start), 0x0300);
            const e = @min(@as(u32, r.end), 0xFFFF);
            if (s <= e) comptimePaintRange(&pages, s, e, 2);
        }
    }
    for (zero_width_ranges) |r| {
        if (r.start <= 0xFFFF) {
            const s = @max(@as(u32, r.start), 0x0300);
            const e = @min(@as(u32, r.end), 0xFFFF);
            if (s <= e) comptimePaintRange(&pages, s, e, 0);
        }
    }
    comptimePaintRange(&pages, 0x00, 0x1F, 0);
    comptimePaintRange(&pages, 0x7F, 0x9F, 0);
    break :blk pages;
};

const bmp_table_meta = blk: {
    @setEvalBranchQuota(200_000);
    var page_idx: [256]u8 = std.mem.zeroes([256]u8);
    var unique_pages: [256][64]u8 = undefined;
    var count: usize = 0;
    for (bmp_raw_pages, 0..) |page, p| {
        var found: ?usize = null;
        var u: usize = 0;
        while (u < count) : (u += 1) {
            if (std.mem.eql(u8, &unique_pages[u], &page)) {
                found = u;
                break;
            }
        }
        if (found) |idx| {
            page_idx[p] = @intCast(idx);
        } else {
            unique_pages[count] = page;
            page_idx[p] = @intCast(count);
            count += 1;
        }
    }
    break :blk .{ .index = page_idx, .count = count, .pages = unique_pages };
};

const bmp_page_index: [256]u8 = bmp_table_meta.index;
const bmp_blocks: [bmp_table_meta.count][64]u8 = bmp_table_meta.pages[0..bmp_table_meta.count].*;

fn supplStartIndex(comptime ranges: []const WidthRange) usize {
    for (ranges, 0..) |r, i| {
        if (r.end >= 0x10000) return i;
    }
    return ranges.len;
}

const suppl_zero_width_ranges = zero_width_ranges[supplStartIndex(&zero_width_ranges)..];
const suppl_wide_ranges = wide_ranges[supplStartIndex(&wide_ranges)..];
const suppl_emoji_ranges = emoji_presentation_ranges[supplStartIndex(&emoji_presentation_ranges)..];

/// Terminal cell width (0, 1, or 2) of a Unicode scalar value.
pub fn charWidth(cp: u21) u2 {
    // Fast path: ASCII printable + Latin-1 Supplement (0 memory loads).
    if (cp < 0x0300) {
        // Zero-width controls are C0 (0x00..0x1F) plus DEL and C1 (0x7F..0x9F).
        // U+00A0 NO-BREAK SPACE is a printable width-1 character.
        if (cp < 0x20 or (cp >= 0x7F and cp <= 0x9F)) return 0;
        return 1;
    }

    // O(1) 2-level table lookup for BMP codepoints (0x0300..0xFFFF).
    if (cp <= 0xFFFF) {
        const page = bmp_page_index[cp >> 8];
        const low: u8 = @truncate(cp);
        const byte = bmp_blocks[page][low >> 2];
        const shift: u3 = @intCast((low & 3) * 2);
        return @truncate(byte >> shift);
    }

    // Supplementary planes (>= 0x10000): binary search only supplementary slices.
    if (searchTable(cp, suppl_zero_width_ranges)) return 0;
    if (searchTable(cp, suppl_wide_ranges)) return 2;
    if (searchTable(cp, suppl_emoji_ranges)) return 2;

    return 1;
}

const zero_width_ranges = [_]WidthRange{
    // Combining Diacritical Marks
    .{ .start = 0x0300, .end = 0x036F, .width = 0 },
    .{ .start = 0x0483, .end = 0x0489, .width = 0 },
    .{ .start = 0x0591, .end = 0x05BD, .width = 0 },
    .{ .start = 0x05BF, .end = 0x05BF, .width = 0 },
    .{ .start = 0x05C1, .end = 0x05C2, .width = 0 },
    .{ .start = 0x05C4, .end = 0x05C5, .width = 0 },
    .{ .start = 0x05C7, .end = 0x05C7, .width = 0 },
    .{ .start = 0x0600, .end = 0x0605, .width = 0 },
    .{ .start = 0x0610, .end = 0x061A, .width = 0 },
    .{ .start = 0x061C, .end = 0x061C, .width = 0 },
    .{ .start = 0x064B, .end = 0x065F, .width = 0 },
    .{ .start = 0x0670, .end = 0x0670, .width = 0 },
    .{ .start = 0x06D6, .end = 0x06DD, .width = 0 },
    .{ .start = 0x06DF, .end = 0x06E4, .width = 0 },
    .{ .start = 0x06E7, .end = 0x06E8, .width = 0 },
    .{ .start = 0x06EA, .end = 0x06ED, .width = 0 },
    .{ .start = 0x070F, .end = 0x070F, .width = 0 },
    .{ .start = 0x0711, .end = 0x0711, .width = 0 },
    .{ .start = 0x0730, .end = 0x074A, .width = 0 },
    .{ .start = 0x07A6, .end = 0x07B0, .width = 0 },
    .{ .start = 0x07EB, .end = 0x07F3, .width = 0 },
    .{ .start = 0x07FD, .end = 0x07FD, .width = 0 },
    .{ .start = 0x0816, .end = 0x0819, .width = 0 },
    .{ .start = 0x081B, .end = 0x0823, .width = 0 },
    .{ .start = 0x0825, .end = 0x0827, .width = 0 },
    .{ .start = 0x0829, .end = 0x082D, .width = 0 },
    .{ .start = 0x0859, .end = 0x085B, .width = 0 },
    .{ .start = 0x0897, .end = 0x0897, .width = 0 },
    .{ .start = 0x0898, .end = 0x089F, .width = 0 },
    .{ .start = 0x08CA, .end = 0x08E1, .width = 0 },
    .{ .start = 0x08E3, .end = 0x0903, .width = 0 },
    .{ .start = 0x093A, .end = 0x093C, .width = 0 },
    .{ .start = 0x093E, .end = 0x094F, .width = 0 },
    .{ .start = 0x0951, .end = 0x0957, .width = 0 },
    .{ .start = 0x0962, .end = 0x0963, .width = 0 },
    .{ .start = 0x0981, .end = 0x0983, .width = 0 },
    .{ .start = 0x09BC, .end = 0x09BC, .width = 0 },
    .{ .start = 0x09BE, .end = 0x09C4, .width = 0 },
    .{ .start = 0x09C7, .end = 0x09C8, .width = 0 },
    .{ .start = 0x09CB, .end = 0x09CD, .width = 0 },
    .{ .start = 0x09D7, .end = 0x09D7, .width = 0 },
    .{ .start = 0x09E2, .end = 0x09E3, .width = 0 },
    .{ .start = 0x09FE, .end = 0x09FE, .width = 0 },
    .{ .start = 0x0A01, .end = 0x0A03, .width = 0 },
    .{ .start = 0x0A3C, .end = 0x0A3C, .width = 0 },
    .{ .start = 0x0A3E, .end = 0x0A42, .width = 0 },
    .{ .start = 0x0A47, .end = 0x0A48, .width = 0 },
    .{ .start = 0x0A4B, .end = 0x0A4D, .width = 0 },
    .{ .start = 0x0A51, .end = 0x0A51, .width = 0 },
    .{ .start = 0x0A70, .end = 0x0A71, .width = 0 },
    .{ .start = 0x0A75, .end = 0x0A75, .width = 0 },
    .{ .start = 0x0A81, .end = 0x0A83, .width = 0 },
    .{ .start = 0x0ABC, .end = 0x0ABC, .width = 0 },
    .{ .start = 0x0ABE, .end = 0x0AC5, .width = 0 },
    .{ .start = 0x0AC7, .end = 0x0AC9, .width = 0 },
    .{ .start = 0x0ACB, .end = 0x0ACD, .width = 0 },
    .{ .start = 0x0AE2, .end = 0x0AE3, .width = 0 },
    .{ .start = 0x0AFA, .end = 0x0AFF, .width = 0 },
    .{ .start = 0x0B01, .end = 0x0B03, .width = 0 },
    .{ .start = 0x0B3C, .end = 0x0B3F, .width = 0 },
    .{ .start = 0x0B41, .end = 0x0B44, .width = 0 },
    .{ .start = 0x0B4D, .end = 0x0B4D, .width = 0 },
    .{ .start = 0x0B55, .end = 0x0B56, .width = 0 },
    .{ .start = 0x0B62, .end = 0x0B63, .width = 0 },
    .{ .start = 0x0B82, .end = 0x0B82, .width = 0 },
    .{ .start = 0x0BBE, .end = 0x0BC2, .width = 0 },
    .{ .start = 0x0BC6, .end = 0x0BC8, .width = 0 },
    .{ .start = 0x0BCA, .end = 0x0BCD, .width = 0 },
    .{ .start = 0x0BD7, .end = 0x0BD7, .width = 0 },
    .{ .start = 0x0C00, .end = 0x0C04, .width = 0 },
    .{ .start = 0x0C3C, .end = 0x0C3C, .width = 0 },
    .{ .start = 0x0C3E, .end = 0x0C44, .width = 0 },
    .{ .start = 0x0C46, .end = 0x0C48, .width = 0 },
    .{ .start = 0x0C4A, .end = 0x0C4D, .width = 0 },
    .{ .start = 0x0C55, .end = 0x0C56, .width = 0 },
    .{ .start = 0x0C62, .end = 0x0C63, .width = 0 },
    .{ .start = 0x0C81, .end = 0x0C83, .width = 0 },
    .{ .start = 0x0CBC, .end = 0x0CBC, .width = 0 },
    .{ .start = 0x0CBE, .end = 0x0CC4, .width = 0 },
    .{ .start = 0x0CC6, .end = 0x0CC8, .width = 0 },
    .{ .start = 0x0CCA, .end = 0x0CCD, .width = 0 },
    .{ .start = 0x0CD5, .end = 0x0CD6, .width = 0 },
    .{ .start = 0x0CE2, .end = 0x0CE3, .width = 0 },
    .{ .start = 0x0D00, .end = 0x0D03, .width = 0 },
    .{ .start = 0x0D3B, .end = 0x0D3C, .width = 0 },
    .{ .start = 0x0D3E, .end = 0x0D44, .width = 0 },
    .{ .start = 0x0D4D, .end = 0x0D4D, .width = 0 },
    .{ .start = 0x0D57, .end = 0x0D57, .width = 0 },
    .{ .start = 0x0D62, .end = 0x0D63, .width = 0 },
    .{ .start = 0x0D81, .end = 0x0D83, .width = 0 },
    .{ .start = 0x0DCA, .end = 0x0DCA, .width = 0 },
    .{ .start = 0x0DCF, .end = 0x0DD4, .width = 0 },
    .{ .start = 0x0DD6, .end = 0x0DD6, .width = 0 },
    .{ .start = 0x0DD8, .end = 0x0DDF, .width = 0 },
    .{ .start = 0x0DF2, .end = 0x0DF3, .width = 0 },
    .{ .start = 0x0E31, .end = 0x0E31, .width = 0 },
    .{ .start = 0x0E34, .end = 0x0E3A, .width = 0 },
    .{ .start = 0x0E47, .end = 0x0E4E, .width = 0 },
    .{ .start = 0x0EB1, .end = 0x0EB1, .width = 0 },
    .{ .start = 0x0EB4, .end = 0x0EBC, .width = 0 },
    .{ .start = 0x0EC7, .end = 0x0ECE, .width = 0 },
    .{ .start = 0x0F18, .end = 0x0F19, .width = 0 },
    .{ .start = 0x0F35, .end = 0x0F35, .width = 0 },
    .{ .start = 0x0F37, .end = 0x0F37, .width = 0 },
    .{ .start = 0x0F39, .end = 0x0F39, .width = 0 },
    .{ .start = 0x0F3E, .end = 0x0F3F, .width = 0 },
    .{ .start = 0x0F71, .end = 0x0F84, .width = 0 },
    .{ .start = 0x0F86, .end = 0x0F87, .width = 0 },
    .{ .start = 0x0F8D, .end = 0x0F97, .width = 0 },
    .{ .start = 0x0F99, .end = 0x0FBC, .width = 0 },
    .{ .start = 0x0FC6, .end = 0x0FC6, .width = 0 },
    .{ .start = 0x102B, .end = 0x103E, .width = 0 },
    .{ .start = 0x1056, .end = 0x1059, .width = 0 },
    .{ .start = 0x105E, .end = 0x1060, .width = 0 },
    .{ .start = 0x1062, .end = 0x1064, .width = 0 },
    .{ .start = 0x1067, .end = 0x106D, .width = 0 },
    .{ .start = 0x1071, .end = 0x1074, .width = 0 },
    .{ .start = 0x1082, .end = 0x108D, .width = 0 },
    .{ .start = 0x108F, .end = 0x108F, .width = 0 },
    .{ .start = 0x109A, .end = 0x109D, .width = 0 },
    .{ .start = 0x1160, .end = 0x11FF, .width = 0 },
    .{ .start = 0x135D, .end = 0x135F, .width = 0 },
    .{ .start = 0x1712, .end = 0x1715, .width = 0 },
    .{ .start = 0x1732, .end = 0x1734, .width = 0 },
    .{ .start = 0x1752, .end = 0x1753, .width = 0 },
    .{ .start = 0x1772, .end = 0x1773, .width = 0 },
    .{ .start = 0x17B4, .end = 0x17D3, .width = 0 },
    .{ .start = 0x17DD, .end = 0x17DD, .width = 0 },
    .{ .start = 0x180B, .end = 0x180F, .width = 0 },
    .{ .start = 0x1885, .end = 0x1886, .width = 0 },
    .{ .start = 0x18A9, .end = 0x18A9, .width = 0 },
    .{ .start = 0x1920, .end = 0x192B, .width = 0 },
    .{ .start = 0x1930, .end = 0x193B, .width = 0 },
    .{ .start = 0x1A17, .end = 0x1A1B, .width = 0 },
    .{ .start = 0x1A55, .end = 0x1A5E, .width = 0 },
    .{ .start = 0x1A60, .end = 0x1A7C, .width = 0 },
    .{ .start = 0x1A7F, .end = 0x1A7F, .width = 0 },
    .{ .start = 0x1AB0, .end = 0x1ACE, .width = 0 },
    .{ .start = 0x1B00, .end = 0x1B04, .width = 0 },
    .{ .start = 0x1B34, .end = 0x1B44, .width = 0 },
    .{ .start = 0x1B6B, .end = 0x1B73, .width = 0 },
    .{ .start = 0x1B80, .end = 0x1B82, .width = 0 },
    .{ .start = 0x1BA1, .end = 0x1BAD, .width = 0 },
    .{ .start = 0x1BE6, .end = 0x1BF3, .width = 0 },
    .{ .start = 0x1C24, .end = 0x1C37, .width = 0 },
    .{ .start = 0x1CD0, .end = 0x1CD2, .width = 0 },
    .{ .start = 0x1CD4, .end = 0x1CE8, .width = 0 },
    .{ .start = 0x1CED, .end = 0x1CED, .width = 0 },
    .{ .start = 0x1CF4, .end = 0x1CF4, .width = 0 },
    .{ .start = 0x1CF7, .end = 0x1CF9, .width = 0 },
    .{ .start = 0x1DC0, .end = 0x1DFF, .width = 0 },
    .{ .start = 0x200B, .end = 0x200F, .width = 0 },
    .{ .start = 0x2028, .end = 0x202E, .width = 0 },
    .{ .start = 0x2060, .end = 0x2064, .width = 0 },
    .{ .start = 0x2066, .end = 0x206F, .width = 0 },
    .{ .start = 0x20D0, .end = 0x20F0, .width = 0 },
    .{ .start = 0x2CEF, .end = 0x2CF1, .width = 0 },
    .{ .start = 0x2D7F, .end = 0x2D7F, .width = 0 },
    .{ .start = 0x2DE0, .end = 0x2DFF, .width = 0 },
    .{ .start = 0x302A, .end = 0x302F, .width = 0 },
    .{ .start = 0x3099, .end = 0x309A, .width = 0 },
    .{ .start = 0xA66F, .end = 0xA672, .width = 0 },
    .{ .start = 0xA674, .end = 0xA67D, .width = 0 },
    .{ .start = 0xA69E, .end = 0xA69F, .width = 0 },
    .{ .start = 0xA6F0, .end = 0xA6F1, .width = 0 },
    .{ .start = 0xA802, .end = 0xA802, .width = 0 },
    .{ .start = 0xA806, .end = 0xA806, .width = 0 },
    .{ .start = 0xA80B, .end = 0xA80B, .width = 0 },
    .{ .start = 0xA823, .end = 0xA827, .width = 0 },
    .{ .start = 0xA82C, .end = 0xA82C, .width = 0 },
    .{ .start = 0xA880, .end = 0xA881, .width = 0 },
    .{ .start = 0xA8B4, .end = 0xA8C5, .width = 0 },
    .{ .start = 0xA8E0, .end = 0xA8F1, .width = 0 },
    .{ .start = 0xA8FF, .end = 0xA8FF, .width = 0 },
    .{ .start = 0xA926, .end = 0xA92D, .width = 0 },
    .{ .start = 0xA947, .end = 0xA953, .width = 0 },
    .{ .start = 0xA980, .end = 0xA983, .width = 0 },
    .{ .start = 0xA9B3, .end = 0xA9C0, .width = 0 },
    .{ .start = 0xA9E5, .end = 0xA9E5, .width = 0 },
    .{ .start = 0xAA29, .end = 0xAA36, .width = 0 },
    .{ .start = 0xAA43, .end = 0xAA43, .width = 0 },
    .{ .start = 0xAA4C, .end = 0xAA4D, .width = 0 },
    .{ .start = 0xAA7B, .end = 0xAA7D, .width = 0 },
    .{ .start = 0xAAB0, .end = 0xAAB0, .width = 0 },
    .{ .start = 0xAAB2, .end = 0xAAB4, .width = 0 },
    .{ .start = 0xAAB7, .end = 0xAAB8, .width = 0 },
    .{ .start = 0xAABE, .end = 0xAABF, .width = 0 },
    .{ .start = 0xAAC1, .end = 0xAAC1, .width = 0 },
    .{ .start = 0xAAEB, .end = 0xAAEF, .width = 0 },
    .{ .start = 0xAAF5, .end = 0xAAF6, .width = 0 },
    .{ .start = 0xABE3, .end = 0xABEA, .width = 0 },
    .{ .start = 0xABEC, .end = 0xABED, .width = 0 },
    .{ .start = 0xD7B0, .end = 0xD7FB, .width = 0 },
    .{ .start = 0xFB1E, .end = 0xFB1E, .width = 0 },
    .{ .start = 0xFE00, .end = 0xFE0F, .width = 0 },
    .{ .start = 0xFE20, .end = 0xFE2F, .width = 0 },
    .{ .start = 0xFEFF, .end = 0xFEFF, .width = 0 },
    .{ .start = 0xFFF9, .end = 0xFFFB, .width = 0 },
    .{ .start = 0x101FD, .end = 0x101FD, .width = 0 },
    .{ .start = 0x102E0, .end = 0x102E0, .width = 0 },
    .{ .start = 0x10376, .end = 0x1037A, .width = 0 },
    .{ .start = 0x10A01, .end = 0x10A03, .width = 0 },
    .{ .start = 0x10A05, .end = 0x10A06, .width = 0 },
    .{ .start = 0x10A0C, .end = 0x10A0F, .width = 0 },
    .{ .start = 0x10A38, .end = 0x10A3A, .width = 0 },
    .{ .start = 0x10A3F, .end = 0x10A3F, .width = 0 },
    .{ .start = 0x10AE5, .end = 0x10AE6, .width = 0 },
    .{ .start = 0x10D24, .end = 0x10D27, .width = 0 },
    .{ .start = 0x10D69, .end = 0x10D6D, .width = 0 },
    .{ .start = 0x10EAB, .end = 0x10EAC, .width = 0 },
    .{ .start = 0x10EFC, .end = 0x10EFF, .width = 0 },
    .{ .start = 0x10F46, .end = 0x10F50, .width = 0 },
    .{ .start = 0x10F82, .end = 0x10F85, .width = 0 },
    .{ .start = 0x11000, .end = 0x11002, .width = 0 },
    .{ .start = 0x11038, .end = 0x11046, .width = 0 },
    .{ .start = 0x11070, .end = 0x11070, .width = 0 },
    .{ .start = 0x11073, .end = 0x11074, .width = 0 },
    .{ .start = 0x1107F, .end = 0x11082, .width = 0 },
    .{ .start = 0x110B0, .end = 0x110BA, .width = 0 },
    .{ .start = 0x110C2, .end = 0x110C2, .width = 0 },
    .{ .start = 0x11100, .end = 0x11102, .width = 0 },
    .{ .start = 0x11127, .end = 0x11134, .width = 0 },
    .{ .start = 0x11145, .end = 0x11146, .width = 0 },
    .{ .start = 0x11173, .end = 0x11173, .width = 0 },
    .{ .start = 0x11180, .end = 0x11182, .width = 0 },
    .{ .start = 0x111B3, .end = 0x111C0, .width = 0 },
    .{ .start = 0x111C9, .end = 0x111CC, .width = 0 },
    .{ .start = 0x111CE, .end = 0x111CF, .width = 0 },
    .{ .start = 0x1122C, .end = 0x11237, .width = 0 },
    .{ .start = 0x1123E, .end = 0x1123E, .width = 0 },
    .{ .start = 0x11241, .end = 0x11241, .width = 0 },
    .{ .start = 0x112DF, .end = 0x112EA, .width = 0 },
    .{ .start = 0x11300, .end = 0x11303, .width = 0 },
    .{ .start = 0x1133B, .end = 0x1133C, .width = 0 },
    .{ .start = 0x1133E, .end = 0x11344, .width = 0 },
    .{ .start = 0x11347, .end = 0x11348, .width = 0 },
    .{ .start = 0x1134B, .end = 0x1134D, .width = 0 },
    .{ .start = 0x11357, .end = 0x11357, .width = 0 },
    .{ .start = 0x11362, .end = 0x11363, .width = 0 },
    .{ .start = 0x11366, .end = 0x1136C, .width = 0 },
    .{ .start = 0x11370, .end = 0x11374, .width = 0 },
    .{ .start = 0x113BB, .end = 0x113C0, .width = 0 },
    .{ .start = 0x113CE, .end = 0x113CE, .width = 0 },
    .{ .start = 0x113D0, .end = 0x113D0, .width = 0 },
    .{ .start = 0x113D2, .end = 0x113D2, .width = 0 },
    .{ .start = 0x113E1, .end = 0x113E2, .width = 0 },
    .{ .start = 0x11435, .end = 0x11446, .width = 0 },
    .{ .start = 0x1145E, .end = 0x1145E, .width = 0 },
    .{ .start = 0x114B0, .end = 0x114C3, .width = 0 },
    .{ .start = 0x115AF, .end = 0x115B5, .width = 0 },
    .{ .start = 0x115B8, .end = 0x115C0, .width = 0 },
    .{ .start = 0x115DC, .end = 0x115DD, .width = 0 },
    .{ .start = 0x11630, .end = 0x11640, .width = 0 },
    .{ .start = 0x116AB, .end = 0x116B7, .width = 0 },
    .{ .start = 0x1171D, .end = 0x1172B, .width = 0 },
    .{ .start = 0x1182C, .end = 0x1183A, .width = 0 },
    .{ .start = 0x11930, .end = 0x11935, .width = 0 },
    .{ .start = 0x11937, .end = 0x11938, .width = 0 },
    .{ .start = 0x1193B, .end = 0x1193E, .width = 0 },
    .{ .start = 0x11940, .end = 0x11940, .width = 0 },
    .{ .start = 0x11942, .end = 0x11943, .width = 0 },
    .{ .start = 0x119D1, .end = 0x119D7, .width = 0 },
    .{ .start = 0x119DA, .end = 0x119E0, .width = 0 },
    .{ .start = 0x119E4, .end = 0x119E4, .width = 0 },
    .{ .start = 0x11A01, .end = 0x11A0A, .width = 0 },
    .{ .start = 0x11A33, .end = 0x11A39, .width = 0 },
    .{ .start = 0x11A3B, .end = 0x11A3E, .width = 0 },
    .{ .start = 0x11A47, .end = 0x11A47, .width = 0 },
    .{ .start = 0x11A51, .end = 0x11A5B, .width = 0 },
    .{ .start = 0x11A8A, .end = 0x11A99, .width = 0 },
    .{ .start = 0x11C2F, .end = 0x11C36, .width = 0 },
    .{ .start = 0x11C38, .end = 0x11C3F, .width = 0 },
    .{ .start = 0x11C92, .end = 0x11CA7, .width = 0 },
    .{ .start = 0x11CA9, .end = 0x11CB6, .width = 0 },
    .{ .start = 0x11D31, .end = 0x11D36, .width = 0 },
    .{ .start = 0x11D3A, .end = 0x11D3A, .width = 0 },
    .{ .start = 0x11D3C, .end = 0x11D3D, .width = 0 },
    .{ .start = 0x11D3F, .end = 0x11D45, .width = 0 },
    .{ .start = 0x11D47, .end = 0x11D47, .width = 0 },
    .{ .start = 0x11D8A, .end = 0x11D8E, .width = 0 },
    .{ .start = 0x11D90, .end = 0x11D91, .width = 0 },
    .{ .start = 0x11D93, .end = 0x11D97, .width = 0 },
    .{ .start = 0x11EF3, .end = 0x11EF6, .width = 0 },
    .{ .start = 0x11F00, .end = 0x11F01, .width = 0 },
    .{ .start = 0x11F36, .end = 0x11F3A, .width = 0 },
    .{ .start = 0x11F40, .end = 0x11F40, .width = 0 },
    .{ .start = 0x11F42, .end = 0x11F42, .width = 0 },
    .{ .start = 0x11F5A, .end = 0x11F5A, .width = 0 },
    .{ .start = 0x13440, .end = 0x13440, .width = 0 },
    .{ .start = 0x13447, .end = 0x13455, .width = 0 },
    .{ .start = 0x1611E, .end = 0x16129, .width = 0 },
    .{ .start = 0x1612D, .end = 0x1612F, .width = 0 },
    .{ .start = 0x16AF0, .end = 0x16AF4, .width = 0 },
    .{ .start = 0x16B30, .end = 0x16B36, .width = 0 },
    .{ .start = 0x16F4F, .end = 0x16F4F, .width = 0 },
    .{ .start = 0x16F51, .end = 0x16F87, .width = 0 },
    .{ .start = 0x16F8F, .end = 0x16F92, .width = 0 },
    .{ .start = 0x16FE4, .end = 0x16FE4, .width = 0 },
    .{ .start = 0x16FF0, .end = 0x16FF1, .width = 0 },
    .{ .start = 0x1BC9D, .end = 0x1BC9E, .width = 0 },
    .{ .start = 0x1BCA0, .end = 0x1BCA3, .width = 0 },
    .{ .start = 0x1CF00, .end = 0x1CF2D, .width = 0 },
    .{ .start = 0x1CF30, .end = 0x1CF46, .width = 0 },
    .{ .start = 0x1D165, .end = 0x1D169, .width = 0 },
    .{ .start = 0x1D16D, .end = 0x1D172, .width = 0 },
    .{ .start = 0x1D17B, .end = 0x1D182, .width = 0 },
    .{ .start = 0x1D185, .end = 0x1D18B, .width = 0 },
    .{ .start = 0x1D1AA, .end = 0x1D1AD, .width = 0 },
    .{ .start = 0x1D242, .end = 0x1D244, .width = 0 },
    .{ .start = 0x1DA00, .end = 0x1DA36, .width = 0 },
    .{ .start = 0x1DA3B, .end = 0x1DA6C, .width = 0 },
    .{ .start = 0x1DA75, .end = 0x1DA75, .width = 0 },
    .{ .start = 0x1DA84, .end = 0x1DA84, .width = 0 },
    .{ .start = 0x1DA9B, .end = 0x1DA9F, .width = 0 },
    .{ .start = 0x1DAA1, .end = 0x1DAAF, .width = 0 },
    .{ .start = 0x1E000, .end = 0x1E006, .width = 0 },
    .{ .start = 0x1E008, .end = 0x1E018, .width = 0 },
    .{ .start = 0x1E01B, .end = 0x1E021, .width = 0 },
    .{ .start = 0x1E023, .end = 0x1E024, .width = 0 },
    .{ .start = 0x1E026, .end = 0x1E02A, .width = 0 },
    .{ .start = 0x1E08F, .end = 0x1E08F, .width = 0 },
    .{ .start = 0x1E130, .end = 0x1E136, .width = 0 },
    .{ .start = 0x1E2AE, .end = 0x1E2AE, .width = 0 },
    .{ .start = 0x1E2EC, .end = 0x1E2EF, .width = 0 },
    .{ .start = 0x1E4EC, .end = 0x1E4EF, .width = 0 },
    .{ .start = 0x1E5EE, .end = 0x1E5EF, .width = 0 },
    .{ .start = 0x1E8D0, .end = 0x1E8D6, .width = 0 },
    .{ .start = 0x1E944, .end = 0x1E94A, .width = 0 },
    .{ .start = 0xE0001, .end = 0xE0001, .width = 0 },
    .{ .start = 0xE0020, .end = 0xE007F, .width = 0 },
    .{ .start = 0xE0100, .end = 0xE01EF, .width = 0 },
};

const wide_ranges = [_]WidthRange{
    .{ .start = 0x1100, .end = 0x115F, .width = 2 },
    .{ .start = 0x231A, .end = 0x231B, .width = 2 },
    .{ .start = 0x2329, .end = 0x232A, .width = 2 },
    .{ .start = 0x23E9, .end = 0x23EC, .width = 2 },
    .{ .start = 0x23F0, .end = 0x23F0, .width = 2 },
    .{ .start = 0x23F3, .end = 0x23F3, .width = 2 },
    .{ .start = 0x25FD, .end = 0x25FE, .width = 2 },
    .{ .start = 0x2614, .end = 0x2615, .width = 2 },
    .{ .start = 0x2630, .end = 0x2637, .width = 2 },
    .{ .start = 0x2648, .end = 0x2653, .width = 2 },
    .{ .start = 0x267F, .end = 0x267F, .width = 2 },
    .{ .start = 0x268A, .end = 0x268F, .width = 2 },
    .{ .start = 0x2693, .end = 0x2693, .width = 2 },
    .{ .start = 0x26A1, .end = 0x26A1, .width = 2 },
    .{ .start = 0x26AA, .end = 0x26AB, .width = 2 },
    .{ .start = 0x26BD, .end = 0x26BE, .width = 2 },
    .{ .start = 0x26C4, .end = 0x26C5, .width = 2 },
    .{ .start = 0x26CE, .end = 0x26CE, .width = 2 },
    .{ .start = 0x26D4, .end = 0x26D4, .width = 2 },
    .{ .start = 0x26EA, .end = 0x26EA, .width = 2 },
    .{ .start = 0x26F2, .end = 0x26F3, .width = 2 },
    .{ .start = 0x26F5, .end = 0x26F5, .width = 2 },
    .{ .start = 0x26FA, .end = 0x26FA, .width = 2 },
    .{ .start = 0x26FD, .end = 0x26FD, .width = 2 },
    .{ .start = 0x2705, .end = 0x2705, .width = 2 },
    .{ .start = 0x270A, .end = 0x270B, .width = 2 },
    .{ .start = 0x2728, .end = 0x2728, .width = 2 },
    .{ .start = 0x274C, .end = 0x274C, .width = 2 },
    .{ .start = 0x274E, .end = 0x274E, .width = 2 },
    .{ .start = 0x2753, .end = 0x2755, .width = 2 },
    .{ .start = 0x2757, .end = 0x2757, .width = 2 },
    .{ .start = 0x2795, .end = 0x2797, .width = 2 },
    .{ .start = 0x27B0, .end = 0x27B0, .width = 2 },
    .{ .start = 0x27BF, .end = 0x27BF, .width = 2 },
    .{ .start = 0x2B1B, .end = 0x2B1C, .width = 2 },
    .{ .start = 0x2B50, .end = 0x2B50, .width = 2 },
    .{ .start = 0x2B55, .end = 0x2B55, .width = 2 },
    .{ .start = 0x2E80, .end = 0x2E99, .width = 2 },
    .{ .start = 0x2E9B, .end = 0x2EF3, .width = 2 },
    .{ .start = 0x2F00, .end = 0x2FD5, .width = 2 },
    .{ .start = 0x2FF0, .end = 0x303E, .width = 2 },
    .{ .start = 0x3041, .end = 0x3096, .width = 2 },
    .{ .start = 0x3099, .end = 0x30FF, .width = 2 },
    .{ .start = 0x3105, .end = 0x312F, .width = 2 },
    .{ .start = 0x3131, .end = 0x318E, .width = 2 },
    .{ .start = 0x3190, .end = 0x31E5, .width = 2 },
    .{ .start = 0x31EF, .end = 0x321E, .width = 2 },
    .{ .start = 0x3220, .end = 0x3247, .width = 2 },
    .{ .start = 0x3250, .end = 0xA48C, .width = 2 },
    .{ .start = 0xA490, .end = 0xA4C6, .width = 2 },
    .{ .start = 0xA960, .end = 0xA97C, .width = 2 },
    .{ .start = 0xAC00, .end = 0xD7A3, .width = 2 },
    .{ .start = 0xF900, .end = 0xFA6D, .width = 2 },
    .{ .start = 0xFA70, .end = 0xFAD9, .width = 2 },
    .{ .start = 0xFE10, .end = 0xFE19, .width = 2 },
    .{ .start = 0xFE30, .end = 0xFE52, .width = 2 },
    .{ .start = 0xFE54, .end = 0xFE66, .width = 2 },
    .{ .start = 0xFE68, .end = 0xFE6B, .width = 2 },
    .{ .start = 0xFF01, .end = 0xFF60, .width = 2 },
    .{ .start = 0xFFE0, .end = 0xFFE6, .width = 2 },
    .{ .start = 0x16FE0, .end = 0x16FE4, .width = 2 },
    .{ .start = 0x16FF0, .end = 0x16FF6, .width = 2 },
    .{ .start = 0x17000, .end = 0x18CD5, .width = 2 },
    .{ .start = 0x18CFF, .end = 0x18D1E, .width = 2 },
    .{ .start = 0x18D80, .end = 0x18DF2, .width = 2 },
    .{ .start = 0x1AFF0, .end = 0x1AFF3, .width = 2 },
    .{ .start = 0x1AFF5, .end = 0x1AFFB, .width = 2 },
    .{ .start = 0x1AFFD, .end = 0x1AFFE, .width = 2 },
    .{ .start = 0x1B000, .end = 0x1B122, .width = 2 },
    .{ .start = 0x1B132, .end = 0x1B132, .width = 2 },
    .{ .start = 0x1B150, .end = 0x1B152, .width = 2 },
    .{ .start = 0x1B155, .end = 0x1B155, .width = 2 },
    .{ .start = 0x1B164, .end = 0x1B167, .width = 2 },
    .{ .start = 0x1B170, .end = 0x1B2FB, .width = 2 },
    .{ .start = 0x1D300, .end = 0x1D356, .width = 2 },
    .{ .start = 0x1D360, .end = 0x1D376, .width = 2 },
    .{ .start = 0x1F004, .end = 0x1F004, .width = 2 },
    .{ .start = 0x1F0CF, .end = 0x1F0CF, .width = 2 },
    .{ .start = 0x1F18E, .end = 0x1F18E, .width = 2 },
    .{ .start = 0x1F191, .end = 0x1F19A, .width = 2 },
    .{ .start = 0x1F200, .end = 0x1F202, .width = 2 },
    .{ .start = 0x1F210, .end = 0x1F23B, .width = 2 },
    .{ .start = 0x1F240, .end = 0x1F248, .width = 2 },
    .{ .start = 0x1F250, .end = 0x1F251, .width = 2 },
    .{ .start = 0x1F260, .end = 0x1F265, .width = 2 },
    .{ .start = 0x1F300, .end = 0x1F320, .width = 2 },
    .{ .start = 0x1F32D, .end = 0x1F335, .width = 2 },
    .{ .start = 0x1F337, .end = 0x1F37C, .width = 2 },
    .{ .start = 0x1F37E, .end = 0x1F393, .width = 2 },
    .{ .start = 0x1F3A0, .end = 0x1F3CA, .width = 2 },
    .{ .start = 0x1F3CF, .end = 0x1F3D3, .width = 2 },
    .{ .start = 0x1F3E0, .end = 0x1F3F0, .width = 2 },
    .{ .start = 0x1F3F4, .end = 0x1F3F4, .width = 2 },
    .{ .start = 0x1F3F8, .end = 0x1F43E, .width = 2 },
    .{ .start = 0x1F440, .end = 0x1F440, .width = 2 },
    .{ .start = 0x1F442, .end = 0x1F4FC, .width = 2 },
    .{ .start = 0x1F4FF, .end = 0x1F53D, .width = 2 },
    .{ .start = 0x1F54B, .end = 0x1F54E, .width = 2 },
    .{ .start = 0x1F550, .end = 0x1F567, .width = 2 },
    .{ .start = 0x1F57A, .end = 0x1F57A, .width = 2 },
    .{ .start = 0x1F595, .end = 0x1F596, .width = 2 },
    .{ .start = 0x1F5A4, .end = 0x1F5A4, .width = 2 },
    .{ .start = 0x1F5FB, .end = 0x1F64F, .width = 2 },
    .{ .start = 0x1F680, .end = 0x1F6C5, .width = 2 },
    .{ .start = 0x1F6CC, .end = 0x1F6CC, .width = 2 },
    .{ .start = 0x1F6D0, .end = 0x1F6D2, .width = 2 },
    .{ .start = 0x1F6D5, .end = 0x1F6D8, .width = 2 },
    .{ .start = 0x1F6DC, .end = 0x1F6DF, .width = 2 },
    .{ .start = 0x1F6EB, .end = 0x1F6EC, .width = 2 },
    .{ .start = 0x1F6F4, .end = 0x1F6FC, .width = 2 },
    .{ .start = 0x1F7E0, .end = 0x1F7EB, .width = 2 },
    .{ .start = 0x1F7F0, .end = 0x1F7F0, .width = 2 },
    .{ .start = 0x1F90C, .end = 0x1F93A, .width = 2 },
    .{ .start = 0x1F93C, .end = 0x1F945, .width = 2 },
    .{ .start = 0x1F947, .end = 0x1F9FF, .width = 2 },
    .{ .start = 0x1FA70, .end = 0x1FA7C, .width = 2 },
    .{ .start = 0x1FA80, .end = 0x1FA8A, .width = 2 },
    .{ .start = 0x1FA8E, .end = 0x1FAC6, .width = 2 },
    .{ .start = 0x1FAC8, .end = 0x1FAC8, .width = 2 },
    .{ .start = 0x1FACD, .end = 0x1FADC, .width = 2 },
    .{ .start = 0x1FADF, .end = 0x1FAEA, .width = 2 },
    .{ .start = 0x1FAEF, .end = 0x1FAF8, .width = 2 },
    .{ .start = 0x20000, .end = 0x2A6DF, .width = 2 },
    .{ .start = 0x2A700, .end = 0x2B81D, .width = 2 },
    .{ .start = 0x2B820, .end = 0x2CEAD, .width = 2 },
    .{ .start = 0x2CEB0, .end = 0x2EBE0, .width = 2 },
    .{ .start = 0x2EBF0, .end = 0x2EE5D, .width = 2 },
    .{ .start = 0x2F800, .end = 0x2FA1D, .width = 2 },
    .{ .start = 0x30000, .end = 0x3134A, .width = 2 },
    .{ .start = 0x31350, .end = 0x33479, .width = 2 },
};

// Codepoints with emoji presentation that modern terminals render as width 2
// even though their East-Asian-Width class is ambiguous or neutral.
const emoji_presentation_ranges = [_]WidthRange{
    .{ .start = 0x1F1E6, .end = 0x1F1FF, .width = 2 },
};

// ── String display width, ANSI skipping, and width-bounded truncation ──

/// Display width of the UTF-8 character at `text[pos .. pos + clen]`.
/// Invalid multibyte bytes fall back to width 1 so callers stay conservative.
pub fn codepointWidth(text: []const u8, pos: usize, clen: usize) u2 {
    if (clen == 0 or pos >= text.len) return 0;
    if (clen == 1 and text[pos] < 0x80) {
        return if (text[pos] < 0x20 or text[pos] == 0x7F) 0 else 1;
    }
    if (pos + clen > text.len) return 1;
    const cp = std.unicode.utf8Decode(text[pos .. pos + clen]) catch return 1;
    return charWidth(cp);
}

// Symbols that participate in emoji presentation, skin-tone, or ZWJ sequences.
fn isEmojiBase(cp: u21) bool {
    return cp == 0x00A9 or
        cp == 0x00AE or
        (cp >= 0x203C and cp <= 0x2049) or
        (cp >= 0x2122 and cp <= 0x21AA) or
        (cp >= 0x231A and cp <= 0x23FA) or
        cp == 0x24C2 or
        (cp >= 0x25AA and cp <= 0x25FE) or
        (cp >= 0x2600 and cp <= 0x27BF) or
        (cp >= 0x2934 and cp <= 0x2935) or
        (cp >= 0x2B05 and cp <= 0x2B55) or
        cp == 0x3030 or
        cp == 0x303D or
        (cp >= 0x3297 and cp <= 0x3299) or
        (cp >= 0x1F000 and cp <= 0x1FAFF);
}

fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

fn isSkinToneModifier(cp: u21) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF;
}

fn isKeycapBase(b: u8) bool {
    return (b >= '0' and b <= '9') or b == '#' or b == '*';
}

pub const Cluster = struct {
    byte_len: usize,
    width: u2,
};

/// Decode one display cluster (base char + combining marks, keycap, RI flag
/// pair, skin-tone modifier, VS15/VS16, or ZWJ emoji sequence) starting at `pos`.
pub fn nextCluster(text: []const u8, pos: usize) Cluster {
    if (pos >= text.len) return .{ .byte_len = 0, .width = 0 };
    const b0 = text[pos];
    if (b0 < 0x80) {
        if (b0 < 0x20 or b0 == 0x7F) return .{ .byte_len = 1, .width = 0 };
        var end = pos + 1;
        // Keycap sequence: [0-9#*] + optional U+FE0F + U+20E3
        if (isKeycapBase(b0) and end < text.len and text[end] >= 0x80) {
            var k = end;
            const klen1 = utf8CharLen(text, k);
            if (klen1 > 1) {
                const kcp1 = std.unicode.utf8Decode(text[k .. k + klen1]) catch 0;
                if (kcp1 == 0xFE0F) k += klen1;
            }
            if (k < text.len and text[k] >= 0x80) {
                const klen2 = utf8CharLen(text, k);
                if (klen2 > 1) {
                    const kcp2 = std.unicode.utf8Decode(text[k .. k + klen2]) catch 0;
                    if (kcp2 == 0x20E3) {
                        end = k + klen2;
                        while (end < text.len and text[end] >= 0x80) {
                            const mlen = utf8CharLen(text, end);
                            if (mlen == 1) break;
                            const mcp = std.unicode.utf8Decode(text[end .. end + mlen]) catch break;
                            if (charWidth(mcp) != 0) break;
                            end += mlen;
                        }
                        return .{ .byte_len = end - pos, .width = 2 };
                    }
                }
            }
        }
        while (end < text.len and text[end] >= 0x80) {
            const mlen = utf8CharLen(text, end);
            if (mlen == 1) break;
            const mcp = std.unicode.utf8Decode(text[end .. end + mlen]) catch break;
            if (charWidth(mcp) != 0) break;
            end += mlen;
        }
        return .{ .byte_len = end - pos, .width = 1 };
    }

    const clen = utf8CharLen(text, pos);
    const cp = std.unicode.utf8Decode(text[pos .. pos + clen]) catch return .{ .byte_len = 1, .width = 1 };
    var w = charWidth(cp);
    var end = pos + clen;
    if (w == 0) return .{ .byte_len = clen, .width = 0 };

    // Regional Indicator flag pair (e.g. 🇹🇭 -> width 2).
    if (isRegionalIndicator(cp) and end < text.len and text[end] >= 0x80) {
        const nlen = utf8CharLen(text, end);
        if (nlen > 1) {
            const ncp = std.unicode.utf8Decode(text[end .. end + nlen]) catch 0;
            if (isRegionalIndicator(ncp)) {
                return .{ .byte_len = (end + nlen) - pos, .width = 2 };
            }
        }
    }

    // Consume combining marks, VS15/VS16, skin-tone modifiers, tag chars, and ZWJ sequences.
    const emoji_base = isEmojiBase(cp);
    while (end < text.len and text[end] >= 0x80) {
        const nlen = utf8CharLen(text, end);
        if (nlen == 1) break;
        const ncp = std.unicode.utf8Decode(text[end .. end + nlen]) catch break;
        if (ncp == 0xFE0F) {
            if (w == 1 and emoji_base) w = 2;
            end += nlen;
        } else if (ncp == 0xFE0E) {
            end += nlen;
        } else if (isSkinToneModifier(ncp)) {
            if (!emoji_base) break;
            if (w == 1) w = 2;
            end += nlen;
        } else if (ncp == 0x200D) {
            if (!emoji_base) {
                // Non-emoji scripts (e.g. Indic/Thai): treat ZWJ as a zero-width
                // mark without merging the following base character.
                end += nlen;
                continue;
            }
            const after_zwj = end + nlen;
            if (after_zwj >= text.len or text[after_zwj] < 0x80) {
                end += nlen;
                break;
            }
            const alen = utf8CharLen(text, after_zwj);
            if (alen == 1) {
                end += nlen;
                break;
            }
            const acp = std.unicode.utf8Decode(text[after_zwj .. after_zwj + alen]) catch {
                end += nlen;
                break;
            };
            if (charWidth(acp) == 0 or !isEmojiBase(acp)) {
                end += nlen;
                break;
            }
            if (w == 1) w = 2;
            end = after_zwj + alen;
        } else if ((ncp >= 0xE0020 and ncp <= 0xE007F) or charWidth(ncp) == 0) {
            end += nlen;
        } else {
            break;
        }
    }

    return .{ .byte_len = end - pos, .width = w };
}

/// Total terminal column width of a plain UTF-8 string.
pub fn displayWidth(text: []const u8) usize {
    var i: usize = 0;
    var cols: usize = 0;
    while (i < text.len) {
        const cl = nextCluster(text, i);
        cols += cl.width;
        i += cl.byte_len;
    }
    return cols;
}

/// Advance past a terminal escape sequence starting at `start` (where
/// `text[start] == 0x1b`). Handles CSI, OSC (BEL or ST), DCS/SOS/PM/APC (ST),
/// charset/nF escapes (e.g. `ESC ( B`), and two-byte escapes.
pub fn skipEscape(text: []const u8, start: usize) usize {
    if (start + 1 >= text.len) return text.len;
    const second = text[start + 1];
    if (second == '[') {
        var i = start + 2;
        while (i < text.len) : (i += 1) {
            if (text[i] >= 0x40 and text[i] <= 0x7e) return i + 1;
        }
        return text.len;
    }
    if (second == ']') {
        var i = start + 2;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0x07) return i + 1;
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
        }
        return text.len;
    }
    if (second == 'P' or second == 'X' or second == '^' or second == '_') {
        var i = start + 2;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
        }
        return text.len;
    }
    if (second >= 0x20 and second <= 0x2f) {
        var i = start + 2;
        while (i < text.len and text[i] >= 0x20 and text[i] <= 0x2f) : (i += 1) {}
        if (i < text.len and text[i] >= 0x30 and text[i] <= 0x7e) return i + 1;
        return text.len;
    }
    return start + 2;
}

/// Total terminal column width of a UTF-8 string containing ANSI escapes.
pub fn visibleWidthAnsi(text: []const u8) usize {
    var i: usize = 0;
    var cols: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = skipEscape(text, i);
            continue;
        }
        const cl = nextCluster(text, i);
        cols += cl.width;
        i += cl.byte_len;
    }
    return cols;
}

pub const WidthPrefix = struct {
    byte_len: usize,
    cols: usize,
};

/// Longest UTF-8 prefix of `text` fitting within `max_cols` terminal columns
/// without splitting display clusters or emitting orphan leading zero-width marks.
pub fn truncatePrefix(text: []const u8, max_cols: usize) WidthPrefix {
    if (max_cols == 0) return .{ .byte_len = 0, .cols = 0 };
    var i: usize = 0;
    var fit_len: usize = 0;
    var cols: usize = 0;
    while (i < text.len) {
        const cl = nextCluster(text, i);
        if (cl.width > 0 and cols + cl.width > max_cols) break;
        cols += cl.width;
        i += cl.byte_len;
        if (cols > 0) fit_len = i;
    }
    return .{ .byte_len = fit_len, .cols = cols };
}

/// Longest ANSI-bearing UTF-8 prefix of `text` fitting within `max_cols`
/// visible terminal columns without splitting escapes, clusters, or trailing
/// cursor-moving CSI sequences past the cut point.
pub fn truncateAnsiPrefix(text: []const u8, max_cols: usize) WidthPrefix {
    if (max_cols == 0) return .{ .byte_len = 0, .cols = 0 };
    var i: usize = 0;
    var fit_len: usize = 0;
    var cols: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const next = skipEscape(text, i);
            if (cols > 0 and fit_len == i and i + 1 < text.len) {
                const is_osc = text[i + 1] == ']';
                const is_sgr = text[i + 1] == '[' and next > i + 2 and text[next - 1] == 'm';
                if (is_osc or is_sgr) fit_len = next;
            }
            i = next;
            continue;
        }
        const cl = nextCluster(text, i);
        if (cl.width > 0 and cols + cl.width > max_cols) break;
        cols += cl.width;
        i += cl.byte_len;
        if (cols > 0) fit_len = i;
    }
    return .{ .byte_len = fit_len, .cols = cols };
}

// ── Tests ──

test "utf8 boundary helpers handle valid and malformed sequences" {
    const sample = "aéก🦀";
    try std.testing.expectEqual(@as(usize, 1), utf8CharLen(sample, 0));
    try std.testing.expectEqual(@as(usize, 2), utf8CharLen(sample, 1));
    try std.testing.expectEqual(@as(usize, 3), utf8CharLen(sample, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8CharLen(sample, 6));
    try std.testing.expectEqual(@as(usize, 0), utf8CharLen(sample, sample.len));

    try std.testing.expectEqual(@as(usize, 1), utf8NextChar(sample, 0));
    try std.testing.expectEqual(@as(usize, 3), utf8NextChar(sample, 1));
    try std.testing.expectEqual(@as(usize, 6), utf8NextChar(sample, 3));
    try std.testing.expectEqual(@as(usize, 10), utf8NextChar(sample, 6));
    try std.testing.expectEqual(@as(usize, 10), utf8NextChar(sample, 10));

    try std.testing.expectEqual(@as(usize, 6), utf8PrevChar(sample, 10));
    try std.testing.expectEqual(@as(usize, 3), utf8PrevChar(sample, 6));
    try std.testing.expectEqual(@as(usize, 1), utf8PrevChar(sample, 3));
    try std.testing.expectEqual(@as(usize, 0), utf8PrevChar(sample, 1));
    try std.testing.expectEqual(@as(usize, 0), utf8PrevChar(sample, 0));

    try std.testing.expectEqual(@as(usize, 1), utf8FloorBoundary(sample, 2));
    try std.testing.expectEqual(@as(usize, 3), utf8FloorBoundary(sample, 4));
    try std.testing.expectEqual(@as(usize, 3), utf8FloorBoundary(sample, 5));
    try std.testing.expectEqual(@as(usize, 6), utf8FloorBoundary(sample, 9));
    try std.testing.expectEqual(@as(usize, 4), utf8CodepointCount(sample));

    // Malformed / truncated / overlong / surrogate / out-of-range inputs advance by 1 byte.
    const bad = "\x80\xFF\xE0a\xE0\xB8";
    try std.testing.expectEqual(@as(usize, 1), utf8CharLen(bad, 0));
    try std.testing.expectEqual(@as(usize, 1), utf8CharLen(bad, 1));
    try std.testing.expectEqual(@as(usize, 1), utf8CharLen(bad, 2));
    try std.testing.expectEqual(@as(usize, 1), utf8CharLen(bad, 4));
    try std.testing.expectEqual(@as(usize, 6), utf8CodepointCount(bad));
    try std.testing.expectEqual(@as(usize, 0), utf8PrevChar("\x80\x80", 1));
    try std.testing.expectEqual(@as(usize, 1), utf8PrevChar("\x80\x80", 2));

    // Strict RFC 3629 rejection: overlong, surrogate, >U+10FFFF.
    try std.testing.expectEqual(@as(usize, 1), utf8CharLen("\xC0\x80", 0));
    try std.testing.expectEqual(@as(usize, 1), utf8CharLen("\xED\xA0\x80", 0));
    try std.testing.expectEqual(@as(usize, 1), utf8CharLen("\xF4\x90\x80\x80", 0));
    try std.testing.expectEqual(@as(usize, 1), utf8FloorBoundary("a\xE0\xB8", 2));
}

test "charWidth: ASCII, controls, and NBSP" {
    try std.testing.expectEqual(@as(u2, 1), charWidth('A'));
    try std.testing.expectEqual(@as(u2, 1), charWidth(' '));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x00));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x1F));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x7F));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x9F));
    try std.testing.expectEqual(@as(u2, 1), charWidth(0xA0));
    try std.testing.expectEqual(@as(u2, 1), charWidth(0xA1));
}

test "charWidth: combining marks, CJK, fullwidth, emoji, and Hangul Jamo" {
    // Combining marks (including previously missing BMP/suppl ranges and Hangul Jamo Extended-B)
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x0300));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x0301));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x0897));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x0E31));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x0E34));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x0E48));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x200D));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x302A));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x302D));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x3099));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x309A));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0xD7B0));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0xFE0F));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x11F00));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x13440));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x1CF00));
    try std.testing.expectEqual(@as(u2, 1), charWidth(0x0E01));
    try std.testing.expectEqual(@as(u2, 1), charWidth(0x0E33));

    // Wide CJK, fullwidth, emoji, and regional indicators
    try std.testing.expectEqual(@as(u2, 2), charWidth(0x4E00));
    try std.testing.expectEqual(@as(u2, 2), charWidth(0x4E2D));
    try std.testing.expectEqual(@as(u2, 2), charWidth(0xFF01));
    try std.testing.expectEqual(@as(u2, 2), charWidth(0x1F600));
    try std.testing.expectEqual(@as(u2, 2), charWidth(0x2705));
    try std.testing.expectEqual(@as(u2, 2), charWidth(0x2B50));
    try std.testing.expectEqual(@as(u2, 2), charWidth(0x1F1E6));

    // Narrow dingbats / ornaments
    try std.testing.expectEqual(@as(u2, 1), charWidth(0x276E));
    try std.testing.expectEqual(@as(u2, 1), charWidth(0x276F));
    try std.testing.expectEqual(@as(u2, 1), charWidth(0x2713));

    // Hangul Jamo
    try std.testing.expectEqual(@as(u2, 2), charWidth(0x1100));
    try std.testing.expectEqual(@as(u2, 2), charWidth(0x115F));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x1160));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x11FF));
}

test "charWidth: sorted tables invariant" {
    for (zero_width_ranges[1..], 0..) |r, i| {
        try std.testing.expect(zero_width_ranges[i].end < r.start);
    }
    for (wide_ranges[1..], 0..) |r, i| {
        try std.testing.expect(wide_ranges[i].end < r.start);
    }
    for (emoji_presentation_ranges[1..], 0..) |r, i| {
        try std.testing.expect(emoji_presentation_ranges[i].end < r.start);
    }
}

test "charWidth: 2-level BMP table matches reference ranges across all Unicode scalars" {
    var cp: u32 = 0;
    while (cp <= 0x10FFFF) : (cp += 1) {
        const ucp: u21 = @intCast(cp);
        const expected: u2 = blk: {
            if (ucp < 0x0300) {
                if (ucp < 0x20 or (ucp >= 0x7F and ucp <= 0x9F)) break :blk 0;
                break :blk 1;
            }
            if (searchTable(ucp, &zero_width_ranges)) break :blk 0;
            if (searchTable(ucp, &wide_ranges)) break :blk 2;
            if (searchTable(ucp, &emoji_presentation_ranges)) break :blk 2;
            break :blk 1;
        };
        try std.testing.expectEqual(expected, charWidth(ucp));
    }
}

test "displayWidth, visibleWidthAnsi, and truncation helpers" {
    // "กี้" = ก(1) + ี(0) + ้(0) = 1 col; "กี้x" = 2 cols.
    try std.testing.expectEqual(@as(usize, 1), displayWidth("กี้"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("กี้x"));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("中文"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("🦀"));
    try std.testing.expectEqual(@as(usize, 5), visibleWidthAnsi("\x1b[32mไทย❯ \x1b[0m"));
    try std.testing.expectEqual(@as(usize, 4), visibleWidthAnsi("\x1b]8;;https://example.com\x07中a\x1b]8;;\x07b"));

    // Wide character must not be emitted when only 1 column remains.
    const t_wide = truncatePrefix("a中b", 2);
    try std.testing.expectEqualStrings("a", "a中b"[0..t_wide.byte_len]);
    try std.testing.expectEqual(@as(usize, 1), t_wide.cols);

    // Trailing combining marks remain attached to the last emitted base glyph.
    const t_comb = truncatePrefix("กี้ข", 1);
    try std.testing.expectEqualStrings("กี้", "กี้ข"[0..t_comb.byte_len]);
    try std.testing.expectEqual(@as(usize, 1), t_comb.cols);

    // Leading SGR escape is preserved without consuming visible width.
    const t_ansi = truncateAnsiPrefix("\x1b[32mกขค", 2);
    try std.testing.expectEqualStrings("\x1b[32mกข", "\x1b[32mกขค"[0..t_ansi.byte_len]);
    try std.testing.expectEqual(@as(usize, 2), t_ansi.cols);

    // Trailing SGR reset is kept; cursor-moving CSI past cut point is excluded.
    const t_sgr = truncateAnsiPrefix("\x1b[32mก\x1b[0m\x1b[2Cข", 1);
    try std.testing.expectEqualStrings("\x1b[32mก\x1b[0m", "\x1b[32mก\x1b[0m\x1b[2Cข"[0..t_sgr.byte_len]);
    try std.testing.expectEqual(@as(usize, 1), t_sgr.cols);

    // skipEscape handles charset designations and DCS/APC/PM/SOS ST-terminated strings.
    try std.testing.expectEqual(@as(usize, 3), skipEscape("\x1b(Bhi", 0));
    try std.testing.expectEqual(@as(usize, 3), skipEscape("\x1b)0hi", 0));
    try std.testing.expectEqual(@as(usize, 11), skipEscape("\x1bPpayload\x1b\\x", 0));
    try std.testing.expectEqual(@as(usize, 11), skipEscape("\x1b_payload\x1b\\x", 0));
    try std.testing.expectEqual(@as(usize, 2), visibleWidthAnsi("\x1b(Bhi\x1bPignored\x1b\\"));

    // Emoji clusters: skin tone, ZWJ, flags, VS16, keycaps, Thai combining cluster.
    try std.testing.expectEqual(@as(usize, 2), displayWidth("👍🏽"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("👨‍👩‍👧"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("🇹🇭"));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("🇹🇭🇺🇸"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("🏳️‍🌈"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("❤️"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("☀️"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("1️⃣"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("☝🏽"));
    try std.testing.expectEqual(@as(usize, 1), displayWidth("กี้"));

    // Hangul tone marks U+302E/U+302F are zero-width combining marks.
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x302E));
    try std.testing.expectEqual(@as(u2, 0), charWidth(0x302F));

    // ZWJ and skin-tone modifiers join only emoji bases, not Thai/Indic letters.
    try std.testing.expectEqual(@as(usize, 2), displayWidth("ก\u{200d}ข"));
    try std.testing.expectEqual(@as(usize, 3), displayWidth("ก🏽"));
    try std.testing.expectEqual(@as(usize, 3), displayWidth("👍\u{200d}ก"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("🏴‍☠️"));

    // truncatePrefix keeps emoji/combining clusters intact and drops orphan leading marks.
    try std.testing.expectEqual(@as(usize, 0), truncatePrefix("👍🏽", 1).byte_len);
    try std.testing.expectEqual(@as(usize, 0), truncatePrefix("🇹🇭", 1).byte_len);
    try std.testing.expectEqual(@as(usize, 0), truncatePrefix("❤️", 1).byte_len);
    try std.testing.expectEqual(@as(usize, 0), truncatePrefix("\u{0301}中", 1).byte_len);
}
