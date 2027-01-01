const std = @import("std");
const zhu = @import("../zhu.zig");

const Grid = zhu.extend.spatial.Grid;
const Vector2 = zhu.Vector2;
const Rect = zhu.Rect;
const Image = zhu.Image;
const Vertex = zhu.Vertex;

/// firstGid 是本地图中的编号起点；id 是按资源路径计算的稳定瓦片集 ID。
pub const TileSetRef = struct { firstGid: u32, id: u32 };

const gidFlags: u32 = 0xF0000000;

/// 检查原始 GID 的全部四个标志位，包括正交地图不用的第四位。
pub fn hasGidFlags(gid: u32) bool {
    return gid & gidFlags != 0;
}

pub const Map = struct {
    grid: Grid,

    backgroundColor: ?zhu.Color = null,
    properties: []const Property = &.{},
    layers: []const Layer = &.{},
    tileSetRefs: []const TileSetRef = &.{}, // 按 firstGid 严格升序。
    tileSets: []const TileSet = &.{}, // 按 id 严格升序，定义由调用方持有。

    pub fn getProperty(self: Map, name: []const u8, T: type) ?T {
        for (self.properties) |property| {
            if (property.is(name)) return property.value.get(T);
        }
        return null;
    }

    pub fn getClass(self: Map, name: []const u8) ?ClassProperty {
        return self.getProperty(name, ClassProperty);
    }

    /// 在本地图已导出的对象层中查找，找不到时返回 null。
    pub fn getObject(self: Map, id: ObjectId) ?*const Object {
        const value = @backingInt(id);
        if (value == 0) return null;
        for (self.layers) |layer| {
            if (layer.type != .object) continue;
            for (layer.objects) |*object| {
                if (object.id == value) return object;
            }
        }
        return null;
    }

    /// 将非空 GID 解析为瓦片集和局部 ID，要求已绑定瓦片集。
    fn resolveGid(self: Map, raw: u32) struct { *const TileSet, u32 } {
        // 查询定义时清除最高四位；原始 GID 仍保留方向信息，供加载时解析。
        const gid = raw & ~gidFlags;
        std.debug.assert(gid != 0);
        // 原生 GID 只在本地图内有效，归属于 firstGid 不大于它的最后一项。
        var i = self.tileSetRefs.len;
        while (i != 0) : (i -= 1) {
            const ref = self.tileSetRefs[i - 1];
            if (gid < ref.firstGid) continue;
            // 按稳定 ID 查询定义，不依赖瓦片集在全局数组中的位置。
            const search = std.sort.binarySearch;
            const found = search(TileSet, self.tileSets, ref.id, struct {
                fn compare(id: u32, set: TileSet) std.math.Order {
                    return std.math.order(id, set.id);
                }
            }.compare);
            const index = found orelse
                std.debug.panic("tileSet {} is not loaded", .{ref.id});
            const set = &self.tileSets[index];
            const localId = gid - ref.firstGid;
            if (set.columns != 0) std.debug.assert(localId < set.tileCount) //
            else std.debug.assert(localId < set.tiles.len);
            return .{ set, localId };
        }
        std.debug.panic("GID {} has no tileSet reference", .{gid});
    }

    pub fn getTileSet(self: Map, gid: u32) TileSet {
        return self.resolveGid(gid)[0].*;
    }

    /// 解析非空 GID，供同一瓦片的图片、动画和属性查询复用。
    pub fn getTileRef(self: Map, gid: u32) TileRef {
        const set, const localId = self.resolveGid(gid);
        return .{
            .set = set,
            .localId = localId,
            .tile = set.getTileByLocalId(localId),
        };
    }

    pub fn getTile(self: Map, gid: u32) ?*const Tile {
        return self.getTileRef(gid).tile;
    }

    /// 返回未翻转的子图；翻转和旋转由 TileExtend 在绘制时应用。
    pub fn getImage(self: Map, gid: u32) ?Image {
        const tileSet, const localId = self.resolveGid(gid);
        return tileSet.getImage(localId);
    }

    /// 帧编号是瓦片集局部 ID，图片集合可用 tileSet.getImage 取图。
    pub fn getAnimator(self: Map, gid: u32) ?zhu.Animator {
        const tile = self.getTile(gid) orelse return null;
        return tile.getAnimator();
    }

    /// 仅单图瓦片集能绑定规则精灵表。
    pub fn getSheetAnimator(self: Map, gid: u32) ?zhu.SheetAnimator {
        return self.getTileRef(gid).sheetAnimator();
    }
};

/// 借用地图绑定的瓦片集，引用的有效期不超过瓦片集数据的生命周期。
pub const TileRef = struct {
    set: *const TileSet,
    localId: u32,
    /// 规则精灵表中的瓦片可以有图片但没有附加定义。
    tile: ?*const Tile,

    /// 返回未翻转的子图，方向信息由原始 GID 提供。
    pub fn image(self: TileRef) ?Image {
        return self.set.getImage(self.localId);
    }

    pub fn sheetAnimator(self: TileRef) ?zhu.SheetAnimator {
        const tile = self.tile orelse return null;
        if (tile.animation.len == 0) return null;
        const sheet = self.set.getSheet() orelse return null;
        return .init(sheet, tile.animation);
    }
};

const Maps = []const Map;
pub fn bind(comptime ts: []const TileSet, comptime list: Maps) Maps {
    const result = comptime blk: {
        var result: [list.len]Map = undefined;
        for (list, 0..) |map, index| {
            result[index] = map;
            result[index].tileSets = ts;
        }
        break :blk result;
    };
    return &result;
}

/// 解码单张地图的原始字节。建议用 arena 统一释放解码分配。
pub fn decodeMap(bytes: []const u8, gpa: std.mem.Allocator) !Map {
    return zhu.bin.decode(bytes, Map, gpa);
}

/// 解码拆分输出的单个瓦片集。建议用 arena 统一释放解码分配。
pub fn decodeTileSet(bytes: []const u8, gpa: std.mem.Allocator) !TileSet {
    return zhu.bin.decode(bytes, TileSet, gpa);
}

/// 解码合并输出的瓦片集。建议用 arena 统一释放解码分配。
pub fn decodeTileSets(bytes: []const u8, gpa: std.mem.Allocator) ![]const TileSet {
    return zhu.bin.decode(bytes, []const TileSet, gpa);
}

pub const LayerEnum = enum { image, tile, object };

pub const Layer = struct {
    id: u32,
    name: []const u8,
    hash: zhu.Hash = 0, // 导出时根据原始名称计算，手动构造时可省略。
    image: u32,
    type: LayerEnum,
    visible: bool = true,

    width: f32 = 0,
    height: f32 = 0,

    offset: Vector2,

    // tile 层特有：保留 Tiled 原生 GID，最高四位是方向标志，0 表示空格。
    data: []const u32,

    // 对象层特有
    objects: []const Object,

    // 图片层
    parallaxX: f32 = 1.0,
    parallaxY: f32 = 1.0,
    repeatX: bool = false,
    repeatY: bool = false,

    pub fn isNamed(self: Layer, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name);
    }

    pub fn isHash(self: Layer, value: anytype) bool {
        return self.hash == zhu.toIndex(zhu.Hash, value);
    }

    pub fn isHashName(self: Layer, comptime name: []const u8) bool {
        return self.hash == comptime zhu.hash(name);
    }

    /// 按图片层尺寸裁剪，未指定完整尺寸时返回原图。
    pub fn getImage(self: Layer) ?Image {
        std.debug.assert(self.type == .image);
        const image = Image.fromRef(.{ .id = self.image }) orelse return null;
        if (self.width == 0 or self.height == 0) return image;
        return image.sub(.init(.zero, .xy(self.width, self.height)));
    }

    /// 根据地图瓦片尺寸返回当前 tile 层的网格。
    pub fn grid(self: Layer, cellSide: u32) Grid {
        std.debug.assert(self.type == .tile);
        return .{
            .width = @intFromFloat(self.width),
            .height = @intFromFloat(self.height),
            .cellSide = cellSide,
        };
    }
};

pub const PropertyEnum = enum {
    string,
    int,
    float,
    bool,
    object,
    class,
};

pub const ObjectId = enum(u32) {
    _,

    fn fromInt(id: u32) ?ObjectId {
        return if (id == 0) null else @fromBackingInt(id);
    }
};

pub const PropertyValue = union(PropertyEnum) {
    string: []const u8, // 字符串值
    int: i64, // 整数值
    float: f32, // 浮点数值
    bool: bool, // 布尔值
    object: u32, // 引用物体 ID，0 表示未设置。
    class: ClassProperty, // Tiled 1.8+ 类属性

    pub fn get(self: PropertyValue, comptime T: type) ?T {
        if (T == []const u8) return self.string;
        if (T == bool) return self.bool;
        if (T == ClassProperty) return self.class;
        if (T == ObjectId) return ObjectId.fromInt(self.object);
        if (@typeInfo(T) == .@"enum") return zhu.enums.fromTag(T, self.string);
        if (@typeInfo(T) == .int) return @intCast(self.int);
        if (@typeInfo(T) == .float) return @floatCast(self.float);
        @compileError("unsupported property type: " ++ @typeName(T));
    }
};

pub const ClassProperty = struct {
    type: []const u8, // 类名，例如 Spotlight
    properties: []const Property, // 类内部成员

    pub fn is(self: ClassProperty, typeName: []const u8) bool {
        return std.mem.eql(u8, self.type, typeName);
    }

    pub fn get(self: ClassProperty, name: []const u8, T: type) ?T {
        for (self.properties) |property| {
            if (!property.is(name)) continue;
            const value = property.value;
            if (value == .int) {
                if (T == ObjectId) return ObjectId.fromInt(@intCast(value.int));
                if (@typeInfo(T) == .float) return @floatFromInt(value.int);
            }
            return value.get(T);
        }
        return null;
    }
};

pub const Property = struct {
    name: []const u8, // 属性名称
    value: PropertyValue, // 具体的属性值

    pub fn is(self: Property, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name);
    }
};

pub const TileSet = struct {
    id: u32,
    columns: u32,
    tileCount: i32,
    image: u32,
    tileSize: Vector2,
    margin: u16 = 0,
    spacing: u16 = 0,
    tiles: []const Tile,
    wangSets: []const WangSet = &.{},

    fn grid(self: *const TileSet) zhu.Sheet.Grid {
        std.debug.assert(self.columns != 0);
        return .{
            .size = self.tileSize,
            .columns = self.columns,
            .margin = self.margin,
            .spacing = self.spacing,
        };
    }

    pub fn tileOffset(self: *const TileSet, localId: u32) Vector2 {
        return self.grid().offset(localId);
    }

    /// 单图瓦片集可直接复用精灵表，图片集合没有统一网格。
    pub fn getSheet(self: *const TileSet) ?zhu.Sheet {
        if (self.columns == 0 or self.image == 0) return null;
        const image = Image.fromRef(.{ .id = self.image }) orelse return null;
        return .{ .image = image, .grid = self.grid() };
    }

    pub fn getImage(self: *const TileSet, localId: u32) ?Image {
        if (self.columns != 0) {
            const sheet = self.getSheet() orelse return null;
            return sheet.get(localId);
        }
        const tile = self.getTileByLocalId(localId) orelse return null;
        const image = Image.fromRef(.{ .id = tile.id }) orelse return null;
        return if (tile.imageRect) |rect| image.sub(rect) else image;
    }

    pub fn getWangSet(self: TileSet, name: []const u8) ?*const WangSet {
        for (self.wangSets) |*set| {
            if (std.mem.eql(u8, set.name, name)) return set;
        }
        return null;
    }

    pub fn getTileByLocalId(self: TileSet, localId: u32) ?*const Tile {
        if (self.columns == 0) return &self.tiles[localId];
        for (self.tiles) |*tile| {
            if (localId == tile.id) return tile;
        } else return null;
    }
};

/// Tiled 地形规则；颜色索引从 1 开始，0 表示未标记。
pub const WangSet = struct {
    name: []const u8,
    type: enum { corner, edge, mixed },
    colors: []const []const u8,
    tiles: []const WangTile,

    pub fn getColorIndex(self: WangSet, name: []const u8) ?u8 {
        for (self.colors, 1..) |color, index| {
            if (std.mem.eql(u8, color, name)) return @intCast(index);
        }
        return null;
    }

    /// 按上、右上、右、右下、下、左下、左、左上的顺序精确匹配。
    /// 0 也参与匹配；重复规则取首个，不应用随机概率或近似补全。
    pub fn getTileId(self: WangSet, colors: [8]u8) ?u32 {
        for (self.tiles) |tile| {
            if (std.mem.eql(u8, &tile.colors, &colors)) return tile.tileId;
        }
        return null;
    }
};

pub const WangTile = struct { tileId: u32, colors: [8]u8 };

pub const Tile = struct {
    id: u32,
    imageRect: ?Rect = null, // 图片集合瓦片在源图片中的裁剪区域。
    objectGroup: ?ObjectGroup = null,
    properties: []const Property,
    animation: zhu.Animation.Clip = &.{},

    pub fn getAnimator(self: *const Tile) ?zhu.Animator {
        if (self.animation.len == 0) return null;
        return .init(self.animation);
    }

    pub fn hasProperty(self: Tile, name: []const u8) bool {
        for (self.properties) |property| {
            if (property.is(name)) return true;
        }
        return false;
    }

    pub fn getProperty(self: Tile, name: []const u8, T: type) ?T {
        for (self.properties) |property| {
            if (property.is(name)) return property.value.get(T);
        }
        return null;
    }
};

pub const ObjectGroup = struct {
    visible: bool, // 是否可见
    objects: []const Object, // 物体数组 (物体层用)
};

/// 正交地图的显示标志：先交换坐标轴，再水平、垂直翻转。
pub const TileExtend = struct {
    flipX: bool = false,
    flipY: bool = false,
    rotation: bool = false, // GID 的对角翻转位，与水平、垂直翻转组合表示旋转。

    /// 地图加载时解析，顶点和精灵保存结果；不在绘制时重复拆位。
    /// 正交地图只使用三个方向位，第四个高位由 GID 查询入口统一清除。
    pub fn fromGid(gid: u32) TileExtend {
        return .{
            .flipX = gid & 0x80000000 != 0,
            .flipY = gid & 0x40000000 != 0,
            .rotation = gid & 0x20000000 != 0,
        };
    }

    /// 输入和输出均为 0～1 的瓦片坐标，碰撞与绘制共用相同的方向约定。
    fn point(self: TileExtend, value: Vector2) Vector2 {
        var result = value;
        if (self.rotation) result = .xy(result.y, result.x);
        if (self.flipX) result.x = 1 - result.x;
        if (self.flipY) result.y = 1 - result.y;
        return result;
    }

    /// 输入矩形使用 0～1 的瓦片坐标。
    pub fn rect(self: TileExtend, value: Rect) Rect {
        const a = self.point(value.min);
        const b = self.point(value.max());
        const min = a.min(b);
        return .init(min, a.max(b).sub(min));
    }

    pub fn uvRect(self: TileExtend, value: zhu.Vector4) zhu.Vector4 {
        var uv = value;
        // 对角翻转由 vertex 的 90° 旋转配合 UV 翻转实现。
        // 因而需要交换翻转轴，再补一次 Y 翻转，组合成坐标轴交换。
        const x = if (self.rotation) self.flipY else self.flipX;
        const y = if (self.rotation) !self.flipX else self.flipY;
        if (x) uv.x, uv.z = .{ uv.x + uv.z, -uv.z };
        if (y) uv.y, uv.w = .{ uv.y + uv.w, -uv.w };
        return uv;
    }

    pub fn vertex(self: TileExtend, area: Rect, image: Image) Vertex {
        var result = Vertex{
            .position = area.min,
            .size = area.size,
            .layer = image.layer,
            .flags = .{ .filter = image.filter },
            .uvRect = self.uvRect(image.uvRect()),
        };
        if (self.rotation) {
            // 绕目标矩形中心旋转，并交换宽高，使非正方形瓦片仍落在原区域内。
            result.position = area.center();
            result.pivot = .center;
            result.size = .xy(area.size.y, area.size.x);
            result.radian = std.math.pi / 2.0;
        }
        result.applyTrim(image);
        return result;
    }
};

pub const Object = struct {
    id: u32,
    gid: u32,
    name: []const u8,
    hash: zhu.Hash = 0, // 导出时根据原始名称计算，手动构造时可省略。
    type: []const u8,
    position: Vector2, // 像素坐标
    size: Vector2, // 像素宽高
    point: bool, // 是否为点物体
    properties: []const Property, // 物体自定义属性
    extend: TileExtend = .{},
    opacity: f32 = 1.0,

    pub fn topLeft(self: Object) Vector2 {
        if (self.gid == 0) return self.position;
        return self.position.addY(-self.size.y);
    }

    pub fn rect(self: Object) Rect {
        return .init(self.topLeft(), self.size);
    }

    pub fn hasProperty(self: Object, name: []const u8) bool {
        for (self.properties) |property| {
            if (property.is(name)) return true;
        }
        return false;
    }

    pub fn getProperty(self: Object, name: []const u8, T: type) ?T {
        for (self.properties) |property| {
            if (property.is(name)) return property.value.get(T);
        }
        return null;
    }

    pub fn getClass(self: Object, name: []const u8) ?ClassProperty {
        return self.getProperty(name, ClassProperty);
    }

    pub fn isNamed(self: Object, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name);
    }

    pub fn isHash(self: Object, value: anytype) bool {
        return self.hash == zhu.toIndex(zhu.Hash, value);
    }

    pub fn isHashName(self: Object, comptime name: []const u8) bool {
        return self.hash == comptime zhu.hash(name);
    }

    pub fn isType(self: Object, typeName: []const u8) bool {
        return std.mem.eql(u8, self.type, typeName);
    }
};
