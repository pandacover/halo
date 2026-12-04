//! zig build netcheck: checks that Halo's HTTP client can reach OpenAI.
//! Prints each step before and after, so a hang shows where it stops.
const std = @import("std");
const zigai = @import("zigai");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var http: zigai.transport.StdTransport = .init(gpa, io);
    defer http.deinit();
    const t = http.transport();

    try step(gpa, io, t, .GET, "https://auth.openai.com/.well-known/jwks.json", null);
    try step(gpa, io, t, .POST, zigai.chatgpt_auth.token_endpoint, "grant_type=authorization_code&code=x");
    try step(gpa, io, t, .GET, "https://api.openai.com/v1/models", null);
    // Again on the same client, to check that a reused connection works.
    try step(gpa, io, t, .GET, "https://api.openai.com/v1/models", null);
    std.debug.print("all done\n", .{});
}

fn step(gpa: std.mem.Allocator, io: std.Io, t: zigai.transport.Transport, method: std.http.Method, url: []const u8, body: ?[]const u8) !void {
    const start = std.Io.Timestamp.now(io, .awake);
    std.debug.print("{t} {s}: sending\n", .{ method, url });
    const res = t.send(.{
        .method = method,
        .url = url,
        .headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
        .body = body,
    }) catch |err| {
        std.debug.print("  send failed: {t}\n", .{err});
        return;
    };
    defer res.close();
    std.debug.print("  status {d} after {d} ms, reading body\n", .{ res.status, ms(io, start) });
    const bytes = res.readAll(gpa, 1024 * 1024) catch |err| {
        std.debug.print("  read failed: {t}\n", .{err});
        return;
    };
    defer gpa.free(bytes);
    std.debug.print("  read {d} bytes after {d} ms\n", .{ bytes.len, ms(io, start) });
}

fn ms(io: std.Io, start: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds, std.time.ns_per_ms));
}
