//! 按键名排序生成翻译表。JSON 使用对象，ZON 使用 key、value 结构体数组。
const std = @import("std");
const core = @import("core.zig");
const json = std.json;
const Build = std.Build;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Serializer = std.zon.Serializer;
const String = []const u8;
const Keys = std.StringArrayHashMapUnmanaged(void);
const Table = std.StringArrayHashMapUnmanaged(String);
const defaultInput = "raw-assets/i18n";

pub const Item = struct { name: String, path: String };

pub const Config = struct {
    input: String = defaultInput,
    /// 系统语言未匹配时使用第一项，path 相对于 input。
    items: []const Item,
};

pub const Options = struct {
    input: String = defaultInput,
    items: []const Item,
    output: String = "assets/i18n.zon",
    name: ?String = "i18n",
};

pub fn addStep(b: *Build, dep: *Build.Dependency, options: Options) *Build.Step {
    const tool = b.addExecutable(.{
        .name = "zhuyu-i18n",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("tools/i18n.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const run = b.addRunArtifact(tool);
    run.setCwd(b.path("."));
    run.addArgs(&.{ options.input, options.output });
    for (options.items) |item| run.addArgs(&.{ item.name, item.path });
    run.has_side_effects = true;
    if (options.name) |name| {
        b.step(name, "Generate translation table").dependOn(&run.step);
    }
    return &run.step;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 3 or args.len % 2 == 0) return error.InvalidArguments;
    const output = args[2];
    const items = try gpa.alloc(Item, (args.len - 3) / 2);
    for (items, 0..) |*item, i| {
        const pair = args[3 + i * 2 ..][0..2];
        item.* = .{ .name = pair[0], .path = pair[1] };
    }

    const cwd = Dir.cwd();
    if (std.fs.path.dirname(output)) |dir| try cwd.createDirPath(io, dir);
    var file = try cwd.createFileAtomic(io, output, .{ .replace = true });
    defer file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    var serializer = Serializer{ .writer = &writer.interface };
    const config: Config = .{ .input = args[1], .items = items };
    try convert(io, gpa, config, &serializer);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    try file.replace(io);
}

/// 使用调用方的 arena，所有语言必须提供相同的键，顺序不限。
pub fn convert(io: std.Io, gpa: Allocator, config: Config, out: *Serializer) !void {
    const Language = struct { name: String, texts: []const String };
    const tables = try gpa.alloc(Table, config.items.len);
    const languages = try gpa.alloc(Language, config.items.len);
    if (config.items.len == 0) return error.MissingLanguage;
    var keys: Keys = .empty;
    for (config.items, 0..) |item, i| {
        if (item.name.len == 0 or std.mem.indexOfScalar(u8, item.name, 0) != null)
            return error.InvalidLanguageName;
        for (config.items[0..i]) |previous| {
            if (std.mem.eql(u8, item.name, previous.name)) {
                std.log.err("duplicate language: {s}", .{item.name});
                return error.DuplicateLanguage;
            }
        }
        if (!core.validPath(item.path)) return error.InvalidI18nPath;
        const path = try std.fs.path.join(gpa, &.{ config.input, item.path });
        tables[i] = try readTranslations(io, gpa, path);
        for (tables[i].keys()) |key| {
            if (key.len == 0 or std.mem.indexOfScalar(u8, key, 0) != null) {
                std.log.err("{s}: invalid translation key", .{path});
                return error.InvalidTranslationName;
            }
            try keys.put(gpa, key, {});
        }
    }
    const names = try gpa.dupe(String, keys.keys());
    std.mem.sort(String, names, {}, struct {
        fn lessThan(_: void, a: String, b: String) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var missing = false;
    for (config.items, tables, languages) |item, table, *language| {
        const texts = try gpa.alloc(String, names.len);
        for (names, texts) |name, *value| {
            const text = table.get(name) orelse {
                const args = .{ item.name, item.path, name };
                std.log.err("{s} ({s}): missing key {s}", args);
                missing = true;
                continue;
            };
            value.* = text;
        }
        language.* = .{ .name = item.name, .texts = texts };
    }
    if (missing) return error.MissingTranslation;

    // 按键收集各语言使用的占位符，允许改变顺序或重复使用。
    var fields: Keys = .empty;
    for (names, 0..) |name, i| {
        fields.clearRetainingCapacity();
        for (config.items, languages) |item, language| {
            const text = language.texts[i];
            try addFields(gpa, &fields, item, name, text);
        }
        for (fields.keys()) |field| {
            for (config.items, languages) |item, language| {
                if (std.mem.find(u8, language.texts[i], field) != null) continue;
                const args = .{ item.name, item.path, name, field };
                std.log.err("{s} ({s}): {s}: missing placeholder {s}", args);
                missing = true;
            }
        }
    }
    if (missing) return error.MissingPlaceholder;
    try out.value(.{ .names = names, .languages = languages }, .{});
}

fn addFields(gpa: Allocator, set: *Keys, item: Item, key: String, text: String) !void {
    var rest = text;
    while (std.mem.findAny(u8, rest, "{}")) |start| {
        const tail = rest[start + 1 ..];
        const end = std.mem.findAny(u8, tail, "{}") orelse tail.len;
        if (rest[start] != '{' or end == 0 or end == tail.len or tail[end] != '}') {
            const args = .{ item.name, item.path, key, rest[start..] };
            std.log.err("{s} ({s}): {s}: invalid placeholder: {s}", args);
            return error.InvalidPlaceholder;
        }
        try set.put(gpa, rest[start .. start + end + 2], {});
        rest = tail[end + 1 ..];
    }
}

fn readTranslations(io: std.Io, gpa: Allocator, path: String) !Table {
    const ext = std.fs.path.extension(path);
    var table: Table = .empty;
    if (std.ascii.eqlIgnoreCase(ext, ".zon")) {
        const Entry = struct { key: String, value: String };
        const entries = try core.readZon([]const Entry, io, gpa, path, false);
        for (entries) |entry| {
            const slot = try table.getOrPut(gpa, entry.key);
            if (slot.found_existing) {
                std.log.err("{s}: duplicate key {s}", .{ path, entry.key });
                return error.DuplicateTranslationName;
            }
            slot.value_ptr.* = entry.value;
        }
        return table;
    }
    if (!std.ascii.eqlIgnoreCase(ext, ".json")) {
        std.log.err("{s}: expected .json or .zon", .{path});
        return error.InvalidTranslationFormat;
    }

    const source = try Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    const value = json.parseFromSliceLeaky(json.Value, gpa, source, .{}) catch |err| {
        std.log.err("{s}: {s}", .{ path, @errorName(err) });
        return err;
    };
    if (value != .object) return error.ExpectedTranslationObject;
    for (value.object.keys(), value.object.values()) |name, text| {
        if (text != .string) {
            std.log.err("{s}: translation must be a string: {s}", .{ path, name });
            return error.ExpectedTranslationString;
        }
        try table.put(gpa, name, text.string);
    }
    return table;
}
