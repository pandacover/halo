//! Halo: a small desktop chat app.
//!
//! The UI is built with Gooey. Replies come from the OpenAI API through
//! zigai-sdk, streamed in by a Gooey background job. You can sign in with
//! ChatGPT to use your plan, or use an OpenAI API key.
const std = @import("std");
const builtin = @import("builtin");
const gooey = @import("gooey");
const components = @import("gooey-components");
const zigai = @import("zigai");

const siwc = zigai.chatgpt_auth;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Color = gooey.Color;
const Effects = gooey.Effects;
const Button = components.Button;
const TextInput = components.TextInput;
const TextArea = components.TextArea;
const Modal = components.Modal;
const Lucide = components.Lucide;
const log = std.log.scoped(.halo);
const WrapArea = @import("wrap_area.zig").WrapArea;
const WrapLayout = @import("wrap_area.zig").Layout;

var composer_layout: WrapLayout = .{};
var instructions_layout: WrapLayout = .{};
var thread_instruction_layout: WrapLayout = .{};
var key_layout: WrapLayout = .{};

const version = "0.1.0";
const system_prompt = "You are Halo, a helpful assistant. Keep answers clear and short.";

const thread_count_max = 24;
const message_count_max = 128;
const text_bytes_max = 64 * 1024;
const setting_bytes_max = 2048;
const title_bytes_max = 64;

const sidebar_width: f32 = 272;
/// The strip that stands in for the sidebar while it is hidden.
const rail_width: f32 = 48;
const chat_width_max: f32 = 680;
const selector_width: f32 = 440;
const selector_height: f32 = 300;

const host_id_file = "chatgpt-host-id";
const instructions_file = "instructions.txt";
const client_id_file = "chatgpt-client-id";
const creds_file = "chatgpt-auth.json";

/// Enter sends the message. Shift+Enter adds a new line.
const Send = struct {};
/// Ctrl+B (Cmd+B on macOS) shows or hides the sidebar.
const ToggleSidebar = struct {};
/// Ctrl+N (Cmd+N on macOS) starts a new thread.
const NewThread = struct {};

// ---------------------------------------------------------------- colours

const Palette = struct {
    bg: Color,
    surface: Color,
    bubble: Color,
    border: Color,
    text: Color,
    primary: Color,
    secondary: Color,
    muted: Color,
    danger: Color,
    sel: Color,
    hover: Color,
    /// Dialogs. Dark lifts them off the black page, since a dark backdrop
    /// over black does nothing.
    modal: Color,
    backdrop: Color,
    /// Gooey draws scrollbars black, which vanish on Dark. Halo draws a
    /// light thumb over them there.
    thumb: ?Color,
};

fn hex(comptime value: u24) Color {
    const r: f32 = @floatFromInt((value >> 16) & 0xff);
    const g: f32 = @floatFromInt((value >> 8) & 0xff);
    const b: f32 = @floatFromInt(value & 0xff);
    return Color.rgb(r / 255, g / 255, b / 255);
}

/// Black on white.
const light: Palette = .{
    .bg = hex(0xffffff),
    .surface = hex(0xf5f5f5),
    .bubble = hex(0xebebeb),
    .border = hex(0xe4e4e4),
    .text = hex(0x0a0a0a),
    .primary = hex(0x0a0a0a),
    .secondary = hex(0x525252),
    .muted = hex(0x737373),
    .danger = hex(0xb42318),
    .sel = hex(0xe0e0e0),
    .hover = hex(0xececec),
    .modal = hex(0xffffff),
    .backdrop = Color.rgba(0, 0, 0, 0.45),
    .thumb = null,
};

/// White on black.
const dark: Palette = .{
    .bg = hex(0x000000),
    .surface = hex(0x111111),
    .bubble = hex(0x1c1c1c),
    .border = hex(0x262626),
    .text = hex(0xfafafa),
    .primary = hex(0xfafafa),
    .secondary = hex(0xa3a3a3),
    .muted = hex(0x8a8a8a),
    .danger = hex(0xe5675f),
    .sel = hex(0x303030),
    .hover = hex(0x232323),
    .modal = hex(0x161616),
    .backdrop = Color.rgba(0, 0, 0, 0.6),
    .thumb = hex(0x8a8a8a).withAlpha(0.55),
};

fn themeOf(p: *const Palette, font_size: u16) gooey.Theme {
    return .{
        .bg = p.bg,
        .surface = p.surface,
        .overlay = p.hover,
        .primary = p.primary,
        .secondary = p.secondary,
        .accent = p.primary,
        .success = p.secondary,
        .warning = p.secondary,
        .danger = p.danger,
        .on_primary = p.bg,
        .on_danger = p.bg,
        .text = p.text,
        .subtext = p.secondary,
        .muted = p.muted,
        .border = p.border,
        // No focus ring: the composer and search fields stay quiet.
        .border_focus = p.border,
        .radius_sm = 4,
        .radius_md = 8,
        .radius_lg = 12,
        .font_size_base = font_size,
    };
}

const start_theme = themeOf(&light, 15);
var active_theme: gooey.Theme = start_theme;
var palette: *const Palette = &light;

fn rgba(color: Color) ui.ColorToken {
    return .{ .rgba = color };
}

/// A text size relative to the Font size setting (Medium is 15).
fn fs(comptime delta: i8) u16 {
    const base: i32 = active_theme.font_size_base;
    return @intCast(base + delta);
}

/// The window's size, from the last frame.
var window_width: f32 = 1200;
var window_height: f32 = 780;

// ---------------------------------------------------------------- models

const model_count_max = 32;
const model_id_max = 64;

/// One model in the selector. The list is loaded from OpenAI's models API
/// for the signed-in account or API key, so it stays current.
const Model = struct {
    id_bytes: [model_id_max]u8 = undefined,
    id_len: u8 = 0,
    name_bytes: [model_id_max]u8 = undefined,
    name_len: u8 = 0,

    fn of(model_id: []const u8) Model {
        var model: Model = .{};
        const n = @min(model_id.len, model_id_max);
        @memcpy(model.id_bytes[0..n], model_id[0..n]);
        model.id_len = @intCast(n);
        // "gpt-6.2-sol" reads as "GPT 6.2 sol".
        var rest: []const u8 = model.id_bytes[0..n];
        var out: usize = 0;
        if (std.mem.startsWith(u8, rest, "gpt-")) {
            @memcpy(model.name_bytes[0..4], "GPT ");
            out = 4;
            rest = rest[4..];
        }
        for (rest) |c| {
            if (out == model_id_max) break;
            model.name_bytes[out] = if (c == '-') ' ' else c;
            out += 1;
        }
        model.name_len = @intCast(out);
        return model;
    }

    fn id(self: *const Model) []const u8 {
        return self.id_bytes[0..self.id_len];
    }

    fn name(self: *const Model) []const u8 {
        return self.name_bytes[0..self.name_len];
    }

    fn reasoning(self: *const Model) bool {
        return reasoningModel(self.id());
    }
};

/// GPT 5 and later, and the o-series, take a reasoning effort.
fn reasoningModel(id: []const u8) bool {
    if (id.len >= 2 and id[0] == 'o' and std.ascii.isDigit(id[1])) return true;
    if (std.mem.startsWith(u8, id, "gpt-") and id.len > 4 and std.ascii.isDigit(id[4])) {
        return id[4] >= '5' or (id.len > 5 and std.ascii.isDigit(id[5]));
    }
    return false;
}

/// Keeps chat models people pick by hand: no dated snapshots, and no
/// audio, image, search, embedding or other special-purpose models.
fn chatModel(id: []const u8) bool {
    const family = std.mem.startsWith(u8, id, "gpt-") or
        (id.len >= 2 and id[0] == 'o' and std.ascii.isDigit(id[1]));
    if (!family or id.len > model_id_max) return false;
    const skip = [_][]const u8{
        "audio",    "realtime", "tts",      "transcribe", "image", "search", "embedding",
        "instruct", "codex",    "computer", "moderation", "-pro",  "oss",    "diarize",
        "-16k",     "vision",   "preview",  "healthcare", "-law",  "cyber",  "rosalind",
    };
    for (skip) |word| if (std.mem.indexOf(u8, id, word) != null) return false;
    // Dated snapshots end in a run of 4 or more digits, as in -2025-08-07 or -0613.
    var parts = std.mem.splitScalar(u8, id, '-');
    while (parts.next()) |part| {
        if (part.len >= 4 and allDigits(part)) return false;
    }
    return true;
}

fn allDigits(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Shown until the account's own list arrives, newest first. From
/// LiteLLM's OpenAI model catalog, checked 3 Dec 2026.
const fallback_models = [_][]const u8{ "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6-luna", "gpt-5.6-sol" };

var model_table: [model_count_max]Model = undefined;
var model_count: u32 = 0;

fn useFallbackModels() void {
    for (fallback_models, 0..) |id, index| model_table[index] = .of(id);
    model_count = fallback_models.len;
}

const Effort = struct { name: []const u8, hint: []const u8, value: []const u8 };

const efforts = [_]Effort{
    // Every reasoning model takes low, medium or high, so Minimal is sent as low.
    .{ .name = "Minimal", .hint = "Fastest", .value = "low" },
    .{ .name = "Low", .hint = "Faster replies", .value = "low" },
    .{ .name = "Medium", .hint = "Balanced", .value = "medium" },
    .{ .name = "High", .hint = "Thinks longer", .value = "high" },
};

// ---------------------------------------------------------------- threads

const Role = enum { user, assistant };

const Entry = struct {
    role: Role,
    start: u32,
    len: u32,
    /// Files sent with a user message, as a range of the thread's attachments.
    attach_start: u16 = 0,
    attach_count: u8 = 0,
};

const attach_pending_max = 8;
const attach_thread_max = 48;
const path_bytes_max = 512;
const image_bytes_max = 20 * 1024 * 1024;
const text_file_bytes_max = 256 * 1024;
const instruction_bytes_max = 4000;

/// A file picked from the plus menu. Halo keeps its path and reads it each
/// time the message is sent.
const Attachment = struct {
    kind: enum(u8) { image, file },
    path_bytes: [path_bytes_max]u8 = undefined,
    path_len: u16 = 0,

    fn of(kind: @FieldType(Attachment, "kind"), value: []const u8) ?Attachment {
        if (value.len > path_bytes_max) return null;
        var attachment: Attachment = .{ .kind = kind };
        @memcpy(attachment.path_bytes[0..value.len], value);
        attachment.path_len = @intCast(value.len);
        return attachment;
    }

    fn path(self: *const Attachment) []const u8 {
        return self.path_bytes[0..self.path_len];
    }

    fn name(self: *const Attachment) []const u8 {
        return std.fs.path.basename(self.path());
    }
};

fn imageType(file_path: []const u8) ?[]const u8 {
    const ext = std.fs.path.extension(file_path);
    const types = [_]struct { []const u8, []const u8 }{
        .{ ".png", "image/png" }, .{ ".jpg", "image/jpeg" },  .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" }, .{ ".webp", "image/webp" },
    };
    for (types) |entry| if (std.ascii.eqlIgnoreCase(ext, entry[0])) return entry[1];
    return null;
}

/// One thread's messages. Threads live outside `State` because the reply job
/// reads them. The job only reads entries before its own reply, and the main
/// thread only writes the reply entry while a job runs.
const Conversation = struct {
    entries: [message_count_max]Entry = undefined,
    count: u32 = 0,
    bytes: [text_bytes_max]u8 = undefined,
    used: u32 = 0,

    fn text(self: *const Conversation, entry: Entry) []const u8 {
        return self.bytes[entry.start..][0..entry.len];
    }

    fn hasRoom(self: *const Conversation, bytes: usize) bool {
        return self.count + 2 <= message_count_max and self.used + bytes < text_bytes_max;
    }

    fn push(self: *Conversation, role: Role, value: []const u8) void {
        std.debug.assert(self.count < message_count_max);
        const kept: u32 = @intCast(@min(value.len, text_bytes_max - self.used));
        @memcpy(self.bytes[self.used..][0..kept], value[0..kept]);
        self.entries[self.count] = .{ .role = role, .start = self.used, .len = kept };
        self.count += 1;
        self.used += kept;
    }

    /// Appends to the last entry, which must be the newest one in `bytes`.
    fn extendLast(self: *Conversation, value: []const u8) void {
        std.debug.assert(self.count > 0);
        const kept: u32 = @intCast(@min(value.len, text_bytes_max - self.used));
        @memcpy(self.bytes[self.used..][0..kept], value[0..kept]);
        self.entries[self.count - 1].len += kept;
        self.used += kept;
    }

    fn dropLast(self: *Conversation) void {
        std.debug.assert(self.count > 0);
        self.count -= 1;
        self.used = self.entries[self.count].start;
    }
};

const draft_bytes_max = 16 * 1024;

const Thread = struct {
    conversation: Conversation = .{},
    title_bytes: [title_bytes_max]u8 = undefined,
    title_len: u8 = 0,

    /// The reply streaming into this thread. Each thread has its own.
    reply: ?gooey.JobId = null,
    /// Stop was pressed: the UI is idle again and late words are ignored.
    stopping: bool = false,
    /// When the reply started, set on the first frame that shows it.
    started_ns: u64 = 0,
    /// How many bytes of the last reply are on screen, for smooth reveal.
    revealed: u32 = 0,
    /// The last message was not answered. Shown under it with Retry.
    failed: bool = false,
    error_bytes: [120]u8 = undefined,
    error_len: u8 = 0,
    /// The unsent composer text, kept while another thread is open.
    draft_bytes: [draft_bytes_max]u8 = undefined,
    draft_len: u32 = 0,
    /// Files sent in this thread. Entries point into this list.
    attachments: [attach_thread_max]Attachment = undefined,
    attachment_count: u16 = 0,
    /// This thread's own instruction, from the plus menu.
    instruction_bytes: [instruction_bytes_max]u8 = undefined,
    instruction_len: u16 = 0,
    /// The system message for the running reply: Halo's prompt, then the
    /// global instructions, then this thread's. Written before the reply
    /// starts and only read by it, like the conversation.
    prompt_bytes: [system_prompt.len + 2 * instruction_bytes_max + 128]u8 = undefined,
    prompt_len: u32 = 0,

    fn instruction(self: *const Thread) []const u8 {
        return self.instruction_bytes[0..self.instruction_len];
    }

    fn prompt(self: *const Thread) []const u8 {
        return self.prompt_bytes[0..self.prompt_len];
    }

    fn buildPrompt(self: *Thread, global: []const u8) void {
        var w: std.Io.Writer = .fixed(&self.prompt_bytes);
        w.writeAll(system_prompt) catch unreachable;
        const kept = global[0..@min(global.len, instruction_bytes_max)];
        if (kept.len > 0) w.print("\n\nThe user's instructions for every thread:\n{s}", .{kept}) catch unreachable;
        if (self.instruction_len > 0) w.print("\n\nThe user's instructions for this thread:\n{s}", .{self.instruction()}) catch unreachable;
        self.prompt_len = @intCast(w.end);
    }

    fn entryAttachments(self: *const Thread, entry: Entry) []const Attachment {
        return self.attachments[entry.attach_start..][0..entry.attach_count];
    }

    fn busy(self: *const Thread) bool {
        return self.reply != null and !self.stopping;
    }

    fn errorText(self: *const Thread) []const u8 {
        return self.error_bytes[0..self.error_len];
    }

    fn setError(self: *Thread, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.error_bytes, format, args) catch self.error_bytes[0..0];
        self.error_len = @intCast(text.len);
        self.failed = true;
    }

    fn draft(self: *const Thread) []const u8 {
        return self.draft_bytes[0..self.draft_len];
    }

    fn keepDraft(self: *Thread, value: []const u8) void {
        var end = @min(value.len, draft_bytes_max);
        while (end < value.len and end > 0 and (value[end] & 0xc0) == 0x80) end -= 1;
        @memcpy(self.draft_bytes[0..end], value[0..end]);
        self.draft_len = @intCast(end);
    }

    fn title(self: *const Thread) []const u8 {
        if (self.title_len == 0) return "New thread";
        return self.title_bytes[0..self.title_len];
    }

    /// Names the thread after the first line of its first message.
    fn setTitle(self: *Thread, message: []const u8) void {
        const line_end = std.mem.indexOfAny(u8, message, "\r\n") orelse message.len;
        var end = @min(line_end, title_bytes_max);
        // Do not cut a UTF-8 character in half.
        while (end < line_end and end > 0 and (message[end] & 0xc0) == 0x80) end -= 1;
        @memcpy(self.title_bytes[0..end], message[0..end]);
        self.title_len = @intCast(end);
    }
};

var threads: [thread_count_max]Thread = undefined;
var thread_count: u32 = 0;

// ---------------------------------------------------------------- settings

const Setting = struct {
    bytes: [setting_bytes_max]u8 = undefined,
    len: u32 = 0,

    fn set(self: *Setting, value: []const u8) void {
        const kept = @min(value.len, setting_bytes_max);
        @memcpy(self.bytes[0..kept], value[0..kept]);
        self.len = @intCast(kept);
    }

    fn get(self: *const Setting) ?[]const u8 {
        if (self.len == 0) return null;
        return self.bytes[0..self.len];
    }
};

/// Read by the jobs. Written on the main thread while no job uses them.
var settings: struct {
    api_key: Setting = .{},
    base_url: Setting = .{},
    data_path: Setting = .{},
} = .{};

var main_io: ?std.Io = null;
var loaded_instructions: [instruction_bytes_max]u8 = undefined;

/// One HTTP client for every reply, so replies reuse an open connection
/// instead of paying for a new secure handshake each time. `std.http.Client`
/// opens connections in a thread-safe way; each request is its own. It lives
/// until the process exits, because a reply job may still be using it then.
var http: zigai.transport.StdTransport = undefined;
var http_ready = false;

fn baseUrl(chatgpt: bool) []const u8 {
    if (chatgpt) return zigai.Client.default_base_url;
    return settings.base_url.get() orelse zigai.Client.default_base_url;
}

fn openDataDir(io: std.Io) !std.Io.Dir {
    const path = settings.data_path.get() orelse return error.NoDataDir;
    return std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
}

// ---------------------------------------------------------------- jobs

const KeyCopy = struct {
    bytes: [512]u8 = undefined,
    len: u16 = 0,

    fn of(value: ?[]const u8) KeyCopy {
        var copy: KeyCopy = .{};
        const v = value orelse return copy;
        const n = @min(v.len, copy.bytes.len);
        @memcpy(copy.bytes[0..n], v[0..n]);
        copy.len = @intCast(n);
        return copy;
    }

    fn get(self: *const KeyCopy) ?[]const u8 {
        if (self.len == 0) return null;
        return self.bytes[0..self.len];
    }
};

/// Opens a connection to the API ahead of the first message, so the first
/// reply does not wait for the secure handshake.
pub const Warm = struct {
    pub const Input = struct { chatgpt: bool };
    pub const Result = struct { unused: u8 };
    pub const posts_max: u32 = 1;

    pub fn run(input: *const Input, _: *gooey.Job(Result)) !void {
        if (!http_ready) return;
        var url_buf: [setting_bytes_max + 16]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "{s}/models", .{baseUrl(input.chatgpt)});
        const response = try http.transport().send(.{ .method = .GET, .url = url, .headers = &.{} });
        defer response.close();
        // Read the short error body so the connection goes back to the pool.
        const body = response.readAll(std.heap.smp_allocator, 64 * 1024) catch return;
        std.heap.smp_allocator.free(body);
    }
};

/// Checks a newly saved API key in the background by listing models.
pub const KeyCheck = struct {
    pub const Input = struct { key: KeyCopy };
    pub const Result = struct { unused: u8 };
    pub const posts_max: u32 = 1;

    pub fn run(input: *const Input, job: *gooey.Job(Result)) !void {
        var client = try zigai.Client.init(std.heap.smp_allocator, job.io(), .{
            .api_key = input.key.get(),
            .base_url = settings.base_url.get(),
            .transport = if (http_ready) http.transport() else null,
        });
        defer client.deinit();
        const list = try client.models().list(.{});
        list.deinit();
    }
};

const ModelCopy = struct {
    bytes: [model_id_max]u8,
    len: u8,

    fn of(model: *const Model) ModelCopy {
        return .{ .bytes = model.id_bytes, .len = model.id_len };
    }
};

/// Loads the chat models this account can use, newest first.
pub const ModelList = struct {
    pub const Input = struct { chatgpt: bool, key: KeyCopy };
    pub const Result = struct { id: ModelCopy };
    pub const posts_max: u32 = model_count_max;

    pub fn run(input: *const Input, job: *gooey.Job(Result)) !void {
        const gpa = std.heap.smp_allocator;
        const io = job.io();
        var session: ?siwc.Session = null;
        defer if (session) |*s| s.deinit();
        var dir: ?std.Io.Dir = null;
        defer if (dir) |d| d.close(io);
        if (input.chatgpt) {
            dir = try openDataDir(io);
            const creds = try siwc.Credentials.load(gpa, io, dir.?, creds_file);
            session = try siwc.Session.init(gpa, io, creds, .{
                .store = .{ .dir = dir.?, .sub_path = creds_file },
            });
        }
        var client = try zigai.Client.init(gpa, io, .{
            .api_key = if (input.chatgpt) null else input.key.get(),
            .api_key_provider = if (session) |*s| s.apiKeyProvider() else null,
            .base_url = if (input.chatgpt) null else settings.base_url.get(),
            .transport = if (http_ready) http.transport() else null,
        });
        defer client.deinit();
        const list = try client.models().list(.{});
        defer list.deinit();

        var picked: [model_count_max * 4]zigai.models.Model = undefined;
        var count: usize = 0;
        for (list.value.data) |model| {
            if (count == picked.len) break;
            if (!chatModel(model.id)) continue;
            picked[count] = model;
            count += 1;
        }
        std.mem.sort(zigai.models.Model, picked[0..count], {}, newerFirst);
        for (picked[0..@min(count, model_count_max)]) |model| {
            const entry: Model = .of(model.id);
            if (!job.post(&.{ .id = .of(&entry) })) return error.Canceled;
        }
    }

    fn newerFirst(_: void, a: zigai.models.Model, b: zigai.models.Model) bool {
        if (a.created != b.created) return a.created > b.created;
        return std.mem.lessThan(u8, a.id, b.id);
    }
};

/// Background job that streams one reply.
pub const Reply = struct {
    pub const Input = struct {
        thread: u32,
        /// How many entries of the thread to send.
        count: u32,
        model: ModelCopy,
        effort: u32,
        chatgpt: bool,
        /// A copy, so saving a new key never races a running reply.
        key: KeyCopy,
    };
    pub const Result = struct {
        len: u16,
        bytes: [1024]u8,
    };
    pub const posts_max: u32 = 16;

    const Job = gooey.Job(Result);

    pub fn run(input: *const Input, job: *Job) !void {
        const gpa = std.heap.smp_allocator;
        const io = job.io();

        var session: ?siwc.Session = null;
        defer if (session) |*s| s.deinit();
        var dir: ?std.Io.Dir = null;
        defer if (dir) |d| d.close(io);
        if (input.chatgpt) {
            dir = try openDataDir(io);
            const creds = siwc.Credentials.load(gpa, io, dir.?, creds_file) catch |err| switch (err) {
                error.FileNotFound => return error.SignInExpired,
                else => return err,
            };
            session = try siwc.Session.init(gpa, io, creds, .{
                .store = .{ .dir = dir.?, .sub_path = creds_file },
            });
        }

        var client = try zigai.Client.init(gpa, io, .{
            .api_key = if (input.chatgpt) null else input.key.get(),
            .api_key_provider = if (session) |*s| s.apiKeyProvider() else null,
            .base_url = if (input.chatgpt) null else settings.base_url.get(),
            .transport = if (http_ready) http.transport() else null,
        });
        defer client.deinit();

        const conversation = &threads[input.thread].conversation;
        var messages: std.ArrayList(zigai.chat.Message) = .empty;
        defer messages.deinit(gpa);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const thread = &threads[input.thread];
        try messages.append(gpa, .system(thread.prompt()));
        for (conversation.entries[0..input.count]) |entry| {
            const content = conversation.text(entry);
            if (entry.role == .user and entry.attach_count > 0) {
                const parts = try attachParts(arena, io, content, thread.entryAttachments(entry));
                try messages.append(gpa, .{ .role = .user, .content = .{ .parts = parts } });
                continue;
            }
            try messages.append(gpa, switch (entry.role) {
                .user => .user(content),
                .assistant => .assistant(content),
            });
        }

        const model_id = input.model.bytes[0..input.model.len];
        var stream = client.chat().completions().createStream(.{
            .model = model_id,
            .messages = messages.items,
            .reasoning_effort = if (reasoningModel(model_id)) efforts[input.effort].value else null,
        }, .{}) catch |err| return signInError(&session, err);
        defer stream.deinit();

        while (stream.next() catch |err| return signInError(&session, err)) |chunk| {
            defer chunk.deinit();
            var rest = chunk.value.text() orelse continue;
            while (rest.len > 0) {
                var result: Result = .{ .len = 0, .bytes = undefined };
                const n = @min(rest.len, result.bytes.len);
                @memcpy(result.bytes[0..n], rest[0..n]);
                result.len = @intCast(n);
                if (!job.post(&result)) return error.Canceled;
                rest = rest[n..];
            }
        }
    }

    /// The message text, then each file: images as data URLs, text files
    /// inline. A file that is gone or not text is named so the model knows.
    fn attachParts(arena: std.mem.Allocator, io: std.Io, text: []const u8, attachments: []const Attachment) ![]zigai.chat.ContentPart {
        const parts = try arena.alloc(zigai.chat.ContentPart, attachments.len + 1);
        parts[0] = .{ .text = text };
        const cwd = std.Io.Dir.cwd();
        for (attachments, parts[1..]) |*attachment, *part| {
            const name = attachment.name();
            switch (attachment.kind) {
                .image => {
                    const data = cwd.readFileAlloc(io, attachment.path(), arena, .limited(image_bytes_max)) catch {
                        part.* = .{ .text = try std.fmt.allocPrint(arena, "[Image {s} could not be read.]", .{name}) };
                        continue;
                    };
                    const mime = imageType(attachment.path()) orelse "image/png";
                    const encoder = std.base64.standard.Encoder;
                    const prefix = try std.fmt.allocPrint(arena, "data:{s};base64,", .{mime});
                    const url = try arena.alloc(u8, prefix.len + encoder.calcSize(data.len));
                    @memcpy(url[0..prefix.len], prefix);
                    _ = encoder.encode(url[prefix.len..], data);
                    part.* = .{ .image_url = .{ .url = url } };
                },
                .file => {
                    const data = cwd.readFileAlloc(io, attachment.path(), arena, .limited(text_file_bytes_max)) catch |err| {
                        const why = if (err == error.StreamTooLong) "is too large to send" else "could not be read";
                        part.* = .{ .text = try std.fmt.allocPrint(arena, "[File {s} {s}.]", .{ name, why }) };
                        continue;
                    };
                    part.* = .{ .text = if (std.unicode.utf8ValidateSlice(data))
                        try std.fmt.allocPrint(arena, "File {s}:\n```\n{s}\n```", .{ name, data })
                    else
                        try std.fmt.allocPrint(arena, "[File {s} is not a text file, so Halo could not send it.]", .{name}) };
                },
            }
        }
        return parts;
    }

    /// Reports dead ChatGPT tokens as `SignInExpired` so the app can sign out.
    fn signInError(session: *?siwc.Session, err: anyerror) anyerror {
        if (session.*) |*s| if (s.lastError()) |e| if (siwc.isTerminal(e)) return error.SignInExpired;
        return err;
    }
};

/// Background job for "Sign in with ChatGPT". It posts the sign-in URL, opens
/// it in the browser, waits for the redirect, and saves the tokens.
pub const SignIn = struct {
    pub const Input = struct { unused: u8 = 0 };
    pub const Result = struct {
        kind: enum(u8) { url, finishing, email },
        len: u16,
        bytes: [2048]u8,
    };
    pub const posts_max: u32 = 3;

    const Job = gooey.Job(Result);

    pub fn run(_: *const Input, job: *Job) !void {
        const gpa = std.heap.smp_allocator;
        const io = job.io();
        var dir = try openDataDir(io);
        defer dir.close(io);

        // This machine's id and the app id OpenAI issued are kept forever, so
        // later sign-ins reuse them instead of registering again.
        var host_buf: [64]u8 = undefined;
        const host_id = dir.readFile(io, host_id_file, &host_buf) catch |err| switch (err) {
            error.FileNotFound => blk: {
                const id = siwc.newHostId(io);
                try dir.writeFile(io, .{ .sub_path = host_id_file, .data = &id });
                @memcpy(host_buf[0..id.len], &id);
                break :blk host_buf[0..id.len];
            },
            else => return err,
        };
        var id_buf: [256]u8 = undefined;
        const client_id: ?[]const u8 = dir.readFile(io, client_id_file, &id_buf) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };

        // Listen before opening the browser.
        var server = try siwc.CallbackServer.listen(io, siwc.default_port);
        defer server.deinit(io);
        var sign_in = try siwc.SignIn.init(gpa, io, .{
            .client_id = client_id,
            .app_name = "Halo",
            .host_id = host_id,
        });
        defer sign_in.deinit();
        if (!postText(job, .url, sign_in.url)) return error.Canceled;
        openBrowser(gpa, io, sign_in.url) catch {};

        // While the user reads OpenAI's page, open a connection to the
        // sign-in server, so finishing does not wait for one.
        var warm = io.concurrent(warmAuth, .{}) catch null;
        defer if (warm) |*w| w.cancel(io);

        var callback = try waitForCallback(&server, io, &sign_in);
        const finish_start = std.Io.Timestamp.now(io, .awake);
        log.info("sign-in: callback received, exchanging the code", .{});
        defer callback.deinit(gpa);
        if (client_id == null) try dir.writeFile(io, .{ .sub_path = client_id_file, .data = callback.client_id });
        if (!postText(job, .finishing, "")) return error.Canceled;

        if (warm) |*w| {
            w.await(io);
            warm = null;
        }
        log.info("sign-in: connection ready after {d} ms", .{msSince(io, finish_start)});
        var own: zigai.transport.StdTransport = .init(gpa, io);
        defer own.deinit();
        const transport = if (http_ready) http.transport() else own.transport();
        var creds = sign_in.exchange(io, transport, &callback, .{}) catch |err| {
            log.err("sign-in: exchange failed after {d} ms: {t}", .{ msSince(io, finish_start), err });
            return err;
        };
        defer creds.deinit(gpa);
        log.info("sign-in: exchange done after {d} ms", .{msSince(io, finish_start)});
        try creds.save(gpa, io, dir, creds_file);
        log.info("sign-in: saved after {d} ms", .{msSince(io, finish_start)});
        _ = postText(job, .email, creds.email orelse "");
    }

    /// Fetches OpenAI's signing keys through the shared client, which leaves
    /// an open connection to auth.openai.com in its pool.
    fn warmAuth() void {
        if (!http_ready) return;
        const start = std.Io.Timestamp.now(main_io.?, .awake);
        const response = http.transport().send(.{
            .method = .GET,
            .url = zigai.chatgpt_auth.auth_base_url ++ "/.well-known/jwks.json",
            .headers = &.{},
        }) catch |err| {
            log.warn("sign-in: warming the connection failed: {t}", .{err});
            return;
        };
        defer response.close();
        const body = response.readAll(std.heap.smp_allocator, 256 * 1024) catch return;
        std.heap.smp_allocator.free(body);
        log.info("sign-in: connection warmed in {d} ms", .{msSince(main_io.?, start)});
    }

    fn postText(job: *Job, kind: @FieldType(Result, "kind"), value: []const u8) bool {
        var result: Result = .{ .kind = kind, .len = 0, .bytes = undefined };
        const n = @min(value.len, result.bytes.len);
        @memcpy(result.bytes[0..n], value[0..n]);
        result.len = @intCast(n);
        return job.post(&result);
    }
};

/// Waits for the browser to come back to 127.0.0.1 with the sign-in code.
/// Like zigai's CallbackServer.wait, but it works on Windows, where Zig's
/// threaded Io cannot read a socket with a deadline. It has no overall
/// deadline: the user can cancel the sign-in from Settings.
fn waitForCallback(server: *siwc.CallbackServer, io: std.Io, sign_in: *const siwc.SignIn) !siwc.Callback {
    while (true) {
        const stream = try server.server.accept(io);
        defer stream.close(io);

        var head_buf: [8192]u8 = undefined;
        // Browsers may open spare connections that never send a request,
        // so each read has its own time limit.
        const head = readHead(io, stream, &head_buf, .fromSeconds(10)) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        var write_buf: [512]u8 = undefined;
        var writer = stream.writer(io, &write_buf);
        const w = &writer.interface;

        const line_end = std.mem.findScalar(u8, head, '\n') orelse head.len;
        var parts = std.mem.tokenizeScalar(u8, std.mem.trim(u8, head[0..line_end], "\r\n"), ' ');
        const method = parts.next() orelse "";
        const target = parts.next() orelse "";
        const path, const query = std.mem.cutScalar(u8, target, '?') orelse .{ target, "" };
        if (!std.mem.eql(u8, method, "GET") or !std.mem.eql(u8, path, siwc.callback_path)) {
            respond(w, "404 Not Found", "Not found.");
            continue;
        }
        if (sign_in.handleCallback(query)) |callback| {
            respond(w, "200 OK", "Signed in to Halo. You can close this window.");
            return callback;
        } else |err| switch (err) {
            // Not from this sign-in: ignore it and keep waiting.
            error.StateMismatch => respond(w, "400 Bad Request", "Invalid sign-in request."),
            error.OutOfMemory, error.Canceled => return err,
            else => {
                respond(w, "400 Bad Request", "Sign-in failed. You can close this window and try again in Halo.");
                return err;
            },
        }
    }
}

const HeadEvent = union(enum) {
    read: anyerror![]u8,
    timer: std.Io.Cancelable!void,
};

/// Reads a request head, giving up after `limit`. The read and a timer
/// race, and the loser is cancelled.
fn readHead(io: std.Io, stream: std.Io.net.Stream, buf: []u8, limit: std.Io.Duration) anyerror![]u8 {
    var events: [2]HeadEvent = undefined;
    var select: std.Io.Select(HeadEvent) = .init(io, &events);
    // Without threads to spare, read with no time limit.
    select.concurrent(.read, readHeadBlocking, .{ io, stream, buf }) catch return readHeadBlocking(io, stream, buf);
    select.concurrent(.timer, sleepFor, .{ io, limit }) catch {
        // No timer available: wait for the read alone.
        const first = try select.await();
        return first.read;
    };
    const first = select.await() catch |err| {
        while (select.cancel()) |_| {}
        return err;
    };
    while (select.cancel()) |_| {}
    return switch (first) {
        .read => |result| result,
        .timer => error.Timeout,
    };
}

fn readHeadBlocking(io: std.Io, stream: std.Io.net.Stream, buf: []u8) anyerror![]u8 {
    var len: usize = 0;
    while (std.mem.find(u8, buf[0..len], "\r\n\r\n") == null) {
        if (len == buf.len) return error.HeadTooLarge;
        var data = [_][]u8{buf[len..]};
        const result = try io.operate(.{ .net_read = .{
            .socket_handle = stream.socket.handle,
            .data = &data,
        } });
        const n = (try result.net_read).data_len;
        if (n == 0) return error.EndOfStream;
        len += n;
    }
    return buf[0..len];
}

fn sleepFor(io: std.Io, duration: std.Io.Duration) std.Io.Cancelable!void {
    return io.sleep(duration, .awake);
}

fn respond(w: *std.Io.Writer, status: []const u8, text: []const u8) void {
    w.print("HTTP/1.1 {s}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, text.len, text }) catch return;
    w.flush() catch {};
}

fn msSince(io: std.Io, start: std.Io.Timestamp) i64 {
    const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake));
    return @intCast(@divTrunc(elapsed.nanoseconds, std.time.ns_per_ms));
}

fn openBrowser(gpa: std.mem.Allocator, io: std.Io, url: []const u8) !void {
    const result = switch (builtin.os.tag) {
        .macos => try std.process.run(gpa, io, .{ .argv = &.{ "open", url } }),
        .windows => try std.process.run(gpa, io, .{ .argv = &.{ "rundll32", "url.dll,FileProtocolHandler", url } }),
        else => return error.Unsupported,
    };
    gpa.free(result.stdout);
    gpa.free(result.stderr);
}

// ---------------------------------------------------------------- state

const ThemeMode = enum(u32) { system, light, dark };
const FontSize = enum(u32) { small, medium, large };
const Page = enum(u32) { general, appearance, instructions, models, api_keys, about };
const Auth = enum { signed_out, signing_in, signed_in };

pub const State = struct {
    draft: []const u8 = "",
    search: []const u8 = "",
    key_draft: []const u8 = "",

    active: u32 = 0,

    /// The selected model's id. Kept by id so a refreshed list keeps it.
    model: ModelCopy = .{ .bytes = undefined, .len = 0 },
    model_list: ?gooey.JobId = null,
    incoming: [model_count_max]Model = undefined,
    incoming_count: u32 = 0,
    effort: u32 = 2,
    selector_open: bool = false,

    settings_open: bool = false,
    page: Page = .appearance,
    theme_mode: ThemeMode = .system,
    font_size: FontSize = .medium,
    sidebar_shown: bool = true,

    auth: Auth = .signed_out,
    sign_in: ?gooey.JobId = null,
    sign_in_step: SignInStep = .opening,
    sign_in_url: Setting = .{},
    /// Bound to the read-only link box, so the link can be copied.
    sign_in_link: []const u8 = "",
    email: Setting = .{},

    key_check: ?gooey.JobId = null,
    key_state: KeyState = .none,
    previous_key: Setting = .{},

    status_bytes: [160]u8 = undefined,
    status_len: u32 = 0,

    /// Global instructions, edited in Settings and saved to the data folder.
    instructions: []const u8 = "",
    /// The thread instruction being edited in its modal.
    instruction_draft: []const u8 = "",
    instruction_open: bool = false,
    plus_open: bool = false,
    /// Files picked for the next message, shown above the composer.
    pending: [attach_pending_max]Attachment = undefined,
    pending_count: u32 = 0,

    pub fn onInit(self: *State, init: gooey.Init, effects: *Effects) void {
        main_io = init.io;
        allowAsync(init.io);
        http = .init(std.heap.smp_allocator, init.io);
        http_ready = true;
        if (init.environ.get("OPENAI_API_KEY")) |key| settings.api_key.set(key);
        if (init.environ.get("OPENAI_BASE_URL")) |url| settings.base_url.set(url);
        useFallbackModels();
        self.model = .of(&model_table[0]);
        if (init.environ.get("HALO_MODEL")) |id| self.model = .of(&Model.of(id));
        setDataPath(init.environ);
        self.loadAccount(init.io);
        self.loadInstructions(init.io);
        threads[0] = .{};
        thread_count = 1;
        self.applyTheme(effects);
        self.warm(effects);
        self.loadModels(effects);
    }

    /// Fetches the account's models in the background. The current list
    /// stays until the new one is complete.
    fn loadModels(self: *State, effects: *Effects) void {
        if (!self.canSend()) return;
        if (self.model_list) |id| effects.cancelJob(id);
        self.incoming_count = 0;
        self.model_list = effects.spawn(ModelList, &.{
            .chatgpt = self.auth == .signed_in,
            .key = .of(settings.api_key.get()),
        }, .{
            .on_result = effects.handler(State.onModel),
            .on_done = effects.handler(State.onModelsDone),
        }) catch null;
    }

    pub fn onModel(self: *State, effects: *Effects) void {
        if (!sameJob(effects.jobId(), self.model_list)) return;
        const result = effects.jobResult(ModelList).?;
        if (self.incoming_count == model_count_max) return;
        self.incoming[self.incoming_count] = .of(result.id.bytes[0..result.id.len]);
        self.incoming_count += 1;
    }

    pub fn onModelsDone(self: *State, effects: *Effects) void {
        if (!sameJob(effects.jobId(), self.model_list)) return;
        self.model_list = null;
        if (effects.jobDone().?.outcome != .finished or self.incoming_count == 0) return;
        const had = self.modelIndex() != null;
        @memcpy(model_table[0..self.incoming_count], self.incoming[0..self.incoming_count]);
        model_count = self.incoming_count;
        // A model the account cannot use falls back to its newest one.
        if (!had or self.modelIndex() == null) self.model = .of(&model_table[0]);
    }

    fn modelIndex(self: *const State) ?u32 {
        for (model_table[0..model_count], 0..) |*model, index| {
            if (std.mem.eql(u8, model.id(), self.model.bytes[0..self.model.len])) return @intCast(index);
        }
        return null;
    }

    fn modelName(self: *const State) []const u8 {
        if (self.modelIndex()) |index| return model_table[index].name();
        return self.model.bytes[0..self.model.len];
    }

    fn loadAccount(self: *State, io: std.Io) void {
        const gpa = std.heap.smp_allocator;
        var dir = openDataDir(io) catch return;
        defer dir.close(io);
        var creds = siwc.Credentials.load(gpa, io, dir, creds_file) catch return;
        defer creds.deinit(gpa);
        self.auth = .signed_in;
        self.email.set(creds.email orelse "");
    }

    fn loadInstructions(self: *State, io: std.Io) void {
        var dir = openDataDir(io) catch return;
        defer dir.close(io);
        self.instructions = dir.readFile(io, instructions_file, &loaded_instructions) catch return;
    }

    fn saveInstructions(self: *State) void {
        const io = main_io orelse return;
        var dir = openDataDir(io) catch return;
        defer dir.close(io);
        const value = std.mem.trim(u8, self.instructions, " \t\r\n");
        if (value.len == 0) {
            dir.deleteFile(io, instructions_file) catch {};
            return;
        }
        dir.writeFile(io, .{ .sub_path = instructions_file, .data = value[0..@min(value.len, instruction_bytes_max)] }) catch
            self.setStatus("Halo could not save your instructions.", .{});
    }

    fn canSend(self: *const State) bool {
        return self.auth == .signed_in or settings.api_key.len > 0;
    }

    /// Opens a connection in the background so the next reply starts sooner.
    fn warm(self: *State, effects: *Effects) void {
        if (!self.canSend()) return;
        _ = effects.spawn(Warm, &.{ .chatgpt = self.auth == .signed_in }, .{
            .on_done = effects.handler(State.onWarmDone),
        }) catch {};
    }

    pub fn onWarmDone(_: *State) void {}

    // ---- threads

    pub fn newThread(self: *State, effects: *Effects) void {
        focusComposer(effects);
        if (threads[self.active].conversation.count == 0) return;
        if (thread_count == thread_count_max) {
            return self.setStatus("You have reached {d} threads. Restart Halo to clear them.", .{thread_count_max});
        }
        threads[thread_count] = .{};
        self.switchTo(thread_count);
        thread_count += 1;
        self.warm(effects);
    }

    pub fn openThread(self: *State, index: u32, effects: *Effects) void {
        std.debug.assert(index < thread_count);
        self.switchTo(index);
        focusComposer(effects);
    }

    /// Keeps the open thread's draft and shows the other thread's.
    fn switchTo(self: *State, index: u32) void {
        if (index == self.active) return;
        threads[self.active].keepDraft(self.draft);
        self.active = index;
        self.draft = threads[index].draft();
        self.status_len = 0;
    }

    // ---- sending

    pub fn send(self: *State, effects: *Effects) void {
        const thread = &threads[self.active];
        if (thread.reply != null) return;
        const text = std.mem.trim(u8, self.draft, " \t\r\n");
        if (text.len == 0 and self.pending_count == 0) return;
        if (!self.canSend()) {
            return self.setStatus("Sign in with ChatGPT or add an API key in Settings to start chatting.", .{});
        }
        const conversation = &thread.conversation;
        if (!conversation.hasRoom(text.len) or thread.attachment_count + self.pending_count > attach_thread_max) {
            return self.setStatus("This thread is full. Start a new one.", .{});
        }

        // Optimistic: the message shows and the composer clears right away.
        if (conversation.count == 0) thread.setTitle(if (text.len > 0) text else self.pending[0].name());
        conversation.push(.user, text);
        const entry = &conversation.entries[conversation.count - 1];
        entry.attach_start = thread.attachment_count;
        entry.attach_count = @intCast(self.pending_count);
        @memcpy(thread.attachments[thread.attachment_count..][0..self.pending_count], self.pending[0..self.pending_count]);
        thread.attachment_count += @intCast(self.pending_count);
        self.pending_count = 0;
        self.draft = "";
        thread.draft_len = 0;
        self.status_len = 0;
        self.startReply(self.active, effects);
    }

    /// Sends the thread's last message again after a failure.
    pub fn retry(self: *State, effects: *Effects) void {
        const thread = &threads[self.active];
        if (thread.reply != null or !thread.failed) return;
        if (!self.canSend()) {
            return self.setStatus("Sign in with ChatGPT or add an API key in Settings to start chatting.", .{});
        }
        self.startReply(self.active, effects);
    }

    /// Asks for a reply to everything in the thread so far.
    fn startReply(self: *State, index: u32, effects: *Effects) void {
        const thread = &threads[index];
        const conversation = &thread.conversation;
        std.debug.assert(conversation.count > 0);
        std.debug.assert(conversation.entries[conversation.count - 1].role == .user);
        const sent = conversation.count;
        thread.buildPrompt(self.instructions);
        conversation.push(.assistant, "");
        thread.failed = false;
        thread.stopping = false;
        thread.started_ns = 0;
        thread.revealed = 0;
        thread.reply = effects.spawn(Reply, &.{
            .thread = index,
            .count = sent,
            .model = self.model,
            .effort = self.effort,
            .chatgpt = self.auth == .signed_in,
            .key = .of(settings.api_key.get()),
        }, .{
            .on_result = effects.handler(State.onChunk),
            .on_done = effects.handler(State.onDone),
        }) catch |err| switch (err) {
            error.JobBusy => {
                conversation.dropLast();
                thread.setError("Too many replies are running. Try again when one finishes.", .{});
                return;
            },
        };
    }

    pub fn stop(self: *State, effects: *Effects) void {
        const thread = &threads[self.active];
        const id = thread.reply orelse return;
        // Optimistic: the composer is ready again before the job confirms.
        thread.stopping = true;
        effects.cancelJob(id);
    }

    fn sameJob(a: ?gooey.JobId, b: ?gooey.JobId) bool {
        const x = a orelse return false;
        const y = b orelse return false;
        return x.slot == y.slot and x.generation == y.generation;
    }

    fn threadOf(id: ?gooey.JobId) ?*Thread {
        const job = id orelse return null;
        for (threads[0..thread_count]) |*thread| {
            const reply = thread.reply orelse continue;
            if (reply.slot == job.slot and reply.generation == job.generation) return thread;
        }
        return null;
    }

    pub fn onChunk(_: *State, effects: *Effects) void {
        const thread = threadOf(effects.jobId()) orelse return;
        if (thread.stopping) return;
        const chunk = effects.jobResult(Reply).?;
        thread.conversation.extendLast(chunk.bytes[0..chunk.len]);
    }

    pub fn onDone(self: *State, effects: *Effects) void {
        const thread = threadOf(effects.jobId()) orelse return;
        thread.reply = null;
        const conversation = &thread.conversation;
        const partial = conversation.entries[conversation.count - 1].len > 0;
        if (thread.stopping) {
            // Keep what arrived before Stop; drop the empty reply.
            thread.stopping = false;
            thread.revealed = std.math.maxInt(u32);
            if (!partial) conversation.dropLast();
            return;
        }
        switch (effects.jobDone().?.outcome) {
            .finished => {},
            .cancelled => if (!partial) conversation.dropLast(),
            .failed => |err| {
                // Keep the user's message and offer Retry right under it.
                conversation.dropLast();
                if (err == error.SignInExpired) {
                    self.signOut();
                    thread.setError("Your ChatGPT sign-in expired. Sign in again in Settings.", .{});
                } else if (err == error.PlanUsageNotGranted) {
                    thread.setError("Your ChatGPT plan does not allow this app yet.", .{});
                } else if (err == error.Authentication) {
                    thread.setError("The API key was rejected. Check it in Settings.", .{});
                } else if (err == error.ApiConnection) {
                    thread.setError("Could not reach OpenAI. Check your connection.", .{});
                } else {
                    thread.setError("Not sent: {t}", .{err});
                }
            },
        }
    }

    // ---- selector

    pub fn toggleSelector(self: *State) void {
        self.selector_open = !self.selector_open;
    }

    pub fn closeSelector(self: *State) void {
        self.selector_open = false;
    }

    pub fn keepOpen(_: *State, effects: *Effects) void {
        effects.stopPropagation();
    }

    pub fn selectModel(self: *State, index: u32, effects: *Effects) void {
        std.debug.assert(index < model_count);
        self.model = .of(&model_table[index]);
        effects.stopPropagation();
    }

    pub fn selectEffort(self: *State, index: u32, effects: *Effects) void {
        std.debug.assert(index < efforts.len);
        self.effort = index;
        effects.stopPropagation();
    }

    // ---- settings

    pub fn openSettings(self: *State) void {
        self.settings_open = true;
        self.selector_open = false;
    }

    pub fn closeSettings(self: *State) void {
        self.settings_open = false;
        if (self.page == .instructions) self.saveInstructions();
    }

    pub fn openPage(self: *State, page: u32) void {
        if (self.page == .instructions) self.saveInstructions();
        self.page = @fromBackingInt(@intCast(page));
    }

    // ---- plus menu, attachments and thread instructions

    pub fn togglePlus(self: *State) void {
        self.plus_open = !self.plus_open;
        self.selector_open = false;
    }

    pub fn closePlus(self: *State) void {
        self.plus_open = false;
    }

    pub fn addImages(self: *State, effects: *Effects) void {
        self.pickFiles(effects, effects.handler(State.onImagesPicked));
    }

    pub fn addFiles(self: *State, effects: *Effects) void {
        self.pickFiles(effects, effects.handler(State.onFilesPicked));
    }

    fn pickFiles(self: *State, effects: *Effects, on_complete: gooey.Handler) void {
        self.plus_open = false;
        effects.stopPropagation();
        if (self.pending_count == attach_pending_max) {
            return self.setStatus("You can add up to {d} files to one message.", .{attach_pending_max});
        }
        effects.openFileDialog(.{
            .kind = .{ .open = .{ .files = true, .directories = false, .multiple = true } },
            .on_complete = on_complete,
        }) catch self.setStatus("A file dialog is already open.", .{});
    }

    pub fn onImagesPicked(self: *State, effects: *Effects) void {
        self.addPicked(effects, .image);
    }

    pub fn onFilesPicked(self: *State, effects: *Effects) void {
        self.addPicked(effects, .file);
    }

    fn addPicked(self: *State, effects: *Effects, kind: @FieldType(Attachment, "kind")) void {
        const completion = effects.completionEvent() orelse return;
        const paths = switch (completion.outcome) {
            .file_selected => |paths| paths,
            .cancelled => return,
            .failed => return self.setStatus("The file dialog failed.", .{}),
        };
        var skipped: u32 = 0;
        var it = paths.iterator();
        while (it.next()) |file_path| {
            // Images the model cannot take are sent as files instead.
            const actual = if (kind == .image and imageType(file_path) == null) .file else kind;
            if (actual != kind) skipped += 1;
            if (self.pending_count == attach_pending_max) {
                self.setStatus("You can add up to {d} files to one message.", .{attach_pending_max});
                break;
            }
            const attachment = Attachment.of(actual, file_path) orelse continue;
            self.pending[self.pending_count] = attachment;
            self.pending_count += 1;
        }
        if (skipped > 0) self.setStatus("Only PNG, JPEG, GIF and WebP go as images. Other files are added as files.", .{});
        focusComposer(effects);
    }

    pub fn removePending(self: *State, index: u32, effects: *Effects) void {
        if (index >= self.pending_count) return;
        std.mem.copyForwards(Attachment, self.pending[index .. self.pending_count - 1], self.pending[index + 1 .. self.pending_count]);
        self.pending_count -= 1;
        effects.stopPropagation();
    }

    pub fn openInstruction(self: *State, effects: *Effects) void {
        self.plus_open = false;
        self.instruction_open = true;
        self.instruction_draft = threads[self.active].instruction();
        effects.stopPropagation();
    }

    pub fn saveInstruction(self: *State, effects: *Effects) void {
        const thread = &threads[self.active];
        const value = std.mem.trim(u8, self.instruction_draft, " \t\r\n");
        var end = @min(value.len, instruction_bytes_max);
        while (end < value.len and end > 0 and (value[end] & 0xc0) == 0x80) end -= 1;
        @memcpy(thread.instruction_bytes[0..end], value[0..end]);
        thread.instruction_len = @intCast(end);
        self.instruction_open = false;
        focusComposer(effects);
    }

    pub fn closeInstruction(self: *State, effects: *Effects) void {
        self.instruction_open = false;
        focusComposer(effects);
    }

    pub fn setThemeMode(self: *State, mode: u32, effects: *Effects) void {
        self.theme_mode = @fromBackingInt(@intCast(mode));
        self.applyTheme(effects);
    }

    pub fn setFontSize(self: *State, size: u32, effects: *Effects) void {
        self.font_size = @fromBackingInt(@intCast(size));
        self.applyTheme(effects);
    }

    pub fn setSidebar(self: *State, shown: u32) void {
        self.sidebar_shown = shown == 0;
    }

    pub fn toggleSidebar(self: *State) void {
        self.sidebar_shown = !self.sidebar_shown;
    }

    /// Gooey cannot read the system appearance yet, so System uses Light.
    fn applyTheme(self: *State, effects: *Effects) void {
        palette = if (self.theme_mode == .dark) &dark else &light;
        active_theme = themeOf(palette, self.baseSize());
        effects.setTheme(&active_theme);
    }

    fn baseSize(self: *const State) u16 {
        return switch (self.font_size) {
            .small => 14,
            .medium => 15,
            .large => 17,
        };
    }

    /// Optimistic: the key is used at once and checked in the background.
    pub fn saveKey(self: *State, effects: *Effects) void {
        const key = std.mem.trim(u8, self.key_draft, " \t\r\n");
        if (key.len == 0) return;
        self.previous_key = settings.api_key;
        settings.api_key.set(key);
        self.key_draft = "";
        self.key_state = .checking;
        if (self.key_check) |id| effects.cancelJob(id);
        self.key_check = effects.spawn(KeyCheck, &.{ .key = .of(key) }, .{
            .on_done = effects.handler(State.onKeyChecked),
        }) catch null;
        if (self.key_check == null) self.key_state = .none;
        self.warm(effects);
        self.loadModels(effects);
    }

    pub fn onKeyChecked(self: *State, effects: *Effects) void {
        self.key_check = null;
        self.key_state = switch (effects.jobDone().?.outcome) {
            .finished => .ok,
            .cancelled => self.key_state,
            .failed => |err| if (err == error.Authentication) .rejected else .unchecked,
        };
    }

    pub fn undoKey(self: *State) void {
        settings.api_key = self.previous_key;
        self.previous_key.len = 0;
        self.key_state = .none;
    }

    pub fn clearKey(self: *State) void {
        settings.api_key.len = 0;
        self.key_state = .none;
    }

    // ---- ChatGPT sign-in

    pub fn startSignIn(self: *State, effects: *Effects) void {
        if (self.sign_in != null or self.auth == .signed_in) return;
        self.sign_in = effects.spawn(SignIn, &.{}, .{
            .on_result = effects.handler(State.onSignInResult),
            .on_done = effects.handler(State.onSignInDone),
        }) catch return self.setStatus("Halo is busy. Try again in a moment.", .{});
        self.auth = .signing_in;
        self.sign_in_step = .opening;
        self.sign_in_url.len = 0;
        self.status_len = 0;
    }

    pub fn cancelSignIn(self: *State, effects: *Effects) void {
        const id = self.sign_in orelse return;
        // Optimistic: back to signed out at once.
        self.auth = .signed_out;
        effects.cancelJob(id);
    }

    pub fn onSignInResult(self: *State, effects: *Effects) void {
        const result = effects.jobResult(SignIn).?;
        const value = result.bytes[0..result.len];
        switch (result.kind) {
            .url => {
                self.sign_in_url.set(value);
                self.sign_in_step = .waiting;
            },
            .finishing => self.sign_in_step = .finishing,
            .email => self.email.set(value),
        }
    }

    pub fn onSignInDone(self: *State, effects: *Effects) void {
        self.sign_in = null;
        switch (effects.jobDone().?.outcome) {
            .finished => {
                self.auth = .signed_in;
                self.warm(effects);
                self.loadModels(effects);
            },
            .cancelled => self.auth = .signed_out,
            .failed => |err| {
                self.auth = .signed_out;
                if (err == error.PlanUsageNotGranted) {
                    self.setStatus("Your ChatGPT plan does not allow this app yet.", .{});
                } else {
                    self.setStatus("Sign-in failed: {t}", .{err});
                }
            },
        }
    }

    pub fn signOut(self: *State) void {
        self.auth = .signed_out;
        self.email.len = 0;
        const io = main_io orelse return;
        var dir = openDataDir(io) catch return;
        defer dir.close(io);
        // Keep the host id and client id so the next sign-in reuses them.
        // Replies already running keep their own copy of the tokens.
        dir.deleteFile(io, creds_file) catch {};
    }

    fn setStatus(self: *State, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.status_bytes, format, args) catch self.status_bytes[0..0];
        self.status_len = @intCast(text.len);
    }

    fn status(self: *const State) []const u8 {
        return self.status_bytes[0..self.status_len];
    }
};

const SignInStep = enum { opening, waiting, finishing };
const KeyState = enum { none, checking, ok, rejected, unchecked };

/// The composer's id, recorded while rendering so handlers can focus it.
var composer_id: ?gooey.ElementId = null;

/// Gooey keeps two threaded tasks per job slot running for the whole app,
/// which fills std's default async limit (one less than the CPU count) on
/// many machines. Past the limit `io.async` runs inline, so connecting to a
/// host tries each address one after another, and an unreachable IPv6
/// address stalls sign-in for minutes on Windows. Raising the limit lets
/// the connection attempts race as std intends.
fn allowAsync(io: std.Io) void {
    const single = std.Io.Threaded.global_single_threaded;
    if (io.vtable != single.io().vtable) return;
    const threaded: *std.Io.Threaded = @ptrCast(@alignCast(io.userdata));
    if (threaded == single) return;
    threaded.setAsyncLimit(.limited(256));
}

fn focusComposer(effects: *Effects) void {
    if (composer_id) |id| effects.focus(id);
}

/// Where Halo keeps the ChatGPT sign-in files.
fn setDataPath(environ: *const std.process.Environ.Map) void {
    var buf: [setting_bytes_max]u8 = undefined;
    const path = switch (builtin.os.tag) {
        .macos => if (environ.get("HOME")) |home|
            std.fmt.bufPrint(&buf, "{s}/Library/Application Support/Halo", .{home}) catch return
        else
            return,
        .windows => if (environ.get("APPDATA")) |appdata|
            std.fmt.bufPrint(&buf, "{s}\\Halo", .{appdata}) catch return
        else
            return,
        else => return,
    };
    settings.data_path.set(path);
}

const limits = blk: {
    var value = gooey.ResourceLimits.standard;
    value.build.text_bytes_frame_max = 256 * 1024;
    break :blk value;
};

const TextCommand = gooey.actions.TextCommand;

pub const App = gooey.App(State, render, .{
    .title = "Halo",
    .width = 1200,
    .height = 780,
    .min_width = 720,
    .min_height = 480,
    .limits = limits,
    .theme = &start_theme,
    .jobs = &.{ Reply, SignIn, Warm, KeyCheck, ModelList },
    .on_init = State.onInit,
    .keymap = gooey.keymaps.text_default ++ &[_]gooey.keymaps.Binding{
        .{ .keys = "enter", .action = ui.action(Send), .key_context = composer_context },
        .{ .keys = "secondary-b", .action = ui.action(ToggleSidebar) },
        .{ .keys = "secondary-n", .action = ui.action(NewThread) },
        .{
            .keys = "shift-enter",
            .action = ui.action(TextCommand),
            .arg = @backingInt(TextCommand.newline),
            .key_context = gooey.keymaps.context_area,
        },
    },
});

pub const main = App.main;

// ---------------------------------------------------------------- icons

const Icon = struct {
    svg: []const u8,
    tone: enum { text, secondary, muted, danger },
    filled: bool = false,

    fn paint(self: *const Icon, painter: *ui.Painter) void {
        const color = switch (self.tone) {
            .text => palette.text,
            .secondary => palette.secondary,
            .muted => palette.muted,
            .danger => palette.danger,
        };
        painter.svg(self.svg, painter.bounds, .{
            .fill = if (self.filled) color else null,
            .stroke = color,
            .stroke_width = 2,
        });
    }
};

const icon_search: Icon = .{ .svg = Lucide.search, .tone = .muted };
const icon_plus: Icon = .{ .svg = Lucide.plus, .tone = .secondary };
const icon_enter: Icon = .{ .svg = Lucide.corner_down_left, .tone = .secondary };
const icon_stop: Icon = .{ .svg = Lucide.square, .tone = .danger, .filled = true };
const icon_chevron: Icon = .{ .svg = Lucide.chevron_down, .tone = .muted };
const icon_close: Icon = .{ .svg = Lucide.x, .tone = .secondary };
const icon_add: Icon = .{ .svg = Lucide.plus, .tone = .secondary };
const icon_image: Icon = .{ .svg = Lucide.image, .tone = .secondary };
const icon_clip: Icon = .{ .svg = Lucide.paperclip, .tone = .secondary };
const icon_note: Icon = .{ .svg = Lucide.scroll_text, .tone = .secondary };
const icon_note_muted: Icon = .{ .svg = Lucide.scroll_text, .tone = .muted };
const icon_image_muted: Icon = .{ .svg = Lucide.image, .tone = .muted };
const icon_file_muted: Icon = .{ .svg = Lucide.file_text, .tone = .muted };
const icon_remove: Icon = .{ .svg = Lucide.x, .tone = .muted };

fn iconBox(icon: *const Icon, size: f32) ui.Paint(Icon) {
    return ui.paint(Icon, icon, Icon.paint, .{
        .width = .{ .fixed = size },
        .height = .{ .fixed = size },
    });
}

/// A clickable icon with no background.
const IconButton = struct {
    key: []const u8,
    icon: *const Icon,
    on_click: gooey.Handler,
    label: []const u8,
    size: f32 = 18,

    pub fn render(self: IconButton, cx: *Cx) void {
        cx.render(ui.box(.{
            .key = .{ .name = self.key },
            .on_click = self.on_click,
            .style = .{
                .width = .{ .fixed = 28 },
                .height = .{ .fixed = 28 },
                .alignment = .center,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .button, .label = self.label },
        }, .{iconBox(self.icon, self.size)}));
    }
};

// ---------------------------------------------------------------- layout

pub fn render(cx: *Cx) void {
    const s = cx.state(State);
    const key: gooey.Key = .{ .name = "root" };
    if (cx.bounds(cx.id(key))) |bounds| {
        window_width = bounds.width;
        window_height = bounds.height;
    }
    broken_len = 0;
    cx.render(ui.box(.{
        .key = key,
        // Shortcuts that work wherever the focus is.
        .actions = &.{
            .{ .action = ui.action(ToggleSidebar), .handler = cx.on(State.toggleSidebar, .{}) },
            .{ .action = ui.action(NewThread), .handler = cx.on(State.newThread, .{}) },
        },
        .style = .{
            .direction = .row,
            .width = .{ .grow = 1 },
            .height = .{ .grow = 1 },
            .background = rgba(palette.bg),
        },
    }, .{
        if (s.sidebar_shown) Sidebar{} else null,
        if (s.sidebar_shown) null else SidebarRail{},
        ChatView{},
        SettingsModal{},
        InstructionModal{},
    }));
}

const icon_sidebar_open: Icon = .{ .svg = Lucide.panel_left_open, .tone = .secondary };
const icon_new_thread: Icon = .{ .svg = Lucide.square_pen, .tone = .secondary };
const icon_settings: Icon = .{ .svg = Lucide.settings, .tone = .secondary };

/// Stands in for the hidden sidebar, so its actions stay in reach.
const SidebarRail = struct {
    pub fn render(_: SidebarRail, cx: *Cx) void {
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .height = .{ .grow = 1 },
        } }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = rail_width },
                .height = .{ .grow = 1 },
                .padding = .symmetric(10, 12),
                .gap = 6,
                .alignment = .{ .cross = .center },
            } }, .{
                IconButton{
                    .key = "show-sidebar",
                    .icon = &icon_sidebar_open,
                    .on_click = cx.on(State.toggleSidebar, .{}),
                    .label = "Show sidebar",
                },
                IconButton{
                    .key = "new-thread",
                    .icon = &icon_new_thread,
                    .on_click = cx.on(State.newThread, .{}),
                    .label = "New thread",
                },
                ui.box(.{ .style = .{ .height = .{ .grow = 1 } } }, .{}),
                IconButton{
                    .key = "settings",
                    .icon = &icon_settings,
                    .on_click = cx.on(State.openSettings, .{}),
                    .label = "Open settings",
                },
            }),
            ui.box(.{ .style = .{
                .width = .{ .fixed = 1 },
                .height = .{ .grow = 1 },
                .background = rgba(palette.border),
            } }, .{}),
        }));
    }
};

const Sidebar = struct {
    pub fn render(_: Sidebar, cx: *Cx) void {
        const s = cx.state(State);
        const query = std.mem.trim(u8, s.search, " ");
        const matches = matchCount(query);
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .height = .{ .grow = 1 },
        } }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = sidebar_width },
                .height = .{ .grow = 1 },
                .padding = .all(12),
                .gap = 8,
            } }, .{
                ui.box(.{ .style = .{
                    .direction = .row,
                    .width = .{ .grow = 1 },
                    .gap = 4,
                    .alignment = .center_cross,
                } }, .{
                    // The icon sits inside the field, on its background.
                    ui.box(.{ .style = .{
                        .direction = .row,
                        .width = .{ .grow = 1 },
                        .padding = .{ .left = 10 },
                        .gap = 2,
                        .alignment = .center_cross,
                        .background = .surface,
                        .corner_radius = .all(active_theme.radius_md),
                    } }, .{
                        iconBox(&icon_search, 15),
                        TextInput{
                            .key = "search",
                            .placeholder = "Search threads",
                            .bind = &s.search,
                            .width = null,
                            .padding = 6,
                            .border_width = 0,
                            .accessible_name = "Search threads",
                        },
                    }),
                    IconButton{
                        .key = "new-thread",
                        .icon = &icon_plus,
                        .on_click = cx.on(State.newThread, .{}),
                        .label = "New thread",
                    },
                }),
                if (matches > 0) ui.box(.{ .style = .{ .padding = .{ .left = 10, .top = 8, .bottom = 2 } } }, .{
                    ui.text("Today", .{ .size = fs(-3), .color = rgba(palette.muted), .weight = .semibold }),
                }) else null,
                if (matches == 0) ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .padding = .{ .left = 10, .right = 10, .top = 8 } } }, .{
                    note("No threads match your search."),
                }) else null,
                ScrollArea(ThreadList){
                    .key = "threads",
                    .content = .{ .query = query },
                    .thumb = &thread_thumb,
                    .gap = 4,
                },
                ProfilePill{},
            }),
            ui.box(.{ .style = .{
                .width = .{ .fixed = 1 },
                .height = .{ .grow = 1 },
                .background = rgba(palette.border),
            } }, .{}),
        }));
    }
};

fn matchCount(query: []const u8) u32 {
    var count: u32 = 0;
    for (threads[0..thread_count]) |*thread| {
        if (query.len == 0 or containsIgnoreCase(thread.title(), query)) count += 1;
    }
    return count;
}

const ThreadList = struct {
    query: []const u8,

    pub fn render(self: ThreadList, cx: *Cx) void {
        const s = cx.state(State);
        var index = thread_count;
        // Newest first.
        while (index > 0) {
            index -= 1;
            const thread = &threads[index];
            if (self.query.len > 0 and !containsIgnoreCase(thread.title(), self.query)) continue;
            cx.render(ThreadRow{ .index = index, .active = index == s.active });
        }
    }
};

// ---------------------------------------------------------------- scrolling

var thread_thumb: Thumb = .{};
var transcript_thumb: Thumb = .{};
var popover_thumb: Thumb = .{};
var models_thumb: Thumb = .{};
var page_thumb: Thumb = .{};

/// A scroll area's scrollbar, as Halo sees it. Gooey's thumb is black, so
/// on Dark it cannot be seen; Halo draws a light one over it there.
///
/// Gooey does not report how tall scrolled content is, and hit bounds are
/// clipped to the view, so the paint pass measures it: a probe beside the
/// content records its top and height, then the thumb is drawn from that.
const Thumb = struct {
    content_y: f32 = 0,
    content_height: f32 = 0,
    /// The content's own padding, outside the probe.
    padding_top: f32 = 0,
    padding_y: f32 = 0,
    /// Whether the content was taller than the view when last painted.
    overflow: bool = false,

    const room: f32 = 10;

    fn probe(self: *const Thumb, painter: *ui.Painter) void {
        const thumb = @constCast(self);
        thumb.content_y = painter.bounds.y;
        thumb.content_height = painter.bounds.height;
    }

    /// Painted just right of the scroll area, after Gooey's bar, with the
    /// view's height. Mirrors Gooey's scrollbar geometry.
    fn paint(self: *const Thumb, painter: *ui.Painter) void {
        const thumb = @constCast(self);
        const view = painter.bounds;
        const content = self.content_height + self.padding_y;
        const offset_max = content - view.height;
        thumb.overflow = offset_max >= 0.5 and view.height > 4;
        if (!thumb.overflow) return;
        const color = palette.thumb orelse return;
        const track = view.height - 4;
        const length = @min(track, @max(30, track * view.height / content));
        const offset = view.y - (self.content_y - self.padding_top);
        const fraction = std.math.clamp(offset / offset_max, 0, 1);
        const rect: ui.Rect = .{
            .x = view.x - room,
            .y = view.y + 2 + (track - length) * fraction,
            .width = 8,
            .height = length,
        };
        painter.quad(.{ .bounds = rect, .fill = color, .border = .none, .corners = .all(4), .blur = 0 });
    }
};

/// A vertical scroll area. Its content gets room on the right for the
/// scrollbar when it overflows, so rows are not cut by the bar.
fn ScrollArea(comptime Content: type) type {
    return struct {
        key: []const u8,
        content: Content,
        thumb: *Thumb,
        gap: f32 = 0,
        enabled: bool = true,
        anchor: ui.ScrollAnchor = .start,
        content_style: ui.Style = .{ .width = .{ .grow = 1 } },
        /// Whether overflowing content makes room for the scrollbar.
        reserve_room: bool = true,

        const Self = @This();

        pub fn render(self: Self, cx: *Cx) void {
            if (!self.enabled) self.thumb.overflow = false;
            // The content box holds a probe and a column with the content.
            var outer = self.content_style;
            outer.direction = .row;
            outer.gap = 0;
            outer.alignment = .start;
            if (self.thumb.overflow and self.reserve_room) outer.padding.right += Thumb.room;
            var column = self.content_style;
            column.padding = .zero;
            column.width = .{ .grow = 1 };
            column.width_max = null;
            column.gap = self.gap;
            self.thumb.padding_top = outer.padding.top;
            self.thumb.padding_y = outer.padding.top + outer.padding.bottom;
            cx.render(ui.box(.{ .key = .{ .name = self.key }, .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
            } }, .{
                ui.box(.{ .key = .{ .name = "scroll" }, .style = .{
                    .width = .{ .grow = 1 },
                    .height = .{ .grow = 1 },
                    .alignment = .{ .cross = .center },
                    .scroll = if (self.enabled) .{ .y = true, .anchor = self.anchor } else null,
                } }, .{
                    ui.box(.{ .style = outer }, .{
                        ui.paint(Thumb, self.thumb, Thumb.probe, .{
                            .width = .{ .fixed = 0 },
                            .height = .{ .grow = 1 },
                        }),
                        ui.box(.{ .style = column }, .{self.content}),
                    }),
                }),
                // Paints after the scroll area, so it lands on top of its bar.
                if (self.enabled) ui.paint(Thumb, self.thumb, Thumb.paint, .{
                    .width = .{ .fixed = 0 },
                    .height = .{ .grow = 1 },
                }) else null,
            }));
        }
    };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

const ThreadRow = struct {
    index: u32,
    active: bool,

    pub fn render(self: ThreadRow, cx: *Cx) void {
        const key: gooey.Key = .{ .index = self.index };
        const hovered = cx.hovered(cx.id(key));
        const background: ?ui.ColorToken = if (self.active)
            rgba(palette.sel)
        else if (hovered) rgba(palette.hover) else null;
        cx.render(ui.box(.{
            .key = key,
            .on_click = cx.on(State.openThread, .{ .arg = self.index }),
            .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .padding = .symmetric(10, 8),
                .gap = 8,
                .alignment = .center_cross,
                .corner_radius = .all(8),
                .background = background,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .button, .label = threads[self.index].title(), .selected = self.active },
        }, .{
            ui.box(.{ .style = .{ .width = .{ .grow = 1 } } }, .{
                ui.text(threads[self.index].title(), .{
                    .size = fs(-1),
                    .color = rgba(if (self.active) palette.text else palette.secondary),
                    .overflow = .ellipsis,
                }),
            }),
            // A thread that is still replying gets a small dot.
            if (threads[self.index].busy()) ui.box(.{ .style = .{
                .width = .{ .fixed = 6 },
                .height = .{ .fixed = 6 },
                .corner_radius = .all(3),
                .background = rgba(palette.muted),
            } }, .{}) else null,
        }));
    }
};

const ProfilePill = struct {
    pub fn render(_: ProfilePill, cx: *Cx) void {
        const s = cx.state(State);
        const key: gooey.Key = .{ .name = "profile" };
        const hovered = cx.hovered(cx.id(key));
        const email = s.email.get();
        const name = if (s.auth == .signed_in) email orelse "ChatGPT account" else "Halo";
        const size = fs(-2);
        cx.render(ui.box(.{
            .key = key,
            .on_click = cx.on(State.openSettings, .{}),
            .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .padding = .all(8),
                .gap = 10,
                .alignment = .center_cross,
                .corner_radius = .all(10),
                .background = if (hovered) rgba(palette.hover) else null,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .button, .label = "Open settings" },
        }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = 30 },
                .height = .{ .fixed = 30 },
                .corner_radius = .all(15),
                .background = rgba(palette.primary),
                .alignment = .center,
            } }, .{
                ui.text(initialOf(name), .{ .size = size, .weight = .semibold, .color = rgba(palette.bg) }),
            }),
            ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 2 } }, .{
                ui.text(name, .{ .size = size, .weight = .semibold, .color = rgba(palette.text), .overflow = .ellipsis }),
                ui.text("Settings", .{ .size = fs(-3), .color = rgba(palette.muted) }),
            }),
        }));
    }
};

const initials = blk: {
    var table: [26][1]u8 = undefined;
    for (&table, 0..) |*entry, index| entry.* = .{'A' + index};
    break :blk table;
};

fn initialOf(name: []const u8) []const u8 {
    if (name.len == 0) return "H";
    const first = std.ascii.toUpper(name[0]);
    if (first < 'A' or first > 'Z') return "H";
    return &initials[first - 'A'];
}

// ---------------------------------------------------------------- chat

const ChatView = struct {
    pub fn render(_: ChatView, cx: *Cx) void {
        const s = cx.state(State);
        const empty = threads[s.active].conversation.count == 0;
        // The width text can use, for breaking words too long for a line.
        const area = window_width - if (s.sidebar_shown) sidebar_width + 1 else rail_width + 1;
        // A wide window leaves the centred column clear of the scrollbar.
        const reserve = area < chat_width_max + 2 * Thumb.room;
        const gutter: f32 = if (transcript_thumb.overflow and reserve) Thumb.room else 0;
        // The column is capped first; the scrollbar's room is padding inside it.
        text_width = @max(80, @min(chat_width_max, area) - 48 - gutter - 2);
        cx.render(ui.box(.{ .style = .{
            .width = .{ .grow = 1 },
            .height = .{ .grow = 1 },
            .alignment = .{ .cross = .center },
        } }, .{
            ScrollArea(Transcript){
                .key = "transcript",
                .content = .{},
                .thumb = &transcript_thumb,
                .gap = 24,
                .reserve_room = reserve,
                // An empty thread does not scroll, so no stray scrollbar shows.
                .enabled = !empty,
                .anchor = .end,
                .content_style = .{
                    .width = .{ .grow = 1 },
                    .width_max = chat_width_max,
                    .height = if (empty) .{ .grow = 1 } else .fit,
                    .padding = .{ .left = 24, .right = 24, .top = 32, .bottom = 16 },
                    .alignment = if (empty) .center else .start,
                },
            },
            ui.when(s.status_len > 0, statusLine),
            Composer{},
        }));
    }
};

fn statusLine(cx: *Cx) void {
    const s = cx.state(State);
    cx.render(ui.box(.{ .style = .{
        .width = .{ .grow = 1 },
        .width_max = chat_width_max,
        .padding = .symmetric(24, 4),
    } }, .{
        ui.text(s.status(), .{ .size = fs(-2), .color = rgba(palette.danger), .wrap = .words }),
    }));
}

const Transcript = struct {
    pub fn render(_: Transcript, cx: *Cx) void {
        const s = cx.state(State);
        const thread = &threads[s.active];
        const conversation = &thread.conversation;
        if (conversation.count == 0) {
            const prompt = if (s.canSend()) "How can I help?" else "Sign in with ChatGPT or add an API key in Settings.";
            cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 } } }, .{
                ui.text(prompt, .{
                    .size = fs(7),
                    .weight = .semibold,
                    .color = rgba(palette.secondary),
                    .wrap = .words,
                    .alignment = .center,
                }),
            }));
            return;
        }
        for (conversation.entries[0..conversation.count], 0..) |entry, index| {
            const last = index + 1 == conversation.count;
            var body = conversation.text(entry);
            if (entry.role == .assistant and last) {
                if (entry.len == 0) {
                    if (thread.busy()) cx.render(Thinking{ .thread = thread });
                    continue;
                }
                body = body[0..reveal(cx, thread, body)];
            }
            cx.render(Message{ .entry = entry, .body = body, .index = @intCast(index) });
        }
        if (thread.failed) cx.render(FailedNote{ .text = thread.errorText() });
    }
};

/// How much of the newest reply to show. Network chunks arrive in bursts;
/// revealing a share of the backlog each frame turns them into steady typing.
fn reveal(cx: *Cx, thread: *Thread, body: []const u8) usize {
    if (thread.revealed >= body.len) {
        if (thread.reply == null) thread.revealed = std.math.maxInt(u32);
        return body.len;
    }
    const backlog = body.len - thread.revealed;
    var end = thread.revealed + backlog / 5 + 3;
    if (end >= body.len) {
        end = body.len;
    } else {
        // Do not cut a UTF-8 character in half.
        while (end < body.len and (body[end] & 0xc0) == 0x80) end += 1;
    }
    thread.revealed = @intCast(end);
    cx.requestRenderAfter(16);
    return end;
}

/// User messages sit in a bubble on the right. Assistant replies are plain text.
const Message = struct {
    entry: Entry,
    body: []const u8,
    index: u32,

    /// The user bubble's left margin and inner padding.
    const bubble_inset: f32 = 80 + 28;

    pub fn render(self: Message, cx: *Cx) void {
        const size = fs(0);
        const user = self.entry.role == .user;
        const width = if (user) text_width - bubble_inset else text_width;
        const body = breakLongWords(cx, self.body, size, width);
        const text = ui.text(body, .{ .size = size, .color = rgba(palette.text), .wrap = .words });
        if (!user) {
            cx.render(ui.box(.{ .key = .{ .index = self.index }, .style = .{ .width = .{ .grow = 1 } } }, .{text}));
            return;
        }
        cx.render(ui.box(.{ .key = .{ .index = self.index }, .style = .{
            .direction = .row,
            .width = .{ .grow = 1 },
            .alignment = .{ .main = .end },
            .padding = .{ .left = 80 },
        } }, .{
            ui.box(.{ .style = .{
                .padding = .symmetric(14, 10),
                .corner_radius = .all(16),
                .background = rgba(palette.bubble),
            } }, .{text}),
        }));
    }
};

/// The width message text can use. ChatView sets it each frame.
var text_width: f32 = 600;
/// Message text with breaks added, rebuilt each frame.
var broken_bytes: [text_bytes_max + 4096]u8 = undefined;
var broken_len: usize = 0;

/// Gooey wraps text only at spaces, so a word wider than the line, such as
/// a long link, would run past the edge. This breaks such words where they
/// reach the edge. Returns `text` itself when no word needs it.
fn breakLongWords(cx: *Cx, text: []const u8, size: u16, width: f32) []const u8 {
    std.debug.assert(width > 0);
    // No character is much wider than the font size, so a word with fewer
    // characters than this always fits and needs no measuring.
    const fit: usize = @intFromFloat(@max(1, width / @as(f32, @floatFromInt(size))));
    if (longestWord(text) <= fit) return text;
    const out = broken_bytes[broken_len..];
    var len: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        var end = index;
        while (end < text.len and text[end] != ' ' and text[end] != '\n') end += 1;
        if (end == index) end += 1;
        const long = end - index > fit and textWidth(cx, text[index..end], size) > width;
        var line: f32 = 0;
        var cut = index;
        while (cut < end) {
            const next = @min(end, cut + (std.unicode.utf8ByteSequenceLength(text[cut]) catch 1));
            if (long) {
                const advance = textWidth(cx, text[cut..next], size);
                if (line > 0 and line + advance > width) {
                    if (len == out.len) return text;
                    out[len] = '\n';
                    len += 1;
                    line = 0;
                }
                line += advance;
            }
            if (len + (next - cut) > out.len) return text;
            @memcpy(out[len..][0 .. next - cut], text[cut..next]);
            len += next - cut;
            cut = next;
        }
        index = end;
    }
    broken_len += len;
    return out[0..len];
}

fn longestWord(text: []const u8) usize {
    var longest: usize = 0;
    var run: usize = 0;
    for (text) |byte| {
        run = if (byte == ' ' or byte == '\n') 0 else run + 1;
        longest = @max(longest, run);
    }
    return longest;
}

fn textWidth(cx: *Cx, text: []const u8, size: u16) f32 {
    return cx.measureText(text, .{ .size = size }, 1_000_000).width;
}

const still_thinking_ns = 8 * std.time.ns_per_s;

/// Muted "Thinking" text that gently pulses until the first words arrive.
/// After a long wait it says "Still thinking" so it never looks stuck.
const Thinking = struct {
    thread: *Thread,

    pub fn render(self: Thinking, cx: *Cx) void {
        const now = cx.now();
        if (self.thread.started_ns == 0) self.thread.started_ns = now;
        const waited = now -| self.thread.started_ns;
        const seconds = @as(f64, @floatFromInt(now % (60 * std.time.ns_per_s))) / std.time.ns_per_s;
        const wave: f32 = @floatCast(0.5 + 0.5 * @sin(seconds * std.math.tau / 1.6));
        cx.requestRenderAfter(33);
        cx.render(ui.text(if (waited > still_thinking_ns) "Still thinking" else "Thinking", .{
            .size = fs(0),
            .color = rgba(palette.muted.withAlpha(0.45 + 0.55 * wave)),
        }));
    }
};

/// Shown under a message that got no reply, with a way to send it again.
const FailedNote = struct {
    text: []const u8,

    pub fn render(self: FailedNote, cx: *Cx) void {
        // Left-aligned with Retry at the end, whatever the error's length.
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .width = .{ .grow = 1 },
            .gap = 10,
            .alignment = .{ .cross = .center },
        } }, .{
            ui.box(.{ .style = .{ .width = .{ .grow = 1 } } }, .{
                ui.text(breakLongWords(cx, self.text, fs(-2), text_width - 72), .{
                    .size = fs(-2),
                    .color = rgba(palette.danger),
                    .wrap = .words,
                }),
            }),
            RetryLink{},
        }));
    }
};

const RetryLink = struct {
    pub fn render(_: RetryLink, cx: *Cx) void {
        const key: gooey.Key = .{ .name = "retry" };
        const hovered = cx.hovered(cx.id(key));
        cx.render(ui.box(.{
            .key = key,
            .on_click = cx.on(State.retry, .{}),
            .style = .{
                .padding = .symmetric(8, 4),
                .corner_radius = .all(6),
                .background = if (hovered) rgba(palette.hover) else null,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .button, .label = "Retry" },
        }, .{
            ui.text("Retry", .{ .size = fs(-2), .weight = .semibold, .color = rgba(palette.text) }),
        }));
    }
};

/// Records the composer's id so New thread can put the cursor there.
const ComposerProbe = struct {
    pub fn render(_: ComposerProbe, cx: *Cx) void {
        composer_id = cx.id(.{ .name = "composer" });
    }
};

// ---------------------------------------------------------------- composer

const Composer = struct {
    pub fn render(_: Composer, cx: *Cx) void {
        const s = cx.state(State);
        const busy = threads[s.active].busy();
        cx.render(ui.box(.{ .style = .{
            .width = .{ .grow = 1 },
            .width_max = chat_width_max,
            .padding = .{ .left = 24, .right = 24, .bottom = 16 },
            .gap = 6,
        } }, .{
            ui.box(.{
                .actions = &.{.{ .action = ui.action(Send), .handler = cx.on(State.send, .{}) }},
                .key_context = composer_context,
                .style = .{
                    .width = .{ .grow = 1 },
                    .padding = .all(6),
                    .gap = 4,
                    .background = rgba(palette.surface),
                    .border = .{ .width = 1, .color = rgba(palette.border) },
                    .corner_radius = .all(12),
                },
            }, .{
                if (s.pending_count > 0) PendingRow{} else null,
                ui.box(.{ .style = .{
                    .direction = .row,
                    .width = .{ .grow = 1 },
                    .gap = 4,
                    .alignment = .{ .cross = .end },
                } }, .{ComposerInput{ .busy = busy }}),
            }),
            ui.box(.{ .style = .{
                .direction = .row,
                .gap = 4,
                .alignment = .center_cross,
            } }, .{
                PlusButton{},
                ModelSelector{},
                if (threads[s.active].instruction_len > 0) InstructionChip{} else null,
            }),
        }));
    }
};

const composer_context = ui.KeyContext.named("Composer");

const ComposerInput = struct {
    busy: bool,

    pub fn render(self: ComposerInput, cx: *Cx) void {
        const s = cx.state(State);
        const busy = self.busy;
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .width = .{ .grow = 1 },
            .gap = 4,
            .alignment = .{ .cross = .end },
        } }, .{
            ComposerProbe{},
            WrapArea{
                .key = "composer",
                .placeholder = "Message Halo",
                .bind = &s.draft,
                .layout = &composer_layout,
                .rows = 1,
                .rows_max = 8,
                .padding = 6,
                .border_width = 0,
            },
            if (busy) IconButton{
                .key = "stop",
                .icon = &icon_stop,
                .on_click = cx.on(State.stop, .{}),
                .label = "Stop",
                .size = 16,
            } else IconButton{
                .key = "send",
                .icon = &icon_enter,
                .on_click = cx.on(State.send, .{}),
                .label = "Send",
            },
        }));
    }
};

/// Files picked for the next message, each with a way to take it off.
const PendingRow = struct {
    pub fn render(_: PendingRow, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .width = .{ .grow = 1 },
            .padding = .{ .left = 4, .right = 4, .top = 2 },
            .gap = 6,
            .wrap = true,
        } }, .{PendingChips{ .count = s.pending_count }}));
    }
};

const PendingChips = struct {
    count: u32,

    pub fn render(self: PendingChips, cx: *Cx) void {
        const s = cx.state(State);
        for (s.pending[0..self.count], 0..) |*attachment, index| {
            cx.render(FileChip{ .index = @intCast(index), .attachment = attachment, .removable = true });
        }
    }
};

const FileChip = struct {
    index: u32,
    attachment: *const Attachment,
    removable: bool,

    pub fn render(self: FileChip, cx: *Cx) void {
        const key: gooey.Key = .{ .index = self.index };
        const hovered = cx.hovered(cx.id(key));
        cx.render(ui.box(.{ .key = key, .style = .{
            .direction = .row,
            .padding = .{ .left = 8, .right = if (self.removable) 2 else 8, .top = 3, .bottom = 3 },
            .gap = 6,
            .alignment = .center_cross,
            .corner_radius = .all(8),
            .border = .{ .width = 1, .color = rgba(palette.border) },
            .background = rgba(palette.bg),
        }, .a11y = .{ .role = .group, .label = self.attachment.path() } }, .{
            iconBox(if (self.attachment.kind == .image) &icon_image_muted else &icon_file_muted, 14),
            // Long names are cut short; the full path shows on hover.
            ui.box(.{ .style = .{ .width_max = 180 } }, .{
                ui.text(self.attachment.name(), .{ .size = fs(-2), .color = rgba(palette.secondary), .overflow = .ellipsis }),
            }),
            if (hovered) PathTip{ .path = self.attachment.path() } else null,
            if (self.removable) IconButton{
                .key = "remove",
                .icon = &icon_remove,
                .on_click = cx.on(State.removePending, .{ .arg = self.index }),
                .label = "Remove file",
                .size = 14,
            } else null,
        }));
    }
};

/// A file's full path, shown above its chip on hover.
const PathTip = struct {
    path: []const u8,

    const height: f32 = 26;

    pub fn render(self: PathTip, cx: *Cx) void {
        cx.render(ui.box(.{
            .layer = .{
                .kind = .tooltip,
                .anchor = .{ .parent = .{ .y = -(height + 6) } },
                .clip = .escape,
            },
            .style = .{
                .height = .{ .fixed = height },
                .width_max = 480,
                .padding = .symmetric(8, 0),
                .alignment = .center_cross,
                .background = rgba(palette.modal),
                .border = .{ .width = 1, .color = rgba(palette.border) },
                .corner_radius = .all(6),
                .pointer_events = .none,
            },
        }, .{
            ui.text(self.path, .{ .size = fs(-3), .color = rgba(palette.secondary), .overflow = .ellipsis }),
        }));
    }
};

/// Plus menu rows have one height, so the menu's padding stays even.
fn menuRowHeight() f32 {
    return @floatFromInt(fs(-2) + 19);
}

fn plusMenuHeight() f32 {
    return 6 * 2 + 3 * menuRowHeight() + 2 * 4;
}

/// The plus button under the composer and its menu, which opens upward.
const PlusButton = struct {
    pub fn render(_: PlusButton, cx: *Cx) void {
        const s = cx.state(State);
        const key: gooey.Key = .{ .name = "plus" };
        const hovered = cx.hovered(cx.id(key));
        cx.render(ui.box(.{
            .key = key,
            .on_click = cx.on(State.togglePlus, .{}),
            .on_click_outside = if (s.plus_open) cx.on(State.closePlus, .{}) else null,
            .style = .{
                .width = .{ .fixed = 28 },
                .height = .{ .fixed = 28 },
                .alignment = .center,
                .corner_radius = .all(6),
                .background = if (hovered or s.plus_open) rgba(palette.hover) else null,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .button, .label = "Add", .expanded = s.plus_open, .has_popup = true },
        }, .{
            iconBox(&icon_add, 18),
            if (s.plus_open) PlusMenu{} else null,
        }));
    }
};

const PlusMenu = struct {
    pub fn render(_: PlusMenu, cx: *Cx) void {
        cx.render(ui.box(.{
            .key = .{ .name = "plus-menu" },
            .layer = .{
                .kind = .popover,
                .anchor = .{ .parent = .{ .y = -(plusMenuHeight() + 8) } },
                .clip = .escape,
            },
            .on_click = cx.on(State.keepOpen, .{}),
            .style = .{
                .width = .{ .fixed = 200 },
                .height = .{ .fixed = plusMenuHeight() },
                .padding = .all(6),
                .gap = 4,
                .background = rgba(palette.bg),
                .border = .{ .width = 1, .color = rgba(palette.border) },
                .corner_radius = .all(10),
                .shadow = .{ .blur = 24, .offset_y = 8 },
            },
        }, .{
            MenuRow{ .index = 0, .icon = &icon_image, .label = "Add Images", .on_click = cx.on(State.addImages, .{}) },
            MenuRow{ .index = 1, .icon = &icon_clip, .label = "Add Files", .on_click = cx.on(State.addFiles, .{}) },
            MenuRow{ .index = 2, .icon = &icon_note, .label = "Add Instruction", .on_click = cx.on(State.openInstruction, .{}) },
        }));
    }
};

const MenuRow = struct {
    index: u32,
    icon: *const Icon,
    label: []const u8,
    on_click: gooey.Handler,

    pub fn render(self: MenuRow, cx: *Cx) void {
        const key: gooey.Key = .{ .index = self.index };
        const hovered = cx.hovered(cx.id(key));
        cx.render(ui.box(.{
            .key = key,
            .on_click = self.on_click,
            .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .height = .{ .fixed = menuRowHeight() },
                .padding = .symmetric(8, 0),
                .gap = 10,
                .alignment = .center_cross,
                .corner_radius = .all(6),
                .background = if (hovered) rgba(palette.hover) else null,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .menuitem, .label = self.label },
        }, .{
            iconBox(self.icon, 16),
            ui.text(self.label, .{ .size = fs(-2), .color = rgba(if (hovered) palette.text else palette.secondary) }),
        }));
    }
};

/// Shows that this thread has its own instruction. Click to edit it.
const InstructionChip = struct {
    pub fn render(_: InstructionChip, cx: *Cx) void {
        const key: gooey.Key = .{ .name = "instruction-chip" };
        const hovered = cx.hovered(cx.id(key));
        cx.render(ui.box(.{
            .key = key,
            .on_click = cx.on(State.openInstruction, .{}),
            .style = .{
                .direction = .row,
                .padding = .symmetric(8, 4),
                .gap = 6,
                .alignment = .center_cross,
                .corner_radius = .all(6),
                .background = if (hovered) rgba(palette.hover) else null,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .button, .label = "Edit this thread's instruction" },
        }, .{
            iconBox(&icon_note_muted, 14),
            ui.text("Instruction", .{ .size = fs(-2), .color = rgba(palette.muted) }),
        }));
    }
};

const InstructionModal = struct {
    pub fn render(_: InstructionModal, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(Modal(InstructionPanel){
            .key = "instruction",
            .open = s.instruction_open,
            .child = .{},
            .on_close = cx.on(State.closeInstruction, .{}),
            .backdrop = palette.backdrop,
            .content_max_width = instructionWidth(),
            .content_padding = 0,
            .content_background = palette.modal,
            .content_corner_radius = 14,
            .accessible_name = "Thread instruction",
        });
    }
};

const InstructionPanel = struct {
    pub fn render(_: InstructionPanel, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{ .style = .{
            .width = .{ .fixed = instructionWidth() },
            .padding = .symmetric(22, 20),
            .gap = 6,
            .border = .{ .width = 1, .color = rgba(palette.border) },
            .corner_radius = .all(14),
        } }, .{
            ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .alignment = .{ .main = .space_between, .cross = .center },
            } }, .{
                ui.text("Thread instruction", .{ .size = fs(3), .weight = .semibold, .color = rgba(palette.text) }),
                IconButton{
                    .key = "close",
                    .icon = &icon_close,
                    .on_click = cx.on(State.closeInstruction, .{}),
                    .label = "Close",
                },
            }),
            note("Applies to this thread only. Added after your global instructions in Settings."),
            ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .padding = .{ .top = 10 } } }, .{
                WrapArea{
                    .key = "thread-instruction",
                    .placeholder = "For example: Explain each idea with a tiny example.",
                    .bind = &s.instruction_draft,
                    .layout = &thread_instruction_layout,
                    .rows = 6,
                    .padding = 10,
                },
            }),
            ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .padding = .{ .top = 14 },
                .gap = 8,
                .alignment = .{ .main = .end },
            } }, .{
                QuietButton{
                    .key = "cancel",
                    .label = "Cancel",
                    .on_click = cx.on(State.closeInstruction, .{}),
                },
                Button{
                    .key = "save",
                    .label = "Save",
                    .on_click = cx.on(State.saveInstruction, .{}),
                },
            }),
        }));
    }
};

const ModelSelector = struct {
    pub fn render(_: ModelSelector, cx: *Cx) void {
        const s = cx.state(State);
        const key: gooey.Key = .{ .name = "selector" };
        const id = cx.id(key);
        const hovered = cx.hovered(id);
        // Keep the popover inside the window when the selector is far right.
        var shift: f32 = 0;
        if (cx.bounds(id)) |bounds| {
            const overhang = bounds.x + selector_width - (window_width - 8);
            if (overhang > 0) shift = -@min(overhang, bounds.x - 8);
        }
        const size = fs(-2);
        cx.render(ui.box(.{
            .key = key,
            .on_click = cx.on(State.toggleSelector, .{}),
            .on_click_outside = if (s.selector_open) cx.on(State.closeSelector, .{}) else null,
            .style = .{
                .direction = .row,
                .padding = .symmetric(8, 4),
                .gap = 6,
                .alignment = .center_cross,
                .corner_radius = .all(6),
                .background = if (hovered or s.selector_open) rgba(palette.hover) else null,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .button, .label = "Model and effort", .expanded = s.selector_open, .has_popup = true },
        }, .{
            // Leaves room on the row for the plus button, effort and the
            // Instruction chip, even in a narrow window.
            ui.box(.{ .style = .{ .width_max = std.math.clamp(text_width - 240, 80, 200) } }, .{
                ui.text(s.modelName(), .{ .size = size, .weight = .semibold, .color = rgba(palette.secondary), .overflow = .ellipsis }),
            }),
            ui.text(efforts[s.effort].name, .{ .size = size, .color = rgba(palette.muted) }),
            iconBox(&icon_chevron, 14),
            if (s.selector_open) SelectorPopover{ .shift = shift } else null,
        }));
    }
};

/// Opens upward from the selector: Model on the left, Effort on the right.
const SelectorPopover = struct {
    shift: f32,

    const effort_width: f32 = 200;

    pub fn render(self: SelectorPopover, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{
            .key = .{ .name = "popover" },
            .layer = .{
                .kind = .popover,
                .anchor = .{ .parent = .{ .x = self.shift, .y = -(selector_height + 8) } },
                .clip = .escape,
            },
            .on_click = cx.on(State.keepOpen, .{}),
            .style = .{
                .direction = .row,
                .width = .{ .fixed = selector_width },
                .height = .{ .fixed = selector_height },
                .background = rgba(palette.bg),
                .border = .{ .width = 1, .color = rgba(palette.border) },
                .corner_radius = .all(12),
                .shadow = .{ .blur = 24, .offset_y = 8 },
            },
        }, .{
            // Fixed widths: a long model name is cut short, not pushing Effort out.
            ui.box(.{ .style = .{
                .width = .{ .fixed = selector_width - effort_width - 1 },
                .height = .{ .grow = 1 },
                .padding = .all(6),
                .gap = 4,
            } }, .{
                PaneTitle{ .title = "Model" },
                ScrollArea(ModelRows){
                    .key = "models",
                    .content = .{ .selected = s.modelIndex() },
                    .thumb = &popover_thumb,
                    .gap = 4,
                },
            }),
            ui.box(.{ .style = .{
                .width = .{ .fixed = 1 },
                .height = .{ .grow = 1 },
                .background = rgba(palette.border),
            } }, .{}),
            ui.box(.{ .style = .{ .width = .{ .fixed = effort_width }, .height = .{ .grow = 1 }, .padding = .all(6), .gap = 4 } }, .{
                PaneTitle{ .title = "Effort" },
                EffortRows{ .selected = s.effort },
            }),
        }));
    }
};

const PaneTitle = struct {
    title: []const u8,

    pub fn render(self: PaneTitle, cx: *Cx) void {
        cx.render(ui.box(.{ .style = .{ .padding = .symmetric(10, 6) } }, .{
            ui.text(self.title, .{ .size = fs(-3), .weight = .semibold, .color = rgba(palette.muted) }),
        }));
    }
};

const ModelRows = struct {
    selected: ?u32,

    pub fn render(self: ModelRows, cx: *Cx) void {
        for (model_table[0..model_count], 0..) |*model, index| {
            cx.render(PickRow{
                .index = @intCast(index),
                .label = model.name(),
                .hint = null,
                .selected = self.selected != null and index == self.selected.?,
                .on_click = cx.on(State.selectModel, .{ .arg = @as(u32, @intCast(index)) }),
            });
        }
    }
};

const EffortRows = struct {
    selected: u32,

    pub fn render(self: EffortRows, cx: *Cx) void {
        for (efforts, 0..) |effort, index| {
            cx.render(PickRow{
                .index = @intCast(index),
                .label = effort.name,
                .hint = effort.hint,
                .selected = index == self.selected,
                .on_click = cx.on(State.selectEffort, .{ .arg = @as(u32, @intCast(index)) }),
            });
        }
    }
};

/// A list row. Selected rows use the selected colour; hover is lighter.
const PickRow = struct {
    index: u32,
    label: []const u8,
    hint: ?[]const u8,
    selected: bool,
    on_click: gooey.Handler,

    pub fn render(self: PickRow, cx: *Cx) void {
        const key: gooey.Key = .{ .index = self.index };
        const hovered = cx.hovered(cx.id(key));
        cx.render(ui.box(.{
            .key = key,
            .on_click = self.on_click,
            .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .padding = .symmetric(10, 8),
                .gap = 8,
                .alignment = .center_cross,
                .corner_radius = .all(8),
                .background = if (self.selected) rgba(palette.sel) else if (hovered) rgba(palette.hover) else null,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .option, .label = self.label, .selected = self.selected },
        }, .{
            // Rows without a hint cut a long label short instead of overflowing.
            ui.box(.{ .style = .{ .width = if (self.hint == null) .{ .grow = 1 } else .fit } }, .{
                ui.text(self.label, .{ .size = fs(-1), .color = rgba(palette.text), .overflow = .ellipsis }),
            }),
            if (self.hint) |hint| ui.text(hint, .{ .size = fs(-2), .color = rgba(palette.muted) }) else null,
        }));
    }
};

// ---------------------------------------------------------------- settings

const SettingsModal = struct {
    pub fn render(_: SettingsModal, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(Modal(SettingsPanel){
            .key = "settings",
            .open = s.settings_open,
            .child = .{},
            .on_close = cx.on(State.closeSettings, .{}),
            .backdrop = palette.backdrop,
            .content_max_width = settingsWidth(),
            .content_padding = 0,
            .content_background = palette.modal,
            .content_corner_radius = 14,
            .accessible_name = "Settings",
        });
    }
};

const pages = [_]struct { page: Page, name: []const u8 }{
    .{ .page = .general, .name = "General" },
    .{ .page = .appearance, .name = "Appearance" },
    .{ .page = .instructions, .name = "Instructions" },
    .{ .page = .models, .name = "Models" },
    .{ .page = .api_keys, .name = "API keys" },
    .{ .page = .about, .name = "About" },
};

/// The space kept between a dialog and the window's edges.
const modal_margin: f32 = 16;
/// Both Settings titles sit in a row this tall, so they line up.
const title_row_height: f32 = 28;

/// Dialogs are never wider than the window.
fn settingsWidth() f32 {
    return @min(760, window_width - modal_margin * 2);
}

fn instructionWidth() f32 {
    return @min(520, window_width - modal_margin * 2);
}

const SettingsPanel = struct {
    pub fn render(_: SettingsPanel, cx: *Cx) void {
        const s = cx.state(State);
        const title_size = fs(3);
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            // Never larger than the window; the page scrolls instead.
            .width = .{ .fixed = settingsWidth() },
            .height = .{ .fixed = @min(520, window_height - modal_margin * 2) },
            .border = .{ .width = 1, .color = rgba(palette.border) },
            .corner_radius = .all(14),
        } }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = 200 },
                .height = .{ .grow = 1 },
                .padding = .{ .left = 12, .right = 12, .top = 24, .bottom = 12 },
                .gap = 4,
            } }, .{
                ui.box(.{ .style = .{
                    .height = .{ .fixed = title_row_height },
                    .padding = .{ .left = 10 },
                    .alignment = .{ .main = .center },
                } }, .{
                    ui.text("Settings", .{ .size = title_size, .weight = .semibold, .color = rgba(palette.text) }),
                }),
                ui.box(.{ .style = .{ .height = .{ .fixed = 12 } } }, .{}),
                NavRows{ .current = s.page },
            }),
            ui.box(.{ .style = .{
                .width = .{ .fixed = 1 },
                .height = .{ .grow = 1 },
                .background = rgba(palette.border),
            } }, .{}),
            ui.box(.{ .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
                .padding = .{ .left = 24, .top = 24, .right = 14, .bottom = 4 },
                .gap = 16,
            } }, .{
                ui.box(.{ .style = .{
                    .direction = .row,
                    .width = .{ .grow = 1 },
                    .height = .{ .fixed = title_row_height },
                    .padding = .{ .right = 10 },
                    .alignment = .{ .main = .space_between, .cross = .center },
                } }, .{
                    ui.text(pageName(s.page), .{ .size = title_size, .weight = .semibold, .color = rgba(palette.text) }),
                    IconButton{
                        .key = "close",
                        .icon = &icon_close,
                        .on_click = cx.on(State.closeSettings, .{}),
                        .label = "Close settings",
                    },
                }),
                // Models has its own scrolling list; the other pages scroll here.
                if (s.page == .models) ui.box(.{ .style = .{
                    .width = .{ .grow = 1 },
                    .height = .{ .grow = 1 },
                    .padding = .{ .bottom = 20 },
                } }, .{PageBody{ .page = s.page }}) else null,
                if (s.page == .models) null else ScrollArea(PageBody){
                    .key = "page",
                    .content = .{ .page = s.page },
                    .thumb = &page_thumb,
                    .content_style = .{ .width = .{ .grow = 1 }, .padding = .{ .right = 10, .bottom = 20 } },
                },
            }),
        }));
    }
};

fn pageName(page: Page) []const u8 {
    for (pages) |entry| if (entry.page == page) return entry.name;
    unreachable;
}

const NavRows = struct {
    current: Page,

    pub fn render(self: NavRows, cx: *Cx) void {
        for (pages, 0..) |entry, index| {
            cx.render(PickRow{
                .index = @intCast(index),
                .label = entry.name,
                .hint = null,
                .selected = entry.page == self.current,
                .on_click = cx.on(State.openPage, .{ .arg = @as(u32, @backingInt(entry.page)) }),
            });
        }
    }
};

const PageBody = struct {
    page: Page,

    pub fn render(self: PageBody, cx: *Cx) void {
        switch (self.page) {
            .general => cx.render(GeneralPage{}),
            .appearance => cx.render(AppearancePage{}),
            .instructions => cx.render(InstructionsPage{}),
            .models => cx.render(ModelsPage{}),
            .api_keys => cx.render(KeysPage{}),
            .about => cx.render(AboutPage{}),
        }
    }
};

fn note(text: []const u8) ui.Text.Element {
    return ui.text(text, .{ .size = fs(-2), .color = rgba(palette.muted), .wrap = .words });
}

fn heading(text: []const u8) ui.Text.Element {
    return ui.text(text, .{ .size = fs(-1), .weight = .semibold, .color = rgba(palette.text) });
}

/// A plain bordered button for actions beside a primary one, such as
/// Cancel. Gooey's secondary button puts text on a mid-gray fill, which
/// is hard to read in both themes.
const QuietButton = struct {
    key: []const u8,
    label: []const u8,
    on_click: gooey.Handler,

    pub fn render(self: QuietButton, cx: *Cx) void {
        const key: gooey.Key = .{ .name = self.key };
        const hovered = cx.hovered(cx.id(key));
        cx.render(ui.box(.{
            .key = key,
            .focusable = true,
            .on_click = self.on_click,
            .style = .{
                // Same size as a medium Button: its padding less the border.
                .padding = .symmetric(23, 9),
                .border = .{ .width = 1, .color = rgba(palette.border) },
                .background = if (hovered) rgba(palette.hover) else null,
                .corner_radius = .all(active_theme.radius_md),
                .alignment = .center,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .button, .label = self.label },
        }, .{
            ui.text(self.label, .{ .size = fs(0), .color = rgba(palette.text) }),
        }));
    }
};

const GeneralPage = struct {
    pub fn render(_: GeneralPage, cx: *Cx) void {
        cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 16 } }, .{
            ui.box(.{ .style = .{ .gap = 4 } }, .{
                heading("Sending"),
                note("Enter sends your message. Shift+Enter starts a new line."),
            }),
            ui.box(.{ .style = .{ .gap = 4 } }, .{
                heading("Threads"),
                note("Threads stay open until you quit Halo."),
            }),
            ui.box(.{ .style = .{ .gap = 4 } }, .{
                heading("Shortcuts"),
                note(if (builtin.os.tag == .macos)
                    "Cmd+B shows or hides the sidebar. Cmd+N starts a new thread."
                else
                    "Ctrl+B shows or hides the sidebar. Ctrl+N starts a new thread."),
            }),
        }));
    }
};

const AppearancePage = struct {
    pub fn render(_: AppearancePage, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 18 } }, .{
            SettingRow{ .label = "Theme", .control = .{
                .key = "theme",
                .options = &.{ "System", "Light", "Dark" },
                .selected = @backingInt(s.theme_mode),
                .method = .theme,
            } },
            SettingRow{ .label = "Font size", .control = .{
                .key = "font",
                .options = &.{ "Small", "Medium", "Large" },
                .selected = @backingInt(s.font_size),
                .method = .font,
            } },
            SettingRow{ .label = "Sidebar", .control = .{
                .key = "sidebar",
                .options = &.{ "Shown", "Hidden" },
                .selected = if (s.sidebar_shown) 0 else 1,
                .method = .sidebar,
            } },
        }));
    }
};

const InstructionsPage = struct {
    pub fn render(_: InstructionsPage, cx: *Cx) void {
        const s = cx.state(State);
        var count_buf: [32]u8 = undefined;
        const count = std.fmt.bufPrint(&count_buf, "{d} / {d}", .{ s.instructions.len, instruction_bytes_max }) catch "";
        cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 10 } }, .{
            note("Halo follows these in every thread. A thread's own instruction is added after them."),
            WrapArea{
                .key = "instructions",
                .placeholder = "For example: Answer in plain, simple English.",
                .bind = &s.instructions,
                .layout = &instructions_layout,
                .rows = 10,
                .padding = 10,
            },
            ui.box(.{ .style = .{ .direction = .row, .width = .{ .grow = 1 }, .alignment = .{ .main = .end } } }, .{
                ui.text(count, .{
                    .size = fs(-3),
                    .color = rgba(if (s.instructions.len > instruction_bytes_max) palette.danger else palette.muted),
                }),
            }),
        }));
    }
};

const SettingRow = struct {
    label: []const u8,
    control: Segmented,

    pub fn render(self: SettingRow, cx: *Cx) void {
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .width = .{ .grow = 1 },
            .alignment = .{ .main = .space_between, .cross = .center },
        } }, .{ heading(self.label), self.control }));
    }
};

/// A row of options where one is chosen.
const Segmented = struct {
    key: []const u8,
    options: []const []const u8,
    selected: u32,
    method: enum { theme, font, sidebar },

    pub fn render(self: Segmented, cx: *Cx) void {
        cx.render(ui.box(.{ .key = .{ .name = self.key }, .style = .{
            .direction = .row,
            .padding = .all(3),
            .gap = 2,
            .corner_radius = .all(9),
            .border = .{ .width = 1, .color = rgba(palette.border) },
        } }, .{SegmentOptions{ .control = self }}));
    }
};

const SegmentOptions = struct {
    control: Segmented,

    pub fn render(self: SegmentOptions, cx: *Cx) void {
        for (self.control.options, 0..) |label, index| {
            const arg: u32 = @intCast(index);
            const handler = switch (self.control.method) {
                .theme => cx.on(State.setThemeMode, .{ .arg = arg }),
                .font => cx.on(State.setFontSize, .{ .arg = arg }),
                .sidebar => cx.on(State.setSidebar, .{ .arg = arg }),
            };
            cx.render(Segment{
                .index = arg,
                .label = label,
                .selected = index == self.control.selected,
                .on_click = handler,
                .width = segmentWidth(self.control.options.len),
            });
        }
    }
};

const segment_gap: f32 = 2;

/// Every control is as wide as a three-option one, and its options share
/// that width evenly, so the controls line up.
fn segmentWidth(count: usize) f32 {
    std.debug.assert(count > 0 and count <= 3);
    const unit: f32 = @floatFromInt(fs(-2) * 5 + 8);
    const total = unit * 3 + segment_gap * 2;
    const n: f32 = @floatFromInt(count);
    return (total - segment_gap * (n - 1)) / n;
}

const Segment = struct {
    index: u32,
    label: []const u8,
    selected: bool,
    on_click: gooey.Handler,
    width: f32,

    pub fn render(self: Segment, cx: *Cx) void {
        const key: gooey.Key = .{ .index = self.index };
        const hovered = cx.hovered(cx.id(key));
        cx.render(ui.box(.{
            .key = key,
            .on_click = self.on_click,
            .style = .{
                .width = .{ .fixed = self.width },
                .padding = .symmetric(0, 6),
                .alignment = .center,
                .corner_radius = .all(6),
                .background = if (self.selected) rgba(palette.sel) else if (hovered) rgba(palette.hover) else null,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .radio, .label = self.label, .checked = self.selected },
        }, .{
            ui.text(self.label, .{
                .size = fs(-2),
                .color = rgba(if (self.selected) palette.text else palette.secondary),
            }),
        }));
    }
};

const ModelsPage = struct {
    pub fn render(_: ModelsPage, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .height = .{ .grow = 1 }, .gap = 10 } }, .{
            ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .padding = .{ .right = 10 } } }, .{
                note("The model new messages use. You can also change it below the composer. Effort applies to reasoning models (GPT 5 and later, and o-series). The list comes from your account."),
            }),
            ScrollArea(ModelRows){
                .key = "model-list",
                .content = .{ .selected = s.modelIndex() },
                .thumb = &models_thumb,
                .gap = 4,
                .content_style = .{ .width = .{ .grow = 1 }, .padding = .{ .right = 10 } },
            },
        }));
    }
};

const KeysPage = struct {
    pub fn render(_: KeysPage, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 24 } }, .{
            ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 8 } }, .{
                heading("ChatGPT"),
                ChatGptStatus{},
                switch (s.auth) {
                    .signed_out => Button{
                        .key = "sign-in",
                        .label = "Sign in with ChatGPT",
                        .on_click = cx.on(State.startSignIn, .{}),
                    },
                    else => null,
                },
                switch (s.auth) {
                    .signed_out => null,
                    .signing_in => QuietButton{
                        .key = "cancel-sign-in",
                        .label = "Cancel",
                        .on_click = cx.on(State.cancelSignIn, .{}),
                    },
                    .signed_in => QuietButton{
                        .key = "sign-out",
                        .label = "Sign out",
                        .on_click = cx.on(State.signOut, .{}),
                    },
                },
            }),
            ui.box(.{ .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .fixed = 1 },
                .background = rgba(palette.border),
            } }, .{}),
            ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 8 } }, .{
                heading("OpenAI API key"),
                KeyStatus{},
                // The key is masked as it is typed, and the field keeps the
                // full width; the buttons sit on their own row.
                WrapArea{
                    .key = "api-key",
                    .placeholder = "sk-...",
                    .bind = &s.key_draft,
                    .layout = &key_layout,
                    .rows = 1,
                    .masked = true,
                    .accessible_name = "OpenAI API key",
                },
                ui.box(.{ .style = .{ .direction = .row, .gap = 8, .padding = .{ .top = 4 }, .alignment = .center_cross } }, .{
                    Button{
                        .key = "save-key",
                        .label = "Save",
                        .disabled = std.mem.trim(u8, s.key_draft, " \t\r\n").len == 0,
                        .on_click = cx.on(State.saveKey, .{}),
                    },
                    if (s.key_state == .rejected and s.previous_key.len > 0) QuietButton{
                        .key = "undo-key",
                        .label = "Undo",
                        .on_click = cx.on(State.undoKey, .{}),
                    } else null,
                    if (settings.api_key.len > 0) QuietButton{
                        .key = "clear-key",
                        .label = "Remove",
                        .on_click = cx.on(State.clearKey, .{}),
                    } else null,
                }),
            }),
        }));
    }
};

const ChatGptStatus = struct {
    pub fn render(_: ChatGptStatus, cx: *Cx) void {
        const s = cx.state(State);
        switch (s.auth) {
            .signed_out => cx.render(note("Use your ChatGPT plan instead of an API key. OpenAI allows this for personal and open-source apps like Halo.")),
            .signed_in => cx.render(note(if (s.email.get()) |email| email else "Signed in.")),
            .signing_in => {
                s.sign_in_link = s.sign_in_url.get() orelse "";
                cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 6 } }, .{
                    SignInSteps{ .step = s.sign_in_step },
                    if (s.sign_in_step == .waiting) note("If your browser did not open, copy this link into it:") else null,
                    if (s.sign_in_step == .waiting) TextInput{
                        .key = "sign-in-link",
                        .bind = &s.sign_in_link,
                        .width = null,
                        .accessible_name = "Sign-in link",
                    } else null,
                }));
            },
        }
    }
};

var key_hint_bytes: [64]u8 = undefined;

const KeyStatus = struct {
    pub fn render(_: KeyStatus, cx: *Cx) void {
        const s = cx.state(State);
        if (s.auth == .signed_in) return cx.render(note("Halo uses your ChatGPT sign-in while you are signed in."));
        if (settings.api_key.len == 0) return cx.render(note("Paste a key from platform.openai.com. Halo keeps it until you quit."));
        switch (s.key_state) {
            .rejected => cx.render(ui.text("OpenAI rejected this key.", .{ .size = fs(-2), .color = rgba(palette.danger) })),
            .checking => cx.render(note("Key saved. Checking it with OpenAI...")),
            .ok => cx.render(note("Key saved and working.")),
            .unchecked => cx.render(note("Key saved. Halo could not reach OpenAI to check it.")),
            .none => cx.render(note("A key is set for this session.")),
        }
        // Only the end of the saved key is shown.
        const key = settings.api_key.get() orelse return;
        const tail = key[key.len - @min(key.len, 4) ..];
        const hint = std.fmt.bufPrint(&key_hint_bytes, "Saved key ends in {s}", .{tail}) catch return;
        cx.render(note(hint));
    }
};

/// The three steps of Sign in with ChatGPT, with the current one in bold.
const SignInSteps = struct {
    step: SignInStep,

    pub fn render(self: SignInSteps, cx: *Cx) void {
        const names = [_][]const u8{ "Opening your browser", "Waiting for you to sign in", "Finishing" };
        const current = @backingInt(self.step);
        for (names, 0..) |name, index| {
            cx.render(ui.text(name, .{
                .size = fs(-2),
                // Segoe UI has no medium face, so the current step is semibold.
                .weight = if (index == current) .semibold else .regular,
                .color = rgba(if (index == current) palette.text else if (index < current) palette.secondary else palette.muted),
            }));
        }
    }
};

const AboutPage = struct {
    pub fn render(_: AboutPage, cx: *Cx) void {
        cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 6 } }, .{
            heading("Halo " ++ version),
            note("A small desktop chat app built with Zig, Gooey and zigai-sdk."),
        }));
    }
};

test "chat model filter" {
    const t = std.testing;
    try t.expect(chatModel("gpt-6.2-sol"));
    try t.expect(chatModel("gpt-5.5"));
    try t.expect(chatModel("o3"));
    try t.expect(!chatModel("gpt-6.2-sol-2026-11-12"));
    try t.expect(!chatModel("gpt-4o-0613"));
    try t.expect(!chatModel("gpt-6-astra-healthcare"));
    try t.expect(!chatModel("gpt-image-2"));
    try t.expect(!chatModel("gpt-4o-realtime-preview"));
    try t.expect(!chatModel("text-embedding-3-large"));
    try t.expect(!chatModel("chat"));
    try t.expect(reasoningModel("gpt-6.2-sol"));
    try t.expect(reasoningModel("gpt-5.5"));
    try t.expect(reasoningModel("o4-mini"));
    try t.expect(!reasoningModel("gpt-4o"));
    try t.expect(!reasoningModel("gpt-4.1-mini"));
    try t.expectEqualStrings("GPT 6.2 sol", Model.of("gpt-6.2-sol").name());
}
