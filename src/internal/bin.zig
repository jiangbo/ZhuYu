//! 通用二进制编解码；顶层写入 ZBN0 标识和小端 u64 结构 hash。
//! 数值使用小端序，切片先写入 u64 长度。
//! 支持数值、布尔、枚举、可选值、数组、向量、结构体、带标签联合和切片。
//! ArrayList 只保存元素，读取后容量等于元素数量。
const std = @import("std");

const flate = std.compress.flate;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const DecodeError = Reader.Error || Allocator.Error || error{InvalidData};
const versionMagic = "ZSV0";
pub const zlibMagic = "ZLB0";

/// 写入 ZSV0 标识、小端 u32 数据版本和带结构头的值，不刷新流。
pub fn encodeVersion(w: *Writer, version: u32, value: anytype) Writer.Error!void {
    try w.writeAll(versionMagic);
    try w.writeInt(u32, version, .little);
    try encode(w, value);
}

/// 读取版本头，调用方可按版本选择类型，再读取后面的值。
pub fn readVersion(r: *Reader) (Reader.Error || error{InvalidData})!u32 {
    const magic = try r.take(versionMagic.len);
    if (!std.mem.eql(u8, magic, versionMagic)) return error.InvalidData;
    return r.takeInt(u32, .little);
}

/// 写入 ZBN0 标识、结构 hash 和值，不刷新流。
/// 调用方可在写入文件前对编码结果加密或压缩。
pub fn encode(w: *Writer, value: anytype) Writer.Error!void {
    try w.writeAll("ZBN0");
    try w.writeInt(u64, comptime schemaHash(@TypeOf(value)), .little);
    try encodeOne(w, value);
}

/// 写入 ZLB0、小端 u32 原始字节数和完整 ZBN0 的 zlib 流。
pub fn encodeZlib(w: *Writer, value: anytype) !void {
    var window: [flate.max_window_len]u8 = undefined;
    var counter = Writer.Discarding.init(&window);
    try encode(&counter.writer, value);
    const size = std.math.cast(u32, counter.fullCount()) orelse return error.FileTooBig;

    try w.writeAll(zlibMagic);
    try w.writeInt(u32, size, .little);
    var compressor = try flate.Compress.init(w, &window, .zlib, .best);
    try encode(&compressor.writer, value);
    try compressor.finish();
}

fn encodeOne(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try w.writeByte(@intFromBool(value)),
        .int => try w.writeInt(wireInt(T), value, .little),
        .float => {
            const Int = @Int(.unsigned, @bitSizeOf(T));
            try w.writeInt(Int, @bitCast(value), .little);
        },
        .@"enum" => try encodeOne(w, @backingInt(value)),
        .optional => {
            try w.writeByte(@intFromBool(value != null));
            if (value) |item| try encodeOne(w, item);
        },
        .array => for (value) |item| try encodeOne(w, item),
        .vector => |info| {
            const array: [info.len]info.child = value;
            try encodeOne(w, array);
        },
        .@"union" => |info| {
            if (info.tag_type == null) @compileError("expected a tagged union");
            try encodeOne(w, std.meta.activeTag(value));
            switch (value) {
                inline else => |item| try encodeOne(w, item),
            }
        },
        .@"struct" => |info| {
            if (comptime isArrayList(T)) return encodeOne(w, value.items);
            inline for (info.field_names) |name| {
                try encodeOne(w, @field(value, name));
            }
        },
        .pointer => |info| {
            if (info.size != .slice) @compileError("expected a slice");
            try encodeOne(w, value.len);
            for (value) |item| try encodeOne(w, item);
        },
        else => @compileError("unsupported type: " ++ @typeName(T)),
    }
}

/// 校验结构头后读取一个值，切片和 ArrayList 使用传入的分配器分配。
/// 建议传入 arena 的分配器，以便成功或失败后统一释放。
/// 只读取该值所需的字节，剩余内容由调用方处理。
pub fn read(r: *Reader, T: type, gpa: Allocator) DecodeError!T {
    try readSchema(r, T);
    return decodeOne(r, T, gpa, false);
}

/// 从完整的编码数据读取一个值，在分配切片前校验结构和长度。
pub fn decode(bytes: []const u8, T: type, gpa: Allocator) DecodeError!T {
    var r = Reader.fixed(bytes);
    try readSchema(&r, T);
    const value = try decodeOne(&r, T, gpa, true);
    if (r.bufferedLen() != 0) return error.InvalidData;
    return value;
}

/// 直接读取 encodeZlib 写出的 ZLB0 数据。资源加载回调中用 decode。
pub fn decodeZlib(bytes: []const u8, T: type, gpa: Allocator) !T {
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const raw = try inflateFile(bytes, window, gpa);
    defer gpa.free(raw);
    return decode(raw, T, gpa);
}

/// 解压 ZLB0 文件，调用方释放返回的字节。
pub fn inflateFile(bytes: []const u8, window: []u8, gpa: Allocator) ![]u8 {
    if (bytes.len < 8) return error.InvalidData;
    if (!std.mem.eql(u8, bytes[0..4], zlibMagic)) return error.InvalidData;
    const size = std.mem.readInt(u32, bytes[4..8], .little);
    return inflateZlib(bytes[8..], window, size, gpa);
}

/// 解压裸 zlib 流并校验原始字节数，调用方释放返回的字节。
pub fn inflateZlib(data: []const u8, window: []u8, size: u32, gpa: Allocator) ![]u8 {
    var input = Reader.fixed(data);
    var decoder = flate.Decompress.init(&input, .zlib, window);
    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    try decoder.reader.readSliceAll(out);
    var extra: [1]u8 = undefined;
    if (try decoder.reader.readSliceShort(&extra) != 0) return error.InvalidData;
    if (input.bufferedLen() != 0) return error.InvalidData;
    if (decoder.container_metadata.zlib.adler != std.hash.Adler32.hash(out)) {
        return error.InvalidData;
    }
    return out;
}

fn readSchema(r: *Reader, T: type) DecodeError!void {
    if (!std.mem.eql(u8, try r.take(4), "ZBN0")) return error.InvalidData;
    const hash = try r.takeInt(u64, .little);
    if (hash != comptime schemaHash(T)) return error.InvalidData;
}

// ZBN0 固定使用 FNV-1a 64；类型标签以零结尾，数量使用小端 u64。
// 仅描述序列化结构，不包含字段名、容器类型名、内存布局、方法和默认值。
fn schemaHash(T: type) u64 {
    @setEvalBranchQuota(100_000);
    var hash = std.hash.Fnv1a_64.init();
    hashSchema(&hash, T, &.{});
    return hash.final();
}

fn hashSchema(hash: *std.hash.Fnv1a_64, T: type, parents: []const type) void {
    if (comptime @typeInfo(T) == .@"struct" and isArrayList(T)) {
        return hashSchema(hash, T.Slice, parents);
    }
    const info = @typeInfo(T);
    // 仅容器记录回引用，包装类型的属性不影响递归路径。
    const path = switch (info) {
        .@"struct", .@"union" => blk: {
            for (parents, 0..) |Parent, index| {
                if (T == Parent) {
                    hash.update("ref\x00");
                    hashInt(hash, u64, parents.len - index);
                    return;
                }
            }
            break :blk parents ++ &[_]type{T};
        },
        else => parents,
    };
    hash.update(@tagName(info));
    hash.update("\x00");
    switch (info) {
        .void, .bool => {},
        .int => {
            const Int = if (T == usize or T == isize) wireInt(T) else T;
            hash.update(@typeName(Int));
            hash.update("\x00");
        },
        .float => hashInt(hash, u64, @bitSizeOf(T)),
        .optional => |opt| hashSchema(hash, opt.child, path),
        inline .array, .vector => |seq| {
            hashInt(hash, u64, seq.len);
            hashSchema(hash, seq.child, path);
        },
        .pointer => |ptr| {
            if (ptr.size != .slice) @compileError("expected a slice");
            hashSchema(hash, ptr.child, path);
        },
        .@"struct" => |str| {
            hashInt(hash, u64, str.field_types.len);
            for (str.field_types) |Field| hashSchema(hash, Field, path);
        },
        .@"enum" => |en| {
            hashSchema(hash, en.tag_type, path);
            hash.update(if (en.mode == .exhaustive) "\x01" else "\x00");
            // 非穷尽枚举接受底层整数的所有值，命名成员不影响解码。
            if (en.mode == .nonexhaustive) return;
            hashInt(hash, u64, en.field_values.len);
            for (tagOrder(T)) |index| {
                hashInt(hash, wireInt(en.tag_type), en.field_values[index]);
            }
        },
        .@"union" => |un| {
            const Tag = un.tag_type orelse @compileError("expected a tagged union");
            const Int = std.meta.Tag(Tag);
            hashSchema(hash, Int, path);
            hashInt(hash, u64, un.field_types.len);
            for (tagOrder(T)) |index| {
                const tag = @backingInt(@field(Tag, un.field_names[index]));
                hashInt(hash, wireInt(Int), tag);
                hashSchema(hash, un.field_types[index], path);
            }
        },
        else => @compileError("unsupported type: " ++ @typeName(T)),
    }
}

// 按标签数值排序，显式数值不变时调整枚举或联合的声明顺序不改变 hash。
fn tagOrder(T: type) [std.meta.fieldNames(T).len]usize {
    const info = @typeInfo(T);
    const Tag = if (info == .@"enum") T else info.@"union".tag_type.?;
    var order: [std.meta.fieldNames(T).len]usize = undefined;
    for (&order, 0..) |*index, i| index.* = i;
    std.mem.sort(usize, &order, {}, struct {
        fn lessThan(_: void, a: usize, b: usize) bool {
            const names = std.meta.fieldNames(T);
            return @backingInt(@field(Tag, names[a])) <
                @backingInt(@field(Tag, names[b]));
        }
    }.lessThan);
    return order;
}

fn hashInt(hash: *std.hash.Fnv1a_64, T: type, value: T) void {
    var bytes: [@bitSizeOf(T) / 8]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    hash.update(&bytes);
}

fn decodeOne(r: *Reader, T: type, gpa: Allocator, comptime fixed: bool) DecodeError!T {
    return switch (@typeInfo(T)) {
        .void => {},
        .bool => (try r.takeByte()) != 0,
        .int => blk: {
            const value = try r.takeInt(wireInt(T), .little);
            break :blk std.math.cast(T, value) orelse return error.InvalidData;
        },
        .float => blk: {
            const Int = @Int(.unsigned, @bitSizeOf(T));
            break :blk @bitCast(try r.takeInt(Int, .little));
        },
        .@"enum" => |info| blk: {
            const value = try decodeOne(r, info.tag_type, gpa, fixed);
            break :blk std.enums.fromInt(T, value) orelse return error.InvalidData;
        },
        .optional => |info| if (try r.takeByte() == 0)
            null
        else
            try decodeOne(r, info.child, gpa, fixed),
        .array => |info| blk: {
            var result: T = undefined;
            for (&result) |*item| item.* = try decodeOne(r, info.child, gpa, fixed);
            if (comptime info.sentinel()) |sentinel| {
                result[info.len] = sentinel;
            }
            break :blk result;
        },
        .vector => |info| blk: {
            const array = try decodeOne(r, [info.len]info.child, gpa, fixed);
            break :blk array;
        },
        .@"union" => |info| blk: {
            const Tag = info.tag_type orelse @compileError("expected a tagged union");
            const tag = try decodeOne(r, std.meta.Tag(Tag), gpa, fixed);
            inline for (info.field_names, info.field_types) |name, Field| {
                if (@backingInt(@field(Tag, name)) == tag) {
                    break :blk @unionInit(T, name, try decodeOne(r, Field, gpa, fixed));
                }
            }
            return error.InvalidData;
        },
        .@"struct" => |info| blk: {
            if (comptime isArrayList(T)) {
                const items = try decodeOne(r, T.Slice, gpa, fixed);
                break :blk T.fromOwnedSlice(items);
            }
            var result: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| {
                @field(result, name) = try decodeOne(r, Field, gpa, fixed);
            }
            break :blk result;
        },
        .pointer => |info| blk: {
            if (info.size != .slice) @compileError("expected a slice");
            const len = try decodeOne(r, usize, gpa, fixed);
            const size = comptime minEncodedSize(info.child);
            if (comptime fixed and size != 0) {
                if (len > r.bufferedLen() / size) return error.InvalidData;
            }
            const alignment = info.attrs.@"align" orelse @alignOf(info.child);
            const items = try gpa.allocWithOptions(
                info.child,
                len,
                std.mem.Alignment.fromByteUnits(alignment),
                info.sentinel(),
            );
            if (comptime size != 0 or @sizeOf(info.child) != 0) {
                for (items) |*item| item.* = try decodeOne(r, info.child, gpa, fixed);
            }
            break :blk items;
        },
        else => @compileError("unsupported type: " ++ @typeName(T)),
    };
}

fn wireInt(T: type) type {
    return switch (T) {
        usize => u64,
        isize => i64,
        else => std.math.ByteAlignedInt(T),
    };
}

// 计算编码后的字节下界，不使用类型在内存中的大小。
fn minEncodedSize(T: type) comptime_int {
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool, .optional => 1,
        .int => @bitSizeOf(wireInt(T)) / 8,
        .float => @bitSizeOf(T) / 8,
        .@"enum" => |info| minEncodedSize(info.tag_type),
        inline .array, .vector => |info| if (info.len == 0)
            0
        else
            info.len * minEncodedSize(info.child),
        .@"union" => |info| blk: {
            const Tag = info.tag_type orelse @compileError("expected a tagged union");
            var size = minEncodedSize(info.field_types[0]);
            for (info.field_types[1..]) |Field| {
                size = @min(size, minEncodedSize(Field));
            }
            break :blk minEncodedSize(Tag) + size;
        },
        .@"struct" => |info| blk: {
            if (isArrayList(T)) break :blk @sizeOf(u64);
            var size: comptime_int = 0;
            for (info.field_types) |Field| size += minEncodedSize(Field);
            break :blk size;
        },
        .pointer => @sizeOf(u64),
        else => @compileError("unsupported type: " ++ @typeName(T)),
    };
}

// 按标准库类型识别 ArrayList，避免将同名字段的普通结构体当作列表。
fn isArrayList(T: type) bool {
    if (!@hasField(T, "items")) return false;
    const info = switch (@typeInfo(@FieldType(T, "items"))) {
        .pointer => |info| info,
        else => return false,
    };
    if (info.size != .slice) return false;
    const alignment = info.attrs.@"align" orelse @alignOf(info.child);
    return T == std.array_list.Aligned(info.child, .fromByteUnits(alignment));
}
