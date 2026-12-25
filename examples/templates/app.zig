//! Bounded in-memory bookmark storage for the template example.

const std = @import("std");
const mox = @import("mox");
const models = @import("view_models");

pub const capacity = 64;
const field_capacity = 256;

const Stored = struct {
    title: [field_capacity]u8 = undefined,
    title_len: usize,
    url: [field_capacity]u8 = undefined,
    url_len: usize,
};

pub const App = struct {
    items: [capacity]Stored = undefined,
    len: usize = 0,
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(self: *App) void {
        while (self.locked.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn unlock(self: *App) void {
        self.locked.store(false, .release);
    }

    pub fn add(self: *App, title: []const u8, url: []const u8) !void {
        const clean_title = std.mem.trim(u8, title, " \t\r\n");
        if (clean_title.len == 0 or clean_title.len > field_capacity or
            !std.unicode.utf8ValidateSlice(clean_title))
        {
            return error.InvalidTitle;
        }
        for (clean_title) |byte| {
            if (byte < 0x20 or byte == 0x7f) return error.InvalidTitle;
        }
        if (url.len == 0 or url.len > field_capacity) return error.InvalidUrl;
        if (!std.ascii.startsWithIgnoreCase(url, "http://") and
            !std.ascii.startsWithIgnoreCase(url, "https://"))
        {
            return error.InvalidUrl;
        }
        _ = mox.template.Url.init(url) catch return error.InvalidUrl;

        self.lock();
        defer self.unlock();
        if (self.len == capacity) return error.CapacityReached;

        const item = &self.items[self.len];
        item.title_len = clean_title.len;
        item.url_len = url.len;
        @memcpy(item.title[0..clean_title.len], clean_title);
        @memcpy(item.url[0..url.len], url);
        self.len += 1;
    }

    /// Entries are append-only. Once published, their bytes stay valid at the same
    /// address until the server stops, so the renderer need not hold the lock.
    pub fn snapshot(self: *App, output: *[capacity]models.Item) []const models.Item {
        self.lock();
        const count = self.len;
        self.unlock();

        for (self.items[0..count], 0..) |*item, index| {
            output[index] = .{
                .title = item.title[0..item.title_len],
                .url = .{ .bytes = item.url[0..item.url_len] },
            };
        }
        return output[0..count];
    }
};

test "saved bookmarks survive request cleanup and subsequent appends" {
    var app: App = .{};
    var title = "  First bookmark  ".*;
    var url = "https://example.com".*;
    try app.add(&title, &url);
    @memset(&title, 'x');
    @memset(&url, 'y');

    var output: [capacity]models.Item = undefined;
    const items = app.snapshot(&output);
    try app.add("Second", "http://example.com");
    try std.testing.expectEqual(1, items.len);
    try std.testing.expectEqualStrings("First bookmark", items[0].title);
    try std.testing.expectEqualStrings("https://example.com", items[0].url.bytes);
}

test "invalid titles and non-web links do not consume slots" {
    var app: App = .{};
    const oversized: [field_capacity + 1]u8 = @splat('x');
    for ([_][]const u8{ "  ", "a\nb", "\xff", &oversized }) |title| {
        try std.testing.expectError(error.InvalidTitle, app.add(title, "https://example.com"));
    }
    const long_url = "https://x/" ++ oversized;
    for ([_][]const u8{ "/path", "javascript:alert(1)", "https://", long_url }) |url| {
        try std.testing.expectError(error.InvalidUrl, app.add("Example", url));
    }
    var output: [capacity]models.Item = undefined;
    try std.testing.expectEqual(0, app.snapshot(&output).len);
}
