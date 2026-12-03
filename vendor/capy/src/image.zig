const std = @import("std");
const backend = @import("backend.zig");
const internal = @import("internal.zig");
const Size = @import("data.zig").Size;
const DataWrapper = @import("data.zig").DataWrapper;

// TODO: use zigimg's structs instead of duplicating efforts
const Colorspace = @import("color.zig").Colorspace;

/// As of now, Capy UI only supports RGB and RGBA images
pub const ImageData = struct {
    width: u32,
    stride: u32,
    height: u32,
    /// Value pointing to the image data
    peer: backend.ImageData,
    data: []const u8,
    allocator: ?std.mem.Allocator = null,

    pub fn new(width: u32, height: u32, cs: Colorspace) !ImageData {
        const stride = width * cs.byteCount();
        const bytes = try internal.allocator.alloc(u8, stride * height);
        @memset(bytes, 0x00);
        return fromBytes(width, height, stride, cs, bytes, internal.allocator);
    }

    pub fn fromBytes(width: u32, height: u32, stride: u32, cs: Colorspace, bytes: []const u8, allocator: ?std.mem.Allocator) !ImageData {
        std.debug.assert(bytes.len >= stride * height);
        return ImageData{
            .width = width,
            .height = height,
            .stride = stride,
            .peer = if (backend.ImageData != void) try backend.ImageData.from(width, height, stride, cs, bytes) else {},
            .data = bytes,
            .allocator = allocator,
        };
    }

    // PNG decoding (zigimg) is removed in Halo's trimmed copy of Capy.
    pub fn fromFile(allocator: std.mem.Allocator, path: []const u8) !ImageData {
        _ = allocator;
        _ = path;
        return error.Unsupported;
    }

    pub fn fromBuffer(allocator: std.mem.Allocator, buf: []const u8) !ImageData {
        _ = allocator;
        _ = buf;
        return error.Unsupported;
    }

    pub fn deinit(self: *ImageData) void {
        self.peer.deinit();
        if (self.allocator) |allocator| {
            allocator.free(self.data);
        }
        self.* = undefined;
    }
};

test "ImageData.fromFile loads png" {
    var img = try ImageData.fromFile(std.testing.allocator, "assets/ziglogo.png");
    defer img.deinit();
    // ziglogo.png must have non-zero dimensions
    try std.testing.expect(img.width > 0);
    try std.testing.expect(img.height > 0);
    // Data slice must be at least width * height * bytes_per_pixel (RGBA = 4)
    try std.testing.expect(img.data.len >= img.stride * img.height);
}

test "ImageData.fromFile dimensions are consistent" {
    var img = try ImageData.fromFile(std.testing.allocator, "assets/ziglogo.png");
    defer img.deinit();
    // Stride must be at least width * 4 (RGBA)
    try std.testing.expect(img.stride >= img.width * 4);
    // Total data must cover all rows
    try std.testing.expectEqual(img.stride * img.height, @as(u32, @intCast(img.data.len)));
}

test "ImageData.fromFile returns error for missing file" {
    const result = ImageData.fromFile(std.testing.allocator, "assets/nonexistent.png");
    try std.testing.expectError(error.FileNotFound, result);
}

pub const ScalableVectorData = struct {};
