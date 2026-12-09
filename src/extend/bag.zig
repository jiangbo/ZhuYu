//! 物品堆叠、固定槽位仓库与快捷栏，数据操作独立于界面。
const std = @import("std");

pub fn StackT(T: type) type {
    return struct {
        item: T,
        count: u32,

        pub fn one(item: T) @This() {
            return .{ .item = item, .count = 1 };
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

        pub fn bind(self: *Self, index: usize, item: T) void {
            self.slots[index] = item;
        }

        pub fn get(self: *const Self, index: usize) ?T {
            return self.slots[index];
        }

        /// 清除绑定，保留当前选中的快捷槽位置。
        pub fn clearAt(self: *Self, index: usize) void {
            self.slots[index] = null;
        }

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
        pub const Entry = struct {
            index: usize,
            item: T,
            count: u32,

            pub fn init(index: usize, item: T, num: u32) Entry {
                return .{ .index = index, .item = item, .count = num };
            }
        };
        pub const Patch = union(enum) { add: Entry, sub: Entry };
        pub const Move = enum { move, merge, clear, swap };
        pub const Done = struct { ok: bool, patches: []const Patch };
        const Try = struct {
            buffer: ?*std.ArrayList(Patch) = null,
            items: []const Stack,
        };

        stacks: [len]?Stack = @splat(null),

        pub fn add(self: *@This(), item: T, num: u32) u32 {
            const args: Stack = .{ .item = item, .count = num };
            return self.tryAdd(.{ .items = &.{args} }) catch unreachable;
        }

        pub fn sub(self: *@This(), item: T, num: u32) u32 {
            const args: Stack = .{ .item = item, .count = num };
            return self.trySub(.{ .items = &.{args} }) catch unreachable;
        }

        pub fn addAll(self: *@This(), item: T, num: u32) bool {
            var patches: [len + 1]Patch = undefined;

            const args: Stack = .{ .item = item, .count = num };
            const done = self.put(&patches, .{ .adds = &.{args} });
            if (done.ok) return true;

            self.rollback(done.patches);
            return false;
        }

        pub fn subAll(self: *@This(), item: T, num: u32) bool {
            var patches: [len + 1]Patch = undefined;

            const args: Stack = .{ .item = item, .count = num };
            const done = self.put(&patches, .{ .subs = &.{args} });
            if (done.ok) return true;

            self.rollback(done.patches);
            return false;
        }

        pub fn get(self: *const @This(), index: usize) ?Stack {
            return self.stacks[index];
        }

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

        pub fn first(self: *const @This(), item: T) ?usize {
            for (self.stacks, 0..) |slot, index| {
                const stack = slot orelse continue;
                if (std.meta.eql(stack.item, item)) return index;
            }
            return null;
        }

        pub fn firstEmpty(self: *const @This()) ?usize {
            for (self.stacks, 0..) |slot, index| {
                if (slot == null) return index;
            }
            return null;
        }

        pub fn clearAt(self: *@This(), index: usize) void {
            self.stacks[index] = null;
        }

        pub fn clear(self: *@This()) void {
            @memset(&self.stacks, null);
        }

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

        pub fn tryPut(self: *@This(), buf: []Patch, ops: Put) !Done {
            var buffer = std.ArrayList(Patch).initBuffer(buf);
            errdefer self.rollback(buffer.items);

            var args: Try = .{ .buffer = &buffer, .items = ops.subs };
            const subLeft = try self.trySub(args);
            args = .{ .buffer = &buffer, .items = ops.adds };
            const addLeft = try self.tryAdd(args);
            const ok = subLeft == 0 and addLeft == 0;
            return .{ .ok = ok, .patches = buffer.items };
        }

        pub fn put(self: *@This(), buf: []Patch, ops: Put) Done {
            return self.tryPut(buf, ops) catch @panic("buffer too small");
        }

        pub fn rollback(self: *@This(), patches: []const Patch) void {
            var iterator = std.mem.reverseIterator(patches);
            while (iterator.next()) |patch| {
                switch (patch) {
                    .add => |entry| self.putOne(.{ .sub = entry }),
                    .sub => |entry| self.putOne(.{ .add = entry }),
                }
            }
        }

        fn addOne(self: *@This(), args: Stack) ?Entry {
            const limit = limitOf(args.item);
            std.debug.assert(limit > 0);

            if (limit > 1) if (self.merge(args, limit)) |e| return e;
            return self.fill(args, limit);
        }

        fn trySub(self: *@This(), args: Try) !u32 {
            var left: u32 = 0;
            for (args.items) |entry| {
                if (entry.count == 0) continue;

                var remaining = entry.count;
                for (0..self.stacks.len) |index| {
                    if (remaining == 0) break;
                    const stack = self.getPtr(index) orelse continue;
                    if (!std.meta.eql(stack.item, entry.item)) continue;

                    const num = @min(stack.count, remaining);
                    const patch = self.subAt(index, num).?;
                    errdefer self.putOne(.{ .add = patch });
                    if (args.buffer) |buffer|
                        try buffer.appendBounded(.{ .sub = patch });
                    remaining -= num;
                }
                left += remaining;
            }
            return left;
        }

        fn tryAdd(self: *@This(), args: Try) !u32 {
            var left: u32 = 0;
            for (args.items) |entry| {
                var remaining = entry;
                while (remaining.count > 0) {
                    const one = self.addOne(remaining) orelse break;
                    errdefer self.putOne(.{ .sub = one });
                    if (args.buffer) |buffer|
                        try buffer.appendBounded(.{ .add = one });
                    remaining.count -= one.count;
                }
                left += remaining.count;
            }
            return left;
        }

        pub fn subAt(self: *@This(), index: usize, num: u32) ?Entry {
            std.debug.assert(num > 0);
            const stack = self.getPtr(index) orelse return null;
            if (stack.count < num) return null;

            const entry = Entry.init(index, stack.item, num);
            stack.count -= num;
            if (stack.count == 0) self.stacks[index] = null;
            return entry;
        }

        pub fn useAt(self: *@This(), index: usize, output: Stack) bool {
            var patches: [len + 1]Patch = undefined;
            var buffer = std.ArrayList(Patch).initBuffer(&patches);

            const taken = self.subAt(index, 1) orelse return false;
            buffer.appendAssumeCapacity(.{ .sub = taken });
            const args: Try = .{ .buffer = &buffer, .items = &.{output} };
            const left = self.tryAdd(args) catch @panic("buffer too small");
            if (left == 0) return true;

            self.rollback(buffer.items);
            return false;
        }

        fn merge(self: *@This(), args: Stack, limit: u32) ?Entry {
            for (0..self.stacks.len) |index| {
                const stack = self.getPtr(index) orelse continue;
                if (!std.meta.eql(stack.item, args.item)) continue;
                if (stack.count >= limit) continue;

                const moved = @min(limit - stack.count, args.count);
                stack.count += moved;
                return .init(index, args.item, moved);
            }
            return null;
        }

        fn fill(self: *@This(), args: Stack, limit: u32) ?Entry {
            for (&self.stacks, 0..) |*stack, index| {
                if (stack.* != null) continue;

                const moved = @min(limit, args.count);
                stack.* = .{ .item = args.item, .count = moved };
                return .init(index, args.item, moved);
            }
            return null;
        }

        fn putOne(self: *@This(), patch: Patch) void {
            switch (patch) {
                .add => |entry| {
                    if (self.getPtr(entry.index)) |stack| {
                        std.debug.assert(std.meta.eql(entry.item, stack.item));
                        stack.count += entry.count;
                    } else {
                        self.stacks[entry.index] = .{
                            .item = entry.item,
                            .count = entry.count,
                        };
                    }
                },
                .sub => |entry| {
                    const taken = self.subAt(entry.index, entry.count).?;
                    std.debug.assert(std.meta.eql(entry.item, taken.item));
                },
            }
        }
    };
}
