//! 固定槽位容器、带快捷栏的背包数据与统一交互控制器。
const std = @import("std");
const zhu = @import("../zhu.zig");

const batch = zhu.batch;
const text = zhu.text;
const widget = zhu.extend.widget;
const Vector2 = zhu.Vector2;
const Rect = zhu.Rect;

/// 物品及其数量堆叠。
pub fn StackT(T: type) type {
    return struct {
        item: T,
        count: u32,

        /// 构造指定数量的物品堆叠。
        pub fn init(item: T, count: u32) @This() {
            return .{ .item = item, .count = count };
        }

        /// 构造数量为 1 的物品堆叠。
        pub fn one(item: T) @This() {
            return .init(item, 1);
        }
    };
}

/// 固定槽位的物品容器，按物品各自的数量上限堆叠。
pub fn StoreT(T: type, len: usize, limitOf: fn (T) u32) type {
    return struct {
        pub const Stack = StackT(T);
        pub const Put = struct {
            subs: []const Stack = &.{},
            adds: []const Stack = &.{},
        };
        /// `put` 失败原因：`.sub` 表示缺少数量，`.add` 表示放不下的超出数量。
        pub const Fail = union(enum) { sub: Stack, add: Stack };
        pub const Move = enum { move, merge, clear, swap };

        stacks: [len]?Stack = @splat(null),

        /// 尽量放入物品（先合并同类再填空格），返回未能装下的剩余数量。
        pub fn add(self: *@This(), item: T, num: u32) u32 {
            if (num == 0) return 0;
            const limit = limitOf(item);
            std.debug.assert(limit > 0);

            var left = num;
            if (limit > 1) {
                for (&self.stacks) |*slot| {
                    if (left == 0) return 0;
                    const stack = &(slot.* orelse continue);
                    if (!std.meta.eql(stack.item, item)) continue;
                    if (stack.count >= limit) continue;

                    const moved = @min(limit - stack.count, left);
                    stack.count += moved;
                    left -= moved;
                }
            }
            for (&self.stacks) |*slot| {
                if (left == 0) return 0;
                if (slot.* != null) continue;

                const moved = @min(limit, left);
                slot.* = .init(item, moved);
                left -= moved;
            }
            return left;
        }

        /// 尽量扣除物品，返回还差多少未能扣足的数量。
        pub fn sub(self: *@This(), item: T, num: u32) u32 {
            if (num == 0) return 0;
            var left = num;
            for (&self.stacks) |*slot| {
                if (left == 0) return 0;
                const stack = &(slot.* orelse continue);
                if (!std.meta.eql(stack.item, item)) continue;

                const moved = @min(stack.count, left);
                stack.count -= moved;
                if (stack.count == 0) slot.* = null;
                left -= moved;
            }
            return left;
        }

        /// 原子批量先扣后加；全部成功时提交并返回 null，否则保持原样并返回首个失败项。
        pub fn put(self: *@This(), ops: Put) ?Fail {
            var next = self.*;
            if (next.doPut(ops)) |fail| return fail;
            self.* = next;
            return null;
        }

        /// 只读预演批量操作，返回是否能够完整执行，不修改当前仓库。
        pub fn canPut(self: *const @This(), ops: Put) bool {
            var next = self.*;
            return next.doPut(ops) == null;
        }

        // 在当前副本上原地先扣后加，失败时会保留部分修改。
        fn doPut(self: *@This(), ops: Put) ?Fail {
            for (ops.subs) |s| {
                const left = self.sub(s.item, s.count);
                if (left != 0) return .{ .sub = .init(s.item, left) };
            }
            for (ops.adds) |a| {
                const left = self.add(a.item, a.count);
                if (left != 0) return .{ .add = .init(a.item, left) };
            }
            return null;
        }

        /// 原子放入全部数量，空间不足时保持原样并返回 false。
        pub fn addAll(self: *@This(), item: T, num: u32) bool {
            return self.put(.{ .adds = &.{.init(item, num)} }) == null;
        }

        /// 原子扣除全部数量，库存不足时保持原样并返回 false。
        pub fn subAll(self: *@This(), item: T, num: u32) bool {
            return self.put(.{ .subs = &.{.init(item, num)} }) == null;
        }

        /// 读取指定槽位的堆叠副本。
        pub fn get(self: *const @This(), index: usize) ?Stack {
            return self.stacks[index];
        }

        /// 获取指定槽位堆叠的可变指针，空槽返回 null。
        pub fn getPtr(self: *@This(), index: usize) ?*Stack {
            return if (self.stacks[index]) |*stack| stack else null;
        }

        /// 返回该物品所有堆叠的总数量。
        pub fn count(self: *const @This(), item: T) u64 {
            var total: u64 = 0;
            for (self.stacks) |slot| {
                const stack = slot orelse continue;
                if (std.meta.eql(stack.item, item)) total += stack.count;
            }
            return total;
        }

        /// 返回已占用的槽位数量。
        pub fn usedSlots(self: *const @This()) usize {
            var used: usize = 0;
            for (self.stacks) |stack| used += @intFromBool(stack != null);
            return used;
        }

        /// 查找第一个包含该物品的槽位索引。
        pub fn first(self: *const @This(), item: T) ?usize {
            for (self.stacks, 0..) |slot, index| {
                const stack = slot orelse continue;
                if (std.meta.eql(stack.item, item)) return index;
            }
            return null;
        }

        /// 查找第一个空槽位索引。
        pub fn firstEmpty(self: *const @This()) ?usize {
            for (self.stacks, 0..) |slot, index| {
                if (slot == null) return index;
            }
            return null;
        }

        /// 清空指定槽位。
        pub fn clearAt(self: *@This(), index: usize) void {
            self.stacks[index] = null;
        }

        /// 清空全部槽位。
        pub fn clear(self: *@This()) void {
            @memset(&self.stacks, null);
        }

        /// 合并同类未满堆叠，优先填满靠前的槽位，其他物品保持原位。
        pub fn merge(self: *@This()) void {
            for (&self.stacks, 0..) |*slot, index| {
                const target = &(slot.* orelse continue);
                const limit = limitOf(target.item);
                if (target.count >= limit) continue;

                for (self.stacks[index + 1 ..], index + 1..) |entry, from| {
                    const source = entry orelse continue;
                    if (!std.meta.eql(source.item, target.item)) continue;
                    if (source.count >= limit) continue;
                    _ = self.move(from, index);
                    if (target.count == limit) break;
                }
            }
        }

        /// 按 before 稳定排序非空堆叠，空槽排在末尾。
        pub fn sort(self: *@This(), comptime before: fn (Stack, Stack) bool) void {
            const Order = struct {
                fn lessThan(_: void, a: ?Stack, b: ?Stack) bool {
                    const left = a orelse return false;
                    const right = b orelse return true;
                    return before(left, right);
                }
            };
            std.mem.sort(?Stack, &self.stacks, {}, Order.lessThan);
        }

        /// 将源槽位移动到目标槽位（空槽移动、异物交换、同类合并），无变化返回 null。
        pub fn move(self: *@This(), from: usize, to: usize) ?Move {
            if (from == to) return null;

            const source = self.getPtr(from) orelse return null;
            const target = self.getPtr(to) orelse {
                std.mem.swap(?Stack, &self.stacks[from], &self.stacks[to]);
                return .move;
            };
            if (!std.meta.eql(source.item, target.item)) {
                std.mem.swap(?Stack, &self.stacks[from], &self.stacks[to]);
                return .swap;
            }

            const limit = limitOf(source.item);
            std.debug.assert(limit > 0);
            if (target.count >= limit) return null;

            const moved = @min(limit - target.count, source.count);
            target.count += moved;
            source.count -= moved;
            if (source.count > 0) return .merge;
            self.stacks[from] = null;
            return .clear;
        }

        /// 从指定槽位扣除数量，槽位为空或数量不足时保持原样并返回 false。
        pub fn subAt(self: *@This(), index: usize, num: u32) bool {
            std.debug.assert(num > 0);
            const stack = self.getPtr(index) orelse return false;
            if (stack.count < num) return false;

            stack.count -= num;
            if (stack.count == 0) self.stacks[index] = null;
            return true;
        }

        /// 原子消耗指定槽位 1 个物品并放入产出物品，失败时保持原样并返回 false。
        pub fn useAt(self: *@This(), index: usize, output: Stack) bool {
            var next = self.*;
            if (!next.subAt(index, 1)) return false;
            if (next.add(output.item, output.count) != 0) return false;
            self.* = next;
            return true;
        }
    };
}

/// 带快捷栏的固定槽位背包；快捷栏按物品标识绑定，不随槽位移动失效。
pub fn BagT(
    T: type,
    len: usize,
    limitOf: fn (T) u32,
    comptime option: struct {
        hotbar: usize = 0, // 0 表示不启用快捷栏。
        autoBind: bool = false, // 放入物品时是否自动绑定到首个空快捷槽。
        mergeOnSort: bool = true, // 排序前是否合并同类未满堆叠。
    },
) type {
    const barLen = option.hotbar;
    comptime std.debug.assert(!option.autoBind or barLen > 0);
    return struct {
        const Self = @This();
        pub const Stack = StackT(T);
        pub const BarStack = struct { item: T, count: u64 };
        pub const Store = StoreT(T, len, limitOf);
        pub const View = BagView(Self);
        pub const Put = Store.Put;
        pub const Fail = Store.Fail;
        pub const Move = Store.Move;

        store: Store = .{},
        hotbar: [barLen]?BarStack = @splat(null),
        selected: ?usize = if (barLen > 0) 0 else null,

        /// 清空库存与快捷栏，重置选中槽。
        pub fn reset(self: *Self) void {
            self.* = .{};
        }

        /// 尽量放入物品并按策略自动绑定到首个空快捷槽，返回未能装下的余量。
        pub fn add(self: *Self, item: T, num: u32) u32 {
            const left = self.store.add(item, num);
            if (left < num) {
                self.syncHotbar();
                if (option.autoBind) self.bind(item);
            }
            return left;
        }

        /// 尽量扣除物品，返回还差多少未能扣足的数量。
        pub fn sub(self: *Self, item: T, num: u32) u32 {
            const left = self.store.sub(item, num);
            if (left < num) self.syncHotbar();
            return left;
        }

        /// 原子批量先扣后加；全部成功时提交并返回 null，否则保持原样并返回首个失败项。
        pub fn put(self: *Self, ops: Put) ?Fail {
            if (self.store.put(ops)) |fail| return fail;
            self.syncHotbar();
            if (option.autoBind) {
                for (ops.adds) |a| if (a.count > 0) self.bind(a.item);
            }
            return null;
        }

        /// 只读预演批量操作，返回是否能够完整执行，不修改当前背包。
        pub fn canPut(self: *const Self, ops: Put) bool {
            return self.store.canPut(ops);
        }

        /// 原子放入全部数量并按策略自动绑定，空间不足时保持原样并返回 false。
        pub fn addAll(self: *Self, item: T, num: u32) bool {
            if (!self.store.addAll(item, num)) return false;
            if (num > 0) {
                self.syncHotbar();
                if (option.autoBind) self.bind(item);
            }
            return true;
        }

        /// 原子扣除全部数量，库存不足时保持原样并返回 false。
        pub fn subAll(self: *Self, item: T, num: u32) bool {
            if (!self.store.subAll(item, num)) return false;
            if (num > 0) self.syncHotbar();
            return true;
        }

        /// 从指定槽位扣除数量，槽位为空或数量不足时保持原样并返回 false。
        pub fn subAt(self: *Self, index: usize, num: u32) bool {
            if (!self.store.subAt(index, num)) return false;
            self.syncHotbar();
            return true;
        }

        /// 原子消耗指定槽位 1 个物品并放入产出物品，成功时按策略自动绑定产出。
        pub fn useAt(self: *Self, index: usize, output: Stack) bool {
            if (!self.store.useAt(index, output)) return false;
            self.syncHotbar();
            if (option.autoBind and output.count > 0) self.bind(output.item);
            return true;
        }

        /// 按配置合并后排序，保留快捷栏绑定和选中槽位。
        pub fn sort(self: *Self, comptime before: fn (Stack, Stack) bool) void {
            if (option.mergeOnSort) self.store.merge();
            self.store.sort(before);
        }

        /// 移动、交换或合并背包槽位。
        pub fn move(self: *Self, from: usize, to: usize) ?Move {
            return self.store.move(from, to);
        }

        /// 读取指定槽位的堆叠副本。
        pub fn get(self: *const Self, index: usize) ?Stack {
            return self.store.get(index);
        }

        /// 返回该物品所有堆叠的总数量。
        pub fn count(self: *const Self, item: T) u64 {
            return self.store.count(item);
        }

        /// 返回背包已占用的槽位数量，不包含快捷栏。
        pub fn usedSlots(self: *const Self) usize {
            return self.store.usedSlots();
        }

        /// 查找第一个包含该物品的槽位索引。
        pub fn first(self: *const Self, item: T) ?usize {
            return self.store.first(item);
        }

        /// 查找第一个空槽位索引。
        pub fn firstEmpty(self: *const Self) ?usize {
            return self.store.firstEmpty();
        }

        /// 清空指定槽位。
        pub fn clearAt(self: *Self, index: usize) void {
            self.store.clearAt(index);
            self.syncHotbar();
        }

        /// 清空库存并归零快捷栏数量，保留快捷栏绑定与选中槽。
        pub fn clear(self: *Self) void {
            self.store.clear();
            for (&self.hotbar) |*slot| if (slot.*) |*b| {
                b.count = 0;
            };
        }

        /// 按当前库存重新统计全部快捷槽数量（供读档或直接改写 store 后同步）。
        pub fn syncHotbar(self: *Self) void {
            for (&self.hotbar) |*slot| if (slot.*) |*b| {
                b.count = self.store.count(b.item);
            };
        }

        /// 自动将物品绑定到首个空快捷槽（或已耗尽的槽位）；同物品已绑定时忽略。
        pub fn bind(self: *Self, item: T) void {
            std.debug.assert(barLen > 0);
            var empty: ?usize = null;
            for (self.hotbar, 0..) |bound, i| {
                if (bound) |b| {
                    if (std.meta.eql(b.item, item)) return;
                    if (empty == null and b.count == 0) empty = i;
                } else if (empty == null) empty = i;
            }
            if (empty) |bar| {
                const cnt = self.store.count(item);
                self.hotbar[bar] = .{ .item = item, .count = cnt };
            }
        }

        /// 将物品绑定到指定快捷槽，清除旧绑定。绑定发生变化时返回 true。
        pub fn bindAt(self: *Self, bar: usize, item: T) bool {
            std.debug.assert(bar < barLen);
            for (&self.hotbar, 0..) |*slot, index| {
                const bound = slot.* orelse continue;
                if (!std.meta.eql(bound.item, item)) continue;
                if (index == bar) return false;
                slot.* = null;
                break;
            }
            const cnt = self.store.count(item);
            self.hotbar[bar] = .{ .item = item, .count = cnt };
            return true;
        }

        /// 清除指定快捷槽的绑定。
        pub fn unbind(self: *Self, bar: usize) void {
            std.debug.assert(bar < barLen);
            self.hotbar[bar] = null;
        }

        /// 移动或交换快捷槽绑定。源槽为空或与目标相同时返回 false。
        pub fn moveBar(self: *Self, from: usize, to: usize) bool {
            std.debug.assert(from < barLen and to < barLen);
            if (from == to or self.hotbar[from] == null) return false;
            std.mem.swap(?BarStack, &self.hotbar[from], &self.hotbar[to]);
            return true;
        }

        /// 在槽位间放置物品，库存或绑定发生变化时返回 true。
        /// 快捷槽只保存绑定，不能放入背包。
        pub fn place(self: *Self, from: Slot, to: Slot) bool {
            switch (to) {
                .bag => |dst| {
                    if (from != .bag) return false;
                    return self.move(from.bag, dst) != null;
                },
                .bar => |dst| {
                    if (barLen == 0) unreachable;
                    if (from == .bar) return self.moveBar(from.bar, dst);
                    const stack = self.get(from.bag) orelse return false;
                    return self.bindAt(dst, stack.item);
                },
            }
        }

        /// 设置当前选中的快捷槽，传 null 取消选中。
        pub fn select(self: *Self, bar: ?usize) void {
            if (bar) |index| std.debug.assert(index < barLen);
            self.selected = bar;
        }

        /// 循环切换当前选中的快捷槽。
        pub fn stepBar(self: *Self, next: bool) void {
            if (barLen == 0) return;
            if (self.selected) |index| {
                const step = if (next) 1 else barLen - 1;
                self.selected = (index + step) % barLen;
            } else {
                self.selected = if (next) 0 else barLen - 1;
            }
        }

        /// 返回指定快捷槽绑定的物品及库存总数量；未绑定或库存为 0 时返回 null。
        pub fn barStack(self: *const Self, bar: usize) ?BarStack {
            std.debug.assert(bar < barLen);
            const stack = self.hotbar[bar] orelse return null;
            return if (stack.count == 0) null else stack;
        }

        /// 返回背包槽或快捷槽中的可用物品，空槽或库存为 0 时返回 null。
        pub fn slotItem(self: *const Self, slot: Slot) ?T {
            return switch (slot) {
                .bag => |index| if (self.get(index)) |s| s.item else null,
                .bar => |index| if (self.barStack(index)) |s| s.item else null,
            };
        }

        /// 背包槽直接返回索引，包括空槽。快捷槽返回绑定物品的首个背包索引，
        /// 未绑定或库存为 0 时返回 null。
        pub fn slotIndex(self: *const Self, slot: Slot) ?usize {
            return switch (slot) {
                .bag => |index| index,
                .bar => self.first(self.slotItem(slot) orelse return null),
            };
        }

        /// 返回当前选中快捷槽的可用物品（未绑定或库存为 0 时返回 null）。
        pub fn active(self: *const Self) ?T {
            const bar = self.selected orelse return null;
            return self.slotItem(.{ .bar = bar });
        }
    };
}

/// 槽位面板的布局、样式与基础绘制。
pub const Panel = struct {
    position: Vector2 = .zero,
    size: Vector2,
    slotSize: Vector2,
    /// 规则网格对槽位排列和间距的限制过多，面板不提供自动网格布局。
    /// 每个槽位的左上角坐标由调用方相对面板原点指定。
    slots: []const Vector2,
    /// 仅用于面板内的方向导航，0 表示单行。绘制和命中检测均使用 slots。
    columns: usize = 0,
    draggable: bool = false,
    panel: widget.Paint = .{},
    slot: widget.Paint = .{},
    selected: widget.Paint = .{},
    iconSize: ?Vector2 = null, // null 使用图标原尺寸居中。
    countOption: text.Option = .{ .offset = .all(-1), .anchor = .one },

    /// 返回槽位相对面板原点的局部矩形。
    pub fn localRect(self: Panel, index: usize) Rect {
        return .init(self.slots[index], self.slotSize);
    }

    /// 返回槽位在窗口逻辑坐标中的矩形。
    pub fn rect(self: Panel, index: usize) Rect {
        return self.localRect(index).offset(self.position);
    }

    /// 返回面板在窗口逻辑坐标中的矩形。
    pub fn bounds(self: Panel) Rect {
        return .init(self.position, self.size);
    }

    fn contains(self: Panel, pos: Vector2) bool {
        // Rect.contains 包含边界，零尺寸面板不能拦截原点处的输入。
        if (self.size.x <= 0 or self.size.y <= 0) return false;
        return self.bounds().contains(pos);
    }

    /// 返回包含指定逻辑坐标的槽位索引。
    pub fn hitSlot(self: Panel, pos: Vector2) ?usize {
        const local = pos.sub(self.position);
        for (0..self.slots.len) |i| {
            if (self.localRect(i).contains(local)) return i;
        }
        return null;
    }

    fn drawFrame(self: Panel, selected: ?usize, count: usize) void {
        self.panel.draw(.{ .rect = self.bounds() }, null);
        for (0..count) |i| {
            const r = self.rect(i);
            self.slot.draw(.{ .rect = r }, null);
            if (selected == i) self.selected.draw(.{ .rect = r }, null);
        }
    }

    fn drawIcon(self: Panel, index: usize, image: zhu.Image) void {
        batch.drawImage(image, self.rect(index).center(), .{
            .size = self.iconSize,
            .anchor = .center,
        });
    }

    fn drawCount(self: Panel, index: usize, count: u64) void {
        const pos = self.rect(index).max();
        text.drawNumber(count, pos, self.countOption);
    }
};

pub const Owner = enum { bag, bar };
pub const Slot = union(Owner) { bag: usize, bar: usize };
pub const Press = struct { slot: Slot, mouse: bool, duration: f32 };

pub const Event = union(enum) {
    /// 来源槽位和松手时的窗口逻辑坐标。
    pub const Drop = struct { slot: Slot, pos: Vector2 };
    pub const Place = struct { from: Slot, to: Slot };

    click: Slot, // 鼠标左键或触摸在同一槽位按下并松开。
    rightClick: Slot,
    button: u16,
    dropOutside: Drop, // 物品拖放到所有槽位之外，由调用方决定如何处理。
    placed: Place, // 槽位间的移动、交换、合并或绑定已完成。
};

pub const PageText = struct {
    position: Vector2,
    option: text.Option = .{ .anchor = .center },
};

/// 背包与快捷栏的统一交互与绘制控制器（不含按键映射、Tooltip 与业务提示）。
pub fn BagView(Bag: type) type {
    const T = @FieldType(Bag.Stack, "item");
    const bagLen = @typeInfo(@FieldType(Bag.Store, "stacks")).array.len;
    const barLen = @typeInfo(@FieldType(Bag, "hotbar")).array.len;
    return struct {
        const Self = @This();
        const DragStack = struct { item: T, count: u64 };

        const Hit = union(enum) { slot: Slot, panel: Owner, ui };
        const DragState = union(enum) {
            panel: Owner,
            slot: struct { source: Slot, item: ?T },

            fn owner(self: @This()) Owner {
                return switch (self) {
                    .panel => |o| o,
                    .slot => |s| std.meta.activeTag(s.source),
                };
            }
        };

        /// 仅显示快捷栏时只需配置 bar。
        bag: Panel = .{ .size = .zero, .slotSize = .zero, .slots = &.{} },
        bar: Panel,
        buttons: widget.ButtonGroup = .{},
        pageText: ?PageText = null,
        page: usize = 0,
        bagVisible: bool = false,
        barVisible: bool = true,
        focus: ?Slot = null,
        dragColor: zhu.Color = zhu.Color.white.withAlpha(0.6),
        dragScale: f32 = 1, // 相对来源图标的缩放倍数，抓取点保持不变。
        dragThreshold: f32 = 4, // 启动拖拽的距离，单位为窗口像素。
        drag: widget.Drag = .{},
        dragState: ?DragState = null,
        updatedFrame: u64 = 0,
        hoveredSlot: ?Slot = null,

        /// 重置页码、显隐、焦点、悬停、按钮与拖拽状态。
        pub fn reset(self: *Self) void {
            self.page = 0;
            self.bagVisible = false;
            self.barVisible = true;
            self.focus = null;
            self.buttons.reset();
            self.drag = .{};
            self.dragState = null;
            self.updatedFrame = 0;
            self.hoveredSlot = null;
        }

        /// 关闭背包，重置菜单并清除背包焦点和拖拽。
        pub fn closeBag(self: *Self) void {
            self.bagVisible = false;
            self.buttons.reset();
            self.cancelOwner(.bag);
        }

        /// 切换背包显隐。
        pub fn toggleBag(self: *Self) void {
            if (self.bagVisible) self.closeBag() else self.bagVisible = true;
        }

        /// 切换快捷栏显隐，隐藏时清除快捷栏焦点并取消拖拽。
        pub fn toggleBar(self: *Self) void {
            self.barVisible = !self.barVisible;
            if (!self.barVisible) self.cancelOwner(.bar);
        }

        /// 返回背包总页数（按背包容量与每页槽位数向上取整）。
        pub fn pageCount(self: Self) usize {
            const pageSize = self.bag.slots.len;
            if (pageSize == 0 or bagLen == 0) return 1;
            return (bagLen + pageSize - 1) / pageSize;
        }

        /// 翻页不影响快捷栏焦点。keepFocus 为 true 时保留背包页内位置。
        pub fn turnPage(self: *Self, next: bool, keepFocus: bool) void {
            const prev = self.page;
            self.page = if (next) @min(prev + 1, self.pageCount() - 1) else prev -| 1;
            if (self.page == prev) return;
            const slot = self.focus orelse return;
            if (slot == .bar) return;
            const count = self.pageSlots();
            if (!keepFocus or count == 0) {
                self.focus = null;
                return;
            }
            const pageSize = self.bag.slots.len;
            const local = @min(slot.bag % pageSize, count - 1);
            self.focus = .{ .bag = self.page * pageSize + local };
        }

        /// 在当前面板内沿指定方向移动一格，焦点改变时返回 true。
        /// 无焦点时优先选中背包当前页首格，其次选中快捷栏首格。
        pub fn stepFocus(self: *Self, direction: zhu.Direction) bool {
            const first = self.page * self.bag.slots.len;
            const slot = self.focus orelse {
                if (self.bagVisible and self.pageSlots() > 0) {
                    self.focus = .{ .bag = first };
                } else if (self.barVisible and self.barSlots() > 0) {
                    self.focus = .{ .bar = 0 };
                } else return false;
                return true;
            };
            switch (slot) {
                .bag => |index| {
                    const count = self.pageSlots();
                    if (count == 0) return false;
                    const local = @min(index -| first, count - 1);
                    const next = stepIndex(local, count, self.bag.columns, direction);
                    if (first + next == index) return false;
                    self.focus = .{ .bag = first + next };
                },
                .bar => |index| {
                    const columns = self.bar.columns;
                    const next = stepIndex(index, self.barSlots(), columns, direction);
                    if (next == index) return false;
                    self.focus = .{ .bar = next };
                },
            }
            return true;
        }

        /// 按下时聚焦来源槽位，松手确认点击。成功放入槽位后焦点移至目标。
        /// 槽位间拖放结算后返回 placed，无变化返回 null。槽位外拖放返回 dropOutside。
        pub fn update(self: *Self, bag: *Bag) ?Event {
            self.updatedFrame = zhu.frameCount();
            self.hoveredSlot = null;
            const useButtons = self.bagVisible and !self.drag.active();
            const origin = self.bag.position;
            var event: ?u16 = null;
            if (useButtons) event = self.buttons.update(origin, .{}).event;
            self.capturePanelPresses();
            if (useButtons and (event != null or self.buttons.activePress() != null)) {
                zhu.mouse.block();
                return if (event) |id| .{ .button = id } else null;
            }

            const Area = struct {
                view: *Self,
                hit: ?Hit = null,

                pub fn contains(area: *@This(), pos: Vector2) bool {
                    const hit = area.view.hitAt(pos) orelse return false;
                    if (hit == .ui) return false;
                    area.hit = hit;
                    return true;
                }
            };

            var area: Area = .{ .view = self };
            if (self.drag.update(&area, self.dragThreshold)) |dragEvent| {
                if (area.hit) |hit| switch (hit) {
                    .panel => |owner| self.dragState = .{ .panel = owner },
                    .slot => |slot| {
                        self.focus = slot;
                        self.dragState = .{ .slot = .{
                            .source = slot,
                            .item = bag.slotItem(slot),
                        } };
                    },
                    .ui => unreachable,
                };
                zhu.mouse.block();
                const state = self.dragState.?;
                switch (dragEvent) {
                    .held, .move => {
                        if (state != .panel and validStack(bag, state) == null) {
                            return null;
                        }
                        zhu.mouse.style(.grabbing);
                        return null;
                    },
                    .release => {
                        self.dragState = null;
                        const to = self.hitAt(self.drag.position);
                        requestGrab(bag, to);
                        const target = to orelse return null;
                        if (state != .slot or target != .slot) return null;
                        const slot = state.slot.source;
                        if (!std.meta.eql(slot, target.slot)) return null;
                        if (slot == .bar) bag.select(slot.bar);
                        return .{ .click = slot };
                    },
                    .drop => {
                        self.dragState = null;
                        const to = self.hitAt(self.drag.position);
                        defer requestGrab(bag, self.hitAt(zhu.mouse.pos));
                        return self.finishDrop(bag, state, to);
                    },
                    .cancelled => {
                        self.dragState = null;
                        return null;
                    },
                }
            }
            self.dragState = null;

            const target = self.hitAt(zhu.mouse.pos) orelse return null;
            const right = zhu.key.pressed(.MOUSE_RIGHT);
            defer zhu.mouse.block();

            const slot: ?Slot, const owner: Owner = switch (target) {
                .slot => |s| .{ s, std.meta.activeTag(s) },
                .panel => |o| .{ null, o },
                .ui => return null,
            };
            const bounds = switch (owner) {
                .bag => self.bag.bounds(),
                .bar => self.bar.bounds(),
            };
            if (zhu.mouse.takeHover(bounds)) {
                self.hoveredSlot = slot;
                requestGrab(bag, target);
            }
            const clicked = slot orelse return null;
            return if (right) .{ .rightClick = clicked } else null;
        }

        fn requestGrab(bag: *const Bag, target: ?Hit) void {
            const draggable = switch (target orelse return) {
                .slot => |slot| bag.slotItem(slot) != null,
                .panel => true,
                .ui => false,
            };
            if (draggable) zhu.mouse.style(.grab);
        }

        // 捕获由面板本身拦截的按下，触点归属保留到松开。
        fn capturePanelPresses(self: *const Self) void {
            for (zhu.touch.points(), 0..) |slot, index| {
                const point = slot orelse continue;
                if (!point.canCapture()) continue;
                const hit = self.hitAt(point.startPosition()) orelse continue;
                if (hit == .ui) _ = zhu.touch.capture(index);
            }
        }

        /// 绘制快捷栏、背包面板与拖拽预览；icons 需提供 `icon(item) Image`。
        pub fn draw(self: Self, bag: *const Bag, icons: anytype) void {
            if (self.barVisible) self.drawBar(bag, icons);
            if (self.bagVisible) self.drawBag(bag, icons);
            self.drawDrag(bag, icons);
        }

        /// 绘制背包面板、槽位、物品图标、数量与可选页码。
        pub fn drawBag(self: Self, bag: *const Bag, icons: anytype) void {
            const panel = self.positionedPanel(.bag);
            const first = self.page * panel.slots.len;
            const count = self.pageSlots();
            var selected: ?usize = null;
            if (self.focus) |slot| {
                if (slot == .bag) selected = self.pageIndex(slot.bag);
            }
            panel.drawFrame(selected, count);

            const hidden = self.hiddenIndex(bag, .bag);
            for (0..count) |i| {
                const stack = bag.get(first + i) orelse continue;
                if (hidden == first + i) continue;
                panel.drawIcon(i, icons.icon(stack.item));
            }
            for (0..count) |i| {
                const stack = bag.get(first + i) orelse continue;
                if (stack.count <= 1 or hidden == first + i) continue;
                panel.drawCount(i, stack.count);
            }
            if (self.pageText) |pt| {
                const args = .{ self.page + 1, self.pageCount() };
                const pos = panel.position.add(pt.position);
                text.drawFmt("{d}/{d}", args, pos, pt.option);
            }
            self.buttons.draw(panel.position);
        }

        /// 绘制快捷栏面板、槽位、选中框、物品图标与数量。
        pub fn drawBar(self: Self, bag: *const Bag, icons: anytype) void {
            const panel = self.positionedPanel(.bar);
            const count = self.barSlots();
            panel.drawFrame(bag.selected, count);

            const hidden = self.hiddenIndex(bag, .bar);
            for (0..count) |i| {
                const stack = bag.barStack(i) orelse continue;
                if (hidden == i) continue;
                panel.drawIcon(i, icons.icon(stack.item));
            }
            for (0..count) |i| {
                const stack = bag.barStack(i) orelse continue;
                if (stack.count <= 1 or hidden == i) continue;
                panel.drawCount(i, stack.count);
            }
        }

        /// 绘制正在拖动的物品半透明预览与数量。
        pub fn drawDrag(self: Self, bag: *const Bag, icons: anytype) void {
            const stack = self.activeDragStack(bag) orelse return;

            std.debug.assert(std.math.isFinite(self.dragScale) and self.dragScale > 0);
            const source = self.dragState.?.slot.source;
            const panel: *const Panel, const index: usize = switch (source) {
                .bag => |i| .{ &self.bag, i % self.bag.slots.len },
                .bar => |i| .{ &self.bar, i },
            };
            const image = icons.icon(stack.item);
            const size = (panel.iconSize orelse image.size).scale(self.dragScale);

            // 围绕按下点缩放，保留抓住图标边缘或槽位留白时的偏移。
            const start = self.drag.position.sub(self.drag.offset);
            const center = panel.rect(index).center();
            const offset = center.sub(start).scale(self.dragScale);
            const pos = self.drag.position.add(offset);
            batch.drawImage(image, pos, .{
                .size = size,
                .anchor = .center,
                .color = self.dragColor,
            });
            if (stack.count <= 1) return;
            const corner = pos.add(size.scale(0.5));
            text.drawNumber(stack.count, corner, panel.countOption);
        }

        /// 正在拖动指定面板时返回累计偏移，否则返回零向量。
        pub fn panelOffset(self: Self, owner: Owner) Vector2 {
            if (!self.dragging()) return .zero;
            return switch (self.dragState orelse return .zero) {
                .panel => |o| if (o == owner) self.drag.offset else .zero,
                else => .zero,
            };
        }

        /// 返回包含当前拖动偏移的面板绘制原点。
        pub fn panelPos(self: Self, owner: Owner) Vector2 {
            const base = if (owner == .bag) self.bag.position else self.bar.position;
            return base.add(self.panelOffset(owner));
        }

        /// 返回包含面板拖动偏移的窗口逻辑矩形。面板隐藏、槽位不在当前页或越界时返回 null。
        pub fn slotRect(self: Self, slot: Slot) ?Rect {
            const index = self.visibleIndex(slot) orelse return null;
            const owner = std.meta.activeTag(slot);
            return self.positionedPanel(owner).rect(index);
        }

        /// 查询窗口逻辑坐标处的可见槽位（含空槽），背包返回跨页索引。
        /// 使用与绘制相同的面板位置，不消费输入。
        pub fn hitSlot(self: Self, pos: Vector2) ?Slot {
            const hit = self.hitAt(pos) orelse return null;
            return if (hit == .slot) hit.slot else null;
        }

        /// 是否正处于拖拽或按住按钮的交互状态。
        pub fn busy(self: Self) bool {
            return self.drag.active() or self.buttons.activePress() != null;
        }

        /// 本帧已更新且未处于拖拽或按住状态（适合显示 Tooltip 等悬停反馈）。
        pub fn idle(self: Self) bool {
            return !self.busy() and self.updatedFrame == zhu.frameCount();
        }

        /// 本帧仍按住槽位且尚未开始拖拽时返回按压信息，包括空槽位。
        pub fn pressedSlot(self: Self) ?Press {
            if (self.updatedFrame != zhu.frameCount() or self.drag.started) return null;
            const press = self.drag.press orelse return null;
            const state = self.dragState orelse return null;
            if (state != .slot) return null;
            return .{
                .slot = state.slot.source,
                .mouse = press.isMouse(),
                .duration = press.duration() orelse return null,
            };
        }

        /// 取消槽位或面板的按压和拖拽，触点保持捕获直到松手。
        pub fn cancelDrag(self: *Self) void {
            self.drag.reset();
            self.dragState = null;
        }

        /// 返回本帧取得鼠标悬停的槽位。交互期间返回 null。
        pub fn hover(self: Self) ?Slot {
            if (!self.idle()) return null;
            const slot = self.hoveredSlot orelse return null;
            _ = self.visibleIndex(slot) orelse return null;
            return slot;
        }

        fn visibleIndex(self: Self, slot: Slot) ?usize {
            switch (slot) {
                .bag => |index| {
                    if (!self.bagVisible) return null;
                    return self.pageIndex(index);
                },
                .bar => |index| {
                    if (!self.barVisible or index >= self.barSlots()) return null;
                    return index;
                },
            }
        }

        fn pageIndex(self: Self, index: usize) ?usize {
            const first = self.page * self.bag.slots.len;
            if (index < first or index >= first + self.pageSlots()) return null;
            return index - first;
        }

        fn finishDrop(self: *Self, bag: *Bag, state: DragState, to: ?Hit) ?Event {
            const from: Slot = switch (state) {
                .panel => |owner| {
                    switch (owner) {
                        .bag => self.bag.position.move(self.drag.offset),
                        .bar => self.bar.position.move(self.drag.offset),
                    }
                    return null;
                },
                .slot => |s| s.source,
            };
            _ = validStack(bag, state) orelse return null;
            const target = to orelse .ui;
            if (target != .slot) {
                const drop: Event.Drop = .{ .slot = from, .pos = self.drag.position };
                return .{ .dropOutside = drop };
            }

            if (!bag.place(from, target.slot)) return null;
            self.focus = target.slot;
            return .{ .placed = .{ .from = from, .to = target.slot } };
        }

        /// 正在拖动有效物品时，返回当前触点的窗口逻辑坐标。
        pub fn draggingPos(self: Self, bag: *const Bag) ?Vector2 {
            _ = self.activeDragStack(bag) orelse return null;
            return self.drag.position;
        }

        fn dragging(self: Self) bool {
            return self.updatedFrame == zhu.frameCount() and
                self.drag.started and self.drag.active();
        }

        fn activeDragStack(self: Self, bag: *const Bag) ?DragStack {
            if (!self.dragging()) return null;
            return validStack(bag, self.dragState orelse return null);
        }

        fn hiddenIndex(self: Self, bag: *const Bag, owner: Owner) ?usize {
            if (self.activeDragStack(bag) == null) return null;
            return switch (self.dragState.?.slot.source) {
                .bag => |index| if (owner == .bag) index else null,
                .bar => |index| if (owner == .bar) index else null,
            };
        }

        fn validStack(bag: *const Bag, state: DragState) ?DragStack {
            if (state != .slot) return null;
            const expected = state.slot.item orelse return null;
            const stack: DragStack = switch (state.slot.source) {
                .bag => |index| blk: {
                    const s = bag.get(index) orelse return null;
                    break :blk .{ .item = s.item, .count = s.count };
                },
                .bar => |index| blk: {
                    const s = bag.barStack(index) orelse return null;
                    break :blk .{ .item = s.item, .count = s.count };
                },
            };
            if (!std.meta.eql(stack.item, expected)) return null;
            return stack;
        }

        fn barSlots(self: Self) usize {
            return @min(self.bar.slots.len, barLen);
        }

        fn pageSlots(self: Self) usize {
            const first = self.page * self.bag.slots.len;
            return @min(self.bag.slots.len, bagLen -| first);
        }

        fn positionedPanel(self: Self, owner: Owner) Panel {
            var panel = if (owner == .bag) self.bag else self.bar;
            panel.position = self.panelPos(owner);
            return panel;
        }

        fn hitAt(self: Self, pos: Vector2) ?Hit {
            if (self.bagVisible) {
                const panel = self.positionedPanel(.bag);
                for (0..self.buttons.itemCount()) |i| {
                    const shape = self.buttons.itemShape(panel.position, i);
                    if (shape.contains(pos)) return .ui;
                }
                if (panel.contains(pos)) {
                    if (panel.hitSlot(pos)) |i| {
                        if (i < self.pageSlots()) {
                            const index = self.page * panel.slots.len + i;
                            return .{ .slot = .{ .bag = index } };
                        }
                    }
                    return if (panel.draggable) .{ .panel = .bag } else .ui;
                }
            }
            if (!self.barVisible) return null;
            const panel = self.positionedPanel(.bar);
            if (!panel.contains(pos)) return null;
            if (panel.hitSlot(pos)) |i| {
                if (i < self.barSlots()) return .{ .slot = .{ .bar = i } };
            }
            return if (panel.draggable) .{ .panel = .bar } else .ui;
        }

        fn cancelOwner(self: *Self, owner: Owner) void {
            if (self.focus) |slot| {
                if (std.meta.activeTag(slot) == owner) self.focus = null;
            }
            const state = self.dragState orelse return;
            if (state.owner() != owner) return;
            if (state != .panel and self.drag.active()) zhu.mouse.block();
            self.cancelDrag();
        }
    };
}

fn stepIndex(index: usize, count: usize, columns: usize, dir: zhu.Direction) usize {
    std.debug.assert(index < count);
    const cols = if (columns == 0) count else columns;
    const last = count - 1;
    switch (dir) {
        .left => return if (index % cols == 0) index else index - 1,
        .right => {
            if (index == last or index % cols == cols - 1) return index;
            return index + 1;
        },
        .up => return if (index < cols) index else index - cols,
        .down => {
            if (index / cols == last / cols) return index;
            return @min(index + cols, last);
        },
    }
}
