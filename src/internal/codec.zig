//! 通用二进制编解码；数值使用小端序，切片先写入 u64 长度。
//! 支持数值、布尔、枚举、可选值、数组、向量、结构体、带标签联合和切片。
//! ArrayList 只保存元素，读取后容量等于元素数量。
const std = @import("std");

const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const DecodeError = Reader.Error || Allocator.Error || error{InvalidData};

/// 写入 ZHYU 标识、u32 小端版本号和编码数据，不刷新流。
pub fn encodeVersion(w: *Writer, version: u32, value: anytype) Writer.Error!void {
    try w.writeAll("ZHYU");
    try w.writeInt(u32, version, .little);
    try encode(w, value);
}

/// 读取并验证版本头，随后由调用方选择类型调用 decode。
pub fn readVersion(r: *Reader) (Reader.Error || error{InvalidData})!u32 {
    if (!std.mem.eql(u8, try r.take(4), "ZHYU")) return error.InvalidData;
    return r.takeInt(u32, .little);
}

/// 将值写入调用方提供的流，不添加文件头，也不刷新流。
/// 调用方可在写入文件前对编码结果加密或压缩。
pub fn encode(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try w.writeByte(@intFromBool(value)),
        .int => try w.writeInt(wireInt(T), value, .little),
        .float => {
            const Int = @Int(.unsigned, @bitSizeOf(T));
            try w.writeInt(Int, @bitCast(value), .little);
        },
        .@"enum" => try encode(w, @backingInt(value)),
        .optional => {
            try w.writeByte(@intFromBool(value != null));
            if (value) |item| try encode(w, item);
        },
        .array => for (value) |item| try encode(w, item),
        .vector => |info| {
            const array: [info.len]info.child = value;
            try encode(w, array);
        },
        .@"union" => |info| {
            if (info.tag_type == null) @compileError("expected a tagged union");
            try encode(w, std.meta.activeTag(value));
            switch (value) {
                inline else => |item| try encode(w, item),
            }
        },
        .@"struct" => |info| {
            if (comptime isArrayList(T)) return encode(w, value.items);
            inline for (info.field_names) |name| {
                try encode(w, @field(value, name));
            }
        },
        .pointer => |info| {
            if (info.size != .slice) @compileError("expected a slice");
            try w.writeInt(u64, value.len, .little);
            for (value) |item| try encode(w, item);
        },
        else => @compileError("unsupported type: " ++ @typeName(T)),
    }
}

/// 从调用方提供的流读取一个值，切片和 ArrayList 使用传入的分配器分配。
/// 建议传入 arena 的分配器，以便成功或失败后统一释放。
/// 只读取该值所需的字节，剩余内容由调用方处理。
pub fn read(r: *Reader, T: type, gpa: Allocator) DecodeError!T {
    return decodeOne(r, T, gpa, false);
}

/// 从完整的编码数据读取一个值，在分配切片前校验长度。
pub fn decode(bytes: []const u8, T: type, gpa: Allocator) DecodeError!T {
    var r = Reader.fixed(bytes);
    const value = try decodeOne(&r, T, gpa, true);
    if (r.bufferedLen() != 0) return error.InvalidData;
    return value;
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
            const tag = try decodeOne(r, Tag, gpa, fixed);
            inline for (info.field_names, info.field_types) |name, Field| {
                if (@field(Tag, name) == tag) {
                    const value = try decodeOne(r, Field, gpa, fixed);
                    break :blk @unionInit(T, name, value);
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
            const len = std.math.cast(usize, try r.takeInt(u64, .little)) orelse
                return error.InvalidData;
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
