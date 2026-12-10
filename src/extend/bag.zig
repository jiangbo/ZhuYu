//! 物品堆叠、固定槽位仓库与快捷栏，数据操作独立于界面。
const std = @import("std");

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

/// 按稳定物品标识绑定，不保存库存数量或 Store 指针。
/// 重复绑定允许存在；当前选择表示快捷槽位置。
pub fn Hotbar(T: type, len: usize) type {
    return struct {
        const Self = @This();

        slots: [len]?T = @splat(null),
        selected: ?usize = null,

        /// 将指定快捷槽绑定到物品标识。
        pub fn bind(self: *Self, index: usize, item: T) void {
            self.slots[index] = item;
        }

        /// 读取指定快捷槽绑定的物品标识。
        pub fn get(self: *const Self, index: usize) ?T {
            return self.slots[index];
        }

        /// 清除绑定，保留当前选中的快捷槽位置。
        pub fn clearAt(self: *Self, index: usize) void {
            self.slots[index] = null;
        }

        /// 清空全部绑定与当前选择。
        pub fn clear(self: *Self) void {
            @memset(&self.slots, null);
            self.selected = null;
        }

        /// 移动绑定，目标已有绑定时交换；不改变当前选择。
        /// 源槽为空时不操作。
        pub fn move(self: *Self, from: usize, to: usize) void {
            std.debug.assert(from < len and to < len);
            if (self.slots[from] == null) return;
            std.mem.swap(?T, &self.slots[from], &self.slots[to]);
        }

        /// 设置当前选中的快捷槽位置，传 null 取消选中。
        pub fn select(self: *Self, index: ?usize) void {
            if (index) |slot| std.debug.assert(slot < len);
            self.selected = index;
        }

        /// 返回当前绑定的物品标识，不检查库存。
        pub fn active(self: *const Self) ?T {
            return self.get(self.selected orelse return null);
        }
    };
}

/// 固定槽位的物品容器，按物品各自的数量上限堆叠。
pub fn Store(T: type, len: usize, limitOf: fn (T) u32) type {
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
