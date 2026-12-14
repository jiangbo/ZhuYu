const std = @import("std");
const core = @import("core.zig");

const Build = std.Build;
const Writer = std.Io.Writer;
pub const Format = enum { windows, android, macos, ios };
pub const defaultBackground = "#FFEEBB";

pub fn parseBackground(value: []const u8) ![3]u8 {
    if (value.len != 7 or value[0] != '#') return error.InvalidIconBackground;
    var rgb: [3]u8 = undefined;
    _ = std.fmt.hexToBytes(&rgb, value[1..]) catch return error.InvalidIconBackground;
    return rgb;
}

pub const MacosIconSize = enum(u32) {
    px128 = 128,
    px256 = 256,
    px512 = 512,
    px1024 = 1024,
};

const macosSizes = sizes: {
    const tags = std.meta.tags(MacosIconSize);
    var values: [tags.len]u32 = undefined;
    for (tags, &values) |tag, *value| value.* = @backingInt(tag);
    break :sizes values;
};

pub const Options = struct {
    input: Build.LazyPath,
    output: []const u8,
    name: ?[]const u8 = "icon", // null 时不注册独立命令。
};

pub fn addStep(b: *Build, dep: *Build.Dependency, options: Options) *Build.Step {
    std.debug.assert(!std.fs.path.isAbsolute(options.output));
    std.debug.assert(std.ascii.endsWithIgnoreCase(options.output, ".ico"));
    const ico = convert(b, dep, options.input, .{ .format = .windows });
    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(ico, options.output);
    if (options.name) |name| {
        b.step(name, "Generate an ICO from a PNG").dependOn(&update.step);
    }
    return &update.step;
}

pub fn convert(
    b: *Build,
    dep: *Build.Dependency,
    png: Build.LazyPath,
    options: struct {
        format: Format,
        indexed: bool = false,
        macosMax: MacosIconSize = .px1024,
        androidInset: bool = false,
        background: []const u8 = defaultBackground,
    },
) Build.LazyPath {
    const format = options.format;
    const tool = b.addExecutable(.{
        .name = "zhuyu-icon",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("tools/icon.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    tool.root_module.addImport("zhu", dep.module("zhu_tool"));
    const run = b.addRunArtifact(tool);
    run.addArg(@tagName(format));
    run.addFileArg(png);
    switch (format) {
        .windows => {},
        .android => if (options.androidInset) run.addArg("--inset"),
        .macos => run.addArg(@tagName(options.macosMax)),
        .ios => run.addArg(options.background),
    }
    // Windows ICO 中的 PNG 必须使用 32 位 RGBA。
    if (options.indexed and format != .windows) run.addArg("--indexed");
    return run.addOutputFileArg(switch (format) {
        .windows => "icon.ico",
        .macos => "icon.icns",
        .android, .ios => "icon.png",
    });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    std.debug.assert(args.len >= 4);
    const format = std.meta.stringToEnum(Format, args[1]).?;
    var flags = args[3 .. args.len - 1];
    var androidInset = false;
    var background: ?[3]u8 = null;
    const sizes: []const u32 = switch (format) {
        .windows => &.{ 16, 32, 48, 256 },
        .macos => sizes: {
            std.debug.assert(flags.len != 0);
            const max = std.meta.stringToEnum(MacosIconSize, flags[0]).?;
            const last = std.mem.indexOfScalar(u32, &macosSizes, @backingInt(max)).?;
            flags = flags[1..];
            break :sizes macosSizes[0 .. last + 1];
        },
        .android => sizes: {
            androidInset = flags.len != 0 and std.mem.eql(u8, flags[0], "--inset");
            if (androidInset) flags = flags[1..];
            break :sizes &.{432};
        },
        .ios => sizes: {
            std.debug.assert(flags.len != 0);
            background = parseBackground(flags[0]) catch |err| {
                std.log.err("invalid icon background {s}, expected #RRGGBB", .{
                    flags[0],
                });
                return err;
            };
            flags = flags[1..];
            break :sizes &.{180};
        },
    };
    const indexed = flags.len != 0;
    std.debug.assert(!indexed or (format != .windows and flags.len == 1 and
        std.mem.eql(u8, flags[0], "--indexed")));
    const outputPath = args[args.len - 1];
    const directory = std.fs.path.dirname(outputPath) orelse ".";
    const dir = std.Io.Dir.cwd();
    const image = core.readPng(io, gpa, dir, args[2]) catch |err| {
        std.log.err("decode icon {s}: {s}", .{ args[2], @errorName(err) });
        return err;
    };
    if (image.width != image.height) {
        std.log.err("icon {s} must be square, got {}x{}", .{
            args[2], image.width, image.height,
        });
        return error.ExpectedSquareIcon;
    }

    const images = try gpa.alloc([]const u8, sizes.len);
    var optimize = true;
    for (sizes, images) |size, *png| {
        // Android 432 px 前景的中央安全区是 264 px。
        const inset = if (androidInset) (size - 264) / 2 else 0;
        const rgba = try resize(gpa, image, size, inset);
        defer gpa.free(rgba);
        if (background) |rgb| fillBackground(rgba, rgb);
        const frame = core.PngImage{ .width = size, .height = size, .pixels = rgba };
        var bytes = try core.encodePng(gpa, frame, false);
        if (indexed) bytes = try core.quantizePng(io, gpa, directory, bytes, .{});
        if (optimize) {
            const compressed = try core.optimizePng(io, gpa, directory, bytes, .{
                .keepColorType = format == .windows,
            });
            if (compressed) |optimized| {
                bytes = optimized;
            } else {
                std.log.info("oxipng not found, skipping icon optimization", .{});
                optimize = false;
            }
        }
        png.* = bytes;
    }
    const file = try dir.createFile(io, outputPath, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var output = file.writer(io, &buffer);
    const writer = &output.interface;
    switch (format) {
        .windows => try writeIco(writer, sizes, images),
        .macos => try writeIcns(writer, images),
        .android, .ios => try writer.writeAll(images[0]),
    }
    try writer.flush();
}

// 缩小时平均像素，透明像素按 Alpha 加权，避免图标边缘出现色边。
fn resize(gpa: std.mem.Allocator, image: core.PngImage, size: usize, pad: usize) ![]u8 {
    const width: usize = image.width;
    const pixels = try gpa.alloc(u8, size * size * 4);
    const inner = size - 2 * pad;
    if (pad != 0) @memset(pixels, 0);
    for (0..inner) |y| {
        const top = y * width / inner;
        const bottom = @max(top + 1, (y + 1) * width / inner);
        const outRow = (y + pad) * size + pad;
        for (0..inner) |x| {
            const left = x * width / inner;
            const right = @max(left + 1, (x + 1) * width / inner);
            var sum: [4]u64 = @splat(0);
            for (top..bottom) |row| {
                for (left..right) |col| {
                    const pixel = image.pixels[(row * width + col) * 4 ..][0..4];
                    const alpha: u64 = pixel[3];
                    for (0..3) |i| sum[i] += @as(u64, pixel[i]) * alpha;
                    sum[3] += alpha;
                }
            }
            const dest = pixels[(outRow + x) * 4 ..][0..4];
            for (0..3) |i| dest[i] = @intCast(sum[i] / @max(sum[3], 1));
            dest[3] = @intCast(sum[3] / ((bottom - top) * (right - left)));
        }
    }
    return pixels;
}

fn fillBackground(rgba: []u8, background: [3]u8) void {
    for (std.mem.bytesAsSlice([4]u8, rgba)) |*pixel| {
        const alpha: u16 = pixel[3];
        for (pixel[0..3], background) |*channel, base| {
            const value = @as(u16, channel.*) * alpha + @as(u16, base) * (255 - alpha);
            channel.* = @intCast((value + 127) / 255);
        }
        pixel[3] = 255;
    }
}

fn writeIco(writer: *Writer, sizes: []const u32, images: []const []const u8) !void {
    try writer.writeInt(u16, 0, .little);
    try writer.writeInt(u16, 1, .little);
    try writer.writeInt(u16, @intCast(images.len), .little);
    var offset: u32 = @intCast(6 + 16 * images.len);
    for (sizes, images) |size, png| {
        const side: u8 = @truncate(size); // ICO 用 0 表示 256 像素。
        try writer.writeAll(&.{ side, side, 0, 0 });
        try writer.writeInt(u16, 1, .little);
        try writer.writeInt(u16, 32, .little);
        try writer.writeInt(u32, @intCast(png.len), .little);
        try writer.writeInt(u32, offset, .little);
        offset += @intCast(png.len);
    }
    for (images) |png| try writer.writeAll(png);
}

fn writeIcns(writer: *Writer, images: []const []const u8) !void {
    var length: u32 = 8;
    for (images) |png| length += @intCast(8 + png.len);
    try writer.writeAll("icns");
    try writer.writeInt(u32, length, .big);
    const kinds = [_][]const u8{ "ic07", "ic08", "ic09", "ic10" };
    for (images, 0..) |png, index| {
        try writer.writeAll(kinds[index]);
        try writer.writeInt(u32, @intCast(8 + png.len), .big);
        try writer.writeAll(png);
    }
}
