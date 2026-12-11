const std = @import("std");

pub const Options = struct { maxSize: u32, fixed: bool };

// 装箱只需要图片路径与尺寸，路径用于固定排序结果。
pub const PackItem = struct {
    path: []const u8,
    width: u32,
    height: u32,
};

pub const Placement = struct {
    page: u32,
    x: u32,
    y: u32,
};

// 每张图片的位置及所有图集页共用的尺寸。
pub const Layout = struct {
    placements: []Placement,
    pageCount: u32,
    width: u32,
    height: u32,

    pub fn deinit(self: Layout, gpa: std.mem.Allocator) void {
        gpa.free(self.placements);
    }
};

const Rect = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,

    fn right(self: Rect) u32 {
        return self.x + self.width;
    }

    fn bottom(self: Rect) u32 {
        return self.y + self.height;
    }

    fn intersects(self: Rect, other: Rect) bool {
        return self.x < other.right() and self.right() > other.x and
            self.y < other.bottom() and self.bottom() > other.y;
    }

    fn contains(self: Rect, other: Rect) bool {
        return other.x >= self.x and other.y >= self.y and
            other.right() <= self.right() and
            other.bottom() <= self.bottom();
    }
};

// 装箱过程中维护每页尚可使用的矩形区域。
const PackPage = struct {
    free: std.ArrayListUnmanaged(Rect) = .empty,
    width: u32 = 0,
    height: u32 = 0,

    fn deinit(self: *PackPage, gpa: std.mem.Allocator) void {
        self.free.deinit(gpa);
    }
};

const Sort = enum { edge, area };
const Fit = enum { short, area };
const Strategy = struct { sort: Sort, fit: Fit };

const Candidate = struct {
    page: usize,
    x: u32,
    y: u32,
    score1: u64,
    score2: u64,

    fn betterThan(self: Candidate, other: Candidate) bool {
        if (self.score1 != other.score1) return self.score1 < other.score1;
        if (self.score2 != other.score2) return self.score2 < other.score2;
        if (self.page != other.page) return self.page < other.page;
        if (self.y != other.y) return self.y < other.y;
        return self.x < other.x;
    }
};

// 尝试四种排序和放置策略，优先选择页数少、总面积小的结果。
pub fn pack(gpa: std.mem.Allocator, items: []const PackItem, options: Options) !Layout {
    if (items.len == 0) return error.EmptyInput;
    if (options.maxSize < 3) return error.InvalidMaxSize;

    const strategies = [_]Strategy{
        .{ .sort = .edge, .fit = .short },
        .{ .sort = .area, .fit = .short },
        .{ .sort = .edge, .fit = .area },
        .{ .sort = .area, .fit = .area },
    };

    var best: ?Layout = null;
    errdefer if (best) |result| result.deinit(gpa);

    for (strategies) |strategy| {
        const result = try packWith(gpa, items, options, strategy);
        if (best) |current| {
            if (isBetter(result, current)) {
                current.deinit(gpa);
                best = result;
            } else {
                result.deinit(gpa);
            }
        } else {
            best = result;
        }
    }
    return best.?;
}

// 先比较页数，页数相同时比较全部页面的总面积。
fn isBetter(a: Layout, b: Layout) bool {
    if (a.pageCount != b.pageCount) return a.pageCount < b.pageCount;
    const areaA = @as(u64, a.pageCount) * a.width * a.height;
    const areaB = @as(u64, b.pageCount) * b.width * b.height;
    return areaA < areaB;
}

// 刚好占满整页的轴贴着纹理物理边界，依赖 CLAMP_TO_EDGE，不再扩 1px 边。
fn paddedSide(side: u32, maxSize: u32) !u32 {
    if (side == maxSize) return maxSize;
    const padded = std.math.add(u32, side, 2) catch return error.ImageTooLarge;
    if (padded > maxSize) return error.ImageTooLarge;
    return padded;
}

// 按指定策略装箱，未贴满整页的轴两侧各预留一像素。
fn packWith(
    gpa: std.mem.Allocator,
    items: []const PackItem,
    options: Options,
    strategy: Strategy,
) !Layout {
    const maxSize = options.maxSize;
    const order = try gpa.alloc(usize, items.len);
    defer gpa.free(order);
    for (order, 0..) |*index, i| index.* = i;
    std.mem.sortUnstable(usize, order, SortContext{
        .items = items,
        .sort = strategy.sort,
    }, sortItems);

    const placements = try gpa.alloc(Placement, items.len);
    errdefer gpa.free(placements);

    var pages: std.ArrayListUnmanaged(PackPage) = .empty;
    defer {
        for (pages.items) |*page| page.deinit(gpa);
        pages.deinit(gpa);
    }

    for (order) |itemIndex| {
        const item = items[itemIndex];
        const width = try paddedSide(item.width, maxSize);
        const height = try paddedSide(item.height, maxSize);

        var candidate = findCandidate(pages.items, width, height, strategy.fit);
        if (candidate == null and !options.fixed) {
            for (pages.items, 0..) |*page, pageIndex| {
                if (!try grow(gpa, page, width, height, maxSize)) {
                    continue;
                }
                candidate = findCandidate(
                    pages.items[pageIndex .. pageIndex + 1],
                    width,
                    height,
                    strategy.fit,
                );
                candidate.?.page = pageIndex;
                break;
            }
        }
        if (candidate == null) {
            try pages.append(gpa, .{});
            const page = &pages.items[pages.items.len - 1];
            const w = if (options.fixed) maxSize else width;
            const h = if (options.fixed) maxSize else height;
            std.debug.assert(try grow(gpa, page, w, h, maxSize));
            candidate = findCandidate(
                pages.items[pages.items.len - 1 ..],
                width,
                height,
                strategy.fit,
            );
            candidate.?.page = pages.items.len - 1;
        }

        const found = candidate.?;
        const used = Rect{
            .x = found.x,
            .y = found.y,
            .width = width,
            .height = height,
        };
        try place(gpa, &pages.items[found.page], used);
        placements[itemIndex] = .{
            .page = @intCast(found.page),
            .x = found.x,
            .y = found.y,
        };
    }

    var width: u32 = 0;
    var height: u32 = 0;
    for (pages.items) |page| {
        width = @max(width, page.width);
        height = @max(height, page.height);
    }
    return .{
        .placements = placements,
        .pageCount = @intCast(pages.items.len),
        .width = width,
        .height = height,
    };
}

// 优先沿较短方向扩展页面，尺寸不超过配置的上限。
fn grow(
    gpa: std.mem.Allocator,
    page: *PackPage,
    width: u32,
    height: u32,
    maxSize: u32,
) !bool {
    const growDown = page.width > page.height;
    for ([_]bool{ growDown, !growDown }) |down| {
        const newWidth = if (down) @max(page.width, width) else page.width + width;
        const newHeight = if (down) page.height + height else @max(page.height, height);
        if (newWidth > maxSize or newHeight > maxSize) continue;

        const oldWidth = page.width;
        const oldHeight = page.height;
        if (newWidth > oldWidth) {
            try page.free.append(gpa, .{
                .x = oldWidth,
                .y = 0,
                .width = newWidth - oldWidth,
                .height = newHeight,
            });
        }
        if (newHeight > oldHeight) {
            try page.free.append(gpa, .{
                .x = 0,
                .y = oldHeight,
                .width = newWidth,
                .height = newHeight - oldHeight,
            });
        }
        prune(&page.free);
        page.width = newWidth;
        page.height = newHeight;
        return true;
    }
    return false;
}

const SortContext = struct { items: []const PackItem, sort: Sort };

// 大图优先放置，尺寸相同时按路径确定顺序。
fn sortItems(context: SortContext, a: usize, b: usize) bool {
    const itemA = context.items[a];
    const itemB = context.items[b];
    const edgeA = @max(itemA.width, itemA.height);
    const edgeB = @max(itemB.width, itemB.height);
    const areaA = @as(u64, itemA.width) * itemA.height;
    const areaB = @as(u64, itemB.width) * itemB.height;

    switch (context.sort) {
        .edge => {
            if (edgeA != edgeB) return edgeA > edgeB;
            if (areaA != areaB) return areaA > areaB;
        },
        .area => {
            if (areaA != areaB) return areaA > areaB;
            if (edgeA != edgeB) return edgeA > edgeB;
        },
    }
    return std.mem.lessThan(u8, itemA.path, itemB.path);
}

// 按短边或面积的剩余量选择合适的空闲区域。
fn findCandidate(
    pages: []const PackPage,
    width: u32,
    height: u32,
    fit: Fit,
) ?Candidate {
    var best: ?Candidate = null;
    for (pages, 0..) |page, pageIndex| {
        for (page.free.items) |free| {
            if (free.width < width or free.height < height) continue;
            const remainWidth = free.width - width;
            const remainHeight = free.height - height;
            const short = @min(remainWidth, remainHeight);
            const long = @max(remainWidth, remainHeight);
            const area = @as(u64, free.width) * free.height - @as(u64, width) * height;
            const current = Candidate{
                .page = pageIndex,
                .x = free.x,
                .y = free.y,
                .score1 = if (fit == .short) short else area,
                .score2 = if (fit == .short) long else short,
            };
            if (best == null or current.betterThan(best.?)) best = current;
        }
    }
    return best;
}

// 将已占用的矩形从空闲区域中切出。
fn place(gpa: std.mem.Allocator, page: *PackPage, used: Rect) !void {
    var split: std.ArrayListUnmanaged(Rect) = .empty;
    errdefer split.deinit(gpa);

    for (page.free.items) |free| {
        if (!free.intersects(used)) {
            try split.append(gpa, free);
            continue;
        }
        if (used.y > free.y) try split.append(gpa, .{
            .x = free.x,
            .y = free.y,
            .width = free.width,
            .height = used.y - free.y,
        });
        if (used.bottom() < free.bottom()) try split.append(gpa, .{
            .x = free.x,
            .y = used.bottom(),
            .width = free.width,
            .height = free.bottom() - used.bottom(),
        });
        if (used.x > free.x) try split.append(gpa, .{
            .x = free.x,
            .y = free.y,
            .width = used.x - free.x,
            .height = free.height,
        });
        if (used.right() < free.right()) try split.append(gpa, .{
            .x = used.right(),
            .y = free.y,
            .width = free.right() - used.right(),
            .height = free.height,
        });
    }

    page.free.deinit(gpa);
    page.free = split;
    prune(&page.free);
    page.width = @max(page.width, used.right());
    page.height = @max(page.height, used.bottom());
}

// 移除被其他空闲矩形完全包含的区域。
fn prune(rects: *std.ArrayListUnmanaged(Rect)) void {
    var i: usize = 0;
    while (i < rects.items.len) {
        var removed = false;
        var j: usize = 0;
        while (j < rects.items.len) : (j += 1) {
            if (i == j) continue;
            if (!rects.items[j].contains(rects.items[i])) continue;
            _ = rects.orderedRemove(i);
            removed = true;
            break;
        }
        if (!removed) i += 1;
    }
}
