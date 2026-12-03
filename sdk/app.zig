const std = @import("std");

// Android、iOS 和 macOS 组包共用的应用信息。
pub const Info = struct {
    id: []const u8,
    label: []const u8,
    versionCode: u32,
    versionName: []const u8,
    icon: ?std.Build.LazyPath, // 已转换为目标平台的图标格式。
};

// 转义写入 Manifest 或 Info.plist 的字符串。
pub fn xmlText(b: *std.Build, value: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (value) |char| {
        switch (char) {
            '&' => try result.appendSlice(b.allocator, "&amp;"),
            '<' => try result.appendSlice(b.allocator, "&lt;"),
            '>' => try result.appendSlice(b.allocator, "&gt;"),
            '"' => try result.appendSlice(b.allocator, "&quot;"),
            '\'' => try result.appendSlice(b.allocator, "&apos;"),
            else => try result.append(b.allocator, char),
        }
    }
    return result.toOwnedSlice(b.allocator);
}
