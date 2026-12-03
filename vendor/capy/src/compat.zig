//! Small helpers that keep Capy's old reflection code working on Zig 0.17.
const std = @import("std");

/// Mirrors the old `std.builtin.Type.StructField` shape.
pub const Field = struct {
    name: [:0]const u8,
    type: type,
    default_value_ptr: ?*const anyopaque = null,
    is_comptime: bool = false,
    alignment: ?usize = null,

    pub inline fn defaultValue(comptime f: Field) ?f.type {
        const dp: *const f.type = @ptrCast(@alignCast(f.default_value_ptr orelse return null));
        return dp.*;
    }
};

/// Replacement for the removed `std.meta.fields` (structs and tuples).
pub inline fn fields(comptime T: type) []const Field {
    comptime {
        const info = @typeInfo(T).@"struct";
        var out: [info.field_names.len]Field = undefined;
        for (&out, info.field_names, info.field_types, info.field_attrs) |*o, n, t, a| {
            o.* = .{ .name = n, .type = t, .default_value_ptr = a.default_value_ptr, .is_comptime = a.@"comptime", .alignment = a.@"align" };
        }
        const final = out;
        return &final;
    }
}

/// Replacement for `@Type(.{ .@"struct" = ... })` with an auto layout.
pub fn Struct(comptime fs: []const Field) type {
    comptime {
        var names: [fs.len][]const u8 = undefined;
        var types: [fs.len]type = undefined;
        var attrs: [fs.len]std.builtin.Type.Struct.FieldAttributes = undefined;
        for (fs, 0..) |f, i| {
            names[i] = f.name;
            types[i] = f.type;
            attrs[i] = .{ .@"comptime" = f.is_comptime, .@"align" = f.alignment, .default_value_ptr = f.default_value_ptr };
        }
        return @Struct(.auto, null, &names, &types, &attrs);
    }
}

/// Spin-and-yield mutex. Capy has no `std.Io` handle, so `std.Io.Mutex` does not fit.
pub const Mutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    pub fn tryLock(m: *Mutex) bool {
        return m.inner.tryLock();
    }

    pub fn lock(m: *Mutex) void {
        while (!m.inner.tryLock()) std.Thread.yield() catch {};
    }

    pub fn unlock(m: *Mutex) void {
        m.inner.unlock();
    }
};

/// Simple reader-writer lock built on one atomic counter.
pub const RwLock = struct {
    const writer_bit: u32 = 1 << 31;
    state: std.atomic.Value(u32) = .init(0),

    pub fn lock(rw: *RwLock) void {
        while (rw.state.cmpxchgWeak(0, writer_bit, .acquire, .monotonic) != null) std.Thread.yield() catch {};
    }

    pub fn unlock(rw: *RwLock) void {
        rw.state.store(0, .release);
    }

    pub fn lockShared(rw: *RwLock) void {
        while (true) {
            const s = rw.state.load(.monotonic);
            if (s & writer_bit == 0 and rw.state.cmpxchgWeak(s, s + 1, .acquire, .monotonic) == null) return;
            std.Thread.yield() catch {};
        }
    }

    pub fn unlockShared(rw: *RwLock) void {
        _ = rw.state.fetchSub(1, .release);
    }
};

/// Replacement for the removed `std.time.Instant` (monotonic clock through libc).
pub const Instant = struct {
    ns: u64,

    pub fn now() error{Unsupported}!Instant {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return error.Unsupported;
        return .{ .ns = @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec)) };
    }

    pub fn since(self: Instant, earlier: Instant) u64 {
        return self.ns -| earlier.ns;
    }
};

pub fn sleep(ns: u64) void {
    var ts: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    _ = std.c.nanosleep(&ts, null);
}
