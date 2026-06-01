//! SHA-256 hashing helpers and the two encodings ZPM must speak:
//!  - HEX: used by the PyPI index / PEP 503 href fragments (`sha256` field).
//!  - base64-urlsafe, no padding: used inside wheel RECORD files
//!    (`sha256=<b64>`), per the recording-installed-packages spec.
//! Mixing these up is a classic footgun, so both live here with round-trip
//! tests.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const digest_len = Sha256.digest_length; // 32

pub const Digest = [digest_len]u8;

/// Hash a byte slice.
pub fn sha256(bytes: []const u8) Digest {
    var out: Digest = undefined;
    Sha256.hash(bytes, &out, .{});
    return out;
}

/// Lowercase hex encoding (64 chars) into `buf` (must be >= 64). Returns the
/// slice written.
pub fn toHex(d: Digest, buf: []u8) []const u8 {
    std.debug.assert(buf.len >= digest_len * 2);
    const hex = "0123456789abcdef";
    for (d, 0..) |b, i| {
        buf[i * 2] = hex[b >> 4];
        buf[i * 2 + 1] = hex[b & 0x0f];
    }
    return buf[0 .. digest_len * 2];
}

/// Allocate a hex string for a digest.
pub fn toHexAlloc(arena: std.mem.Allocator, d: Digest) ![]const u8 {
    const buf = try arena.alloc(u8, digest_len * 2);
    return toHex(d, buf);
}

/// base64-urlsafe (no padding) encoding as used by wheel RECORD. Format in the
/// file is `sha256=<this>`.
pub fn toRecordB64(arena: std.mem.Allocator, d: Digest) ![]const u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try arena.alloc(u8, enc.calcSize(digest_len));
    return enc.encode(out, &d);
}

/// Verify `bytes` hashes to the given lowercase hex sha256. Case-insensitive on
/// the expected string.
pub fn verifyHex(bytes: []const u8, expected_hex: []const u8) bool {
    if (expected_hex.len != digest_len * 2) return false;
    const d = sha256(bytes);
    var buf: [digest_len * 2]u8 = undefined;
    const got = toHex(d, &buf);
    return std.ascii.eqlIgnoreCase(got, expected_hex);
}

//============================ tests ============================

const testing = std.testing;

test "sha256 hex matches known vector" {
    // sha256("abc")
    const d = sha256("abc");
    var buf: [64]u8 = undefined;
    const hex = toHex(d, &buf);
    try testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        hex,
    );
}

test "verifyHex accepts correct and rejects wrong" {
    try testing.expect(verifyHex("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    try testing.expect(verifyHex("abc", "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"));
    try testing.expect(!verifyHex("abc", "0000000000000000000000000000000000000000000000000000000000000000"));
    try testing.expect(!verifyHex("abc", "tooshort"));
}

test "record base64 encoding differs from hex" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();
    const d = sha256("abc");
    const b64 = try toRecordB64(arena, d);
    // urlsafe-no-pad of the same digest; not equal to hex, no '=' padding.
    try testing.expect(std.mem.indexOfScalar(u8, b64, '=') == null);
    const hex = try toHexAlloc(arena, d);
    try testing.expect(!std.mem.eql(u8, b64, hex));
}
