const std = @import("std");

pub const Hasher = std.hash.XxHash3;
pub const Value = [8]u8;

pub fn encode(value: u64) Value {
    var bytes: Value = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    return bytes;
}

pub fn hash(bytes: []const u8) Value {
    return encode(Hasher.hash(0, bytes));
}
