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
const Translation = struct { text: String, path: String };
const Table = std.StringArrayHashMapUnmanaged(Translation);
const defaultInput = "raw-assets/i18n";

/// 同一语言的文件合并为一张表，路径相对于 input，键不能重复。
pub const Item = struct { name: String, paths: []const String };

pub const Config = struct {
    input: String = defaultInput,
    /// 系统语言未匹配时使用第一项。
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
    const items = std.zon.fmt(options.items, .{ .whitespace = false });
    run.addArgs(&.{ options.input, options.output, b.fmt("{f}", .{items}) });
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
    if (args.len != 4) return error.InvalidArguments;
    const output = args[2];
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const items = std.zon.parse.fromSlice([]const Item, .{
        .gpa = gpa,
        .arena = gpa,
        .source = args[3],
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) diagnostics.log("i18n.items");
        return err;
    };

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
        if (item.paths.len == 0) {
            std.log.err("{s}: no translation files", .{item.name});
            return error.MissingTranslationFile;
        }
        var table: Table = .empty;
        for (item.paths) |relative| {
            if (!core.validPath(relative)) return error.InvalidI18nPath;
            const path = try std.fs.path.join(gpa, &.{ config.input, relative });
            try readTranslations(io, gpa, path, &table);
        }
        tables[i] = table;
        for (table.keys()) |key| try keys.put(gpa, key, {});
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
            const translation = table.get(name) orelse {
                std.log.err("{s}: missing key {s}", .{ item.name, name });
                missing = true;
                continue;
            };
            value.* = translation.text;
        }
        language.* = .{ .name = item.name, .texts = texts };
    }
    if (missing) return error.MissingTranslation;

    // 按键收集各语言使用的占位符，允许改变顺序或重复使用。
    var fields: Keys = .empty;
    for (names) |name| {
        fields.clearRetainingCapacity();
        for (tables) |table| try addFields(gpa, &fields, name, table.get(name).?);
        for (fields.keys()) |field| {
            for (config.items, tables) |item, table| {
                const translation = table.get(name).?;
                if (std.mem.find(u8, translation.text, field) != null) continue;
                const args = .{ item.name, translation.path, name, field };
                std.log.err("{s} ({s}): {s}: missing placeholder {s}", args);
                missing = true;
            }
        }
    }
    if (missing) return error.MissingPlaceholder;
    try out.value(.{ .names = names, .languages = languages }, .{});
}

fn addFields(gpa: Allocator, set: *Keys, key: String, value: Translation) !void {
    var rest = value.text;
    while (std.mem.findAny(u8, rest, "{}")) |start| {
        const tail = rest[start + 1 ..];
        const end = std.mem.findAny(u8, tail, "{}") orelse tail.len;
        if (rest[start] != '{' or end == 0 or end == tail.len or tail[end] != '}') {
            const args = .{ value.path, key, rest[start..] };
            std.log.err("{s}: {s}: invalid placeholder: {s}", args);
            return error.InvalidPlaceholder;
        }
        try set.put(gpa, rest[start .. start + end + 2], {});
        rest = tail[end + 1 ..];
    }
}

fn insert(gpa: Allocator, table: *Table, key: String, value: Translation) !void {
    if (key.len == 0 or std.mem.indexOfScalar(u8, key, 0) != null) {
        std.log.err("{s}: invalid translation key", .{value.path});
        return error.InvalidTranslationName;
    }
    const slot = try table.getOrPut(gpa, key);
    if (slot.found_existing) {
        const args = .{ value.path, key, slot.value_ptr.path };
        std.log.err("{s}: duplicate key {s}, first defined in {s}", args);
        return error.DuplicateTranslationName;
    }
    slot.value_ptr.* = value;
}

fn readTranslations(io: std.Io, gpa: Allocator, path: String, table: *Table) !void {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".zon")) {
        const Entry = struct { key: String, value: String };
        const entries = try core.readZon([]const Entry, io, gpa, path, false);
        for (entries) |entry| {
            try insert(gpa, table, entry.key, .{ .text = entry.value, .path = path });
        }
        return;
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
        try insert(gpa, table, name, .{ .text = text.string, .path = path });
    }
}
