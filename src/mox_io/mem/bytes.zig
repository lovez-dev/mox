//! Byte utilities without allocator or runtime dependencies.

pub fn equal(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) {
        return false;
    }
    for (left, right) |a, b| {
        if (a != b) {
            return false;
        }
    }
    return true;
}
