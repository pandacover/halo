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

const version = "0.1.0";
const system_prompt = "You are Halo, a helpful assistant. Keep answers clear and short.";

const thread_count_max = 24;
const message_count_max = 128;
const text_bytes_max = 64 * 1024;
const setting_bytes_max = 2048;
const title_bytes_max = 64;

const sidebar_width: f32 = 272;
const chat_width_max: f32 = 680;
const selector_width: f32 = 440;
const selector_height: f32 = 300;

const host_id_file = "chatgpt-host-id";
const client_id_file = "chatgpt-client-id";
const creds_file = "chatgpt-auth.json";

/// Enter sends the message. Shift+Enter adds a new line.
const Send = struct {};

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
    .sel = hex(0xe6e6e6),
    .hover = hex(0xf3f3f3),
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
    .sel = hex(0x2a2a2a),
    .hover = hex(0x1b1b1b),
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
};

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
        try messages.append(gpa, .system(system_prompt));
        for (conversation.entries[0..input.count]) |entry| {
            const content = conversation.text(entry);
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

        var callback = try waitForCallback(&server, io, &sign_in);
        defer callback.deinit(gpa);
        if (client_id == null) try dir.writeFile(io, .{ .sub_path = client_id_file, .data = callback.client_id });
        if (!postText(job, .finishing, "")) return error.Canceled;

        var transport: zigai.transport.StdTransport = .init(gpa, io);
        defer transport.deinit();
        var creds = try sign_in.exchange(io, transport.transport(), &callback, .{});
        defer creds.deinit(gpa);
        try creds.save(gpa, io, dir, creds_file);
        _ = postText(job, .email, creds.email orelse "");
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
    try select.concurrent(.read, readHeadBlocking, .{ io, stream, buf });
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
const Page = enum(u32) { general, appearance, models, api_keys, about };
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

    pub fn onInit(self: *State, init: gooey.Init, effects: *Effects) void {
        main_io = init.io;
        http = .init(std.heap.smp_allocator, init.io);
        http_ready = true;
        if (init.environ.get("OPENAI_API_KEY")) |key| settings.api_key.set(key);
        if (init.environ.get("OPENAI_BASE_URL")) |url| settings.base_url.set(url);
        useFallbackModels();
        self.model = .of(&model_table[0]);
        if (init.environ.get("HALO_MODEL")) |id| self.model = .of(&Model.of(id));
        setDataPath(init.environ);
        self.loadAccount(init.io);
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
        if (text.len == 0) return;
        if (!self.canSend()) {
            return self.setStatus("Sign in with ChatGPT or add an API key in Settings to start chatting.", .{});
        }
        const conversation = &thread.conversation;
        if (!conversation.hasRoom(text.len)) {
            return self.setStatus("This thread is full. Start a new one.", .{});
        }

        // Optimistic: the message shows and the composer clears right away.
        if (conversation.count == 0) thread.setTitle(text);
        conversation.push(.user, text);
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
    }

    pub fn openPage(self: *State, page: u32) void {
        self.page = @fromBackingInt(@intCast(page));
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
        .{ .keys = "enter", .action = ui.action(Send), .key_context = gooey.keymaps.context_area },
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
    cx.render(ui.box(.{ .style = .{
        .direction = .row,
        .width = .{ .grow = 1 },
        .height = .{ .grow = 1 },
        .background = rgba(palette.bg),
    } }, .{
        ui.when(s.sidebar_shown, sidebar),
        ChatView{},
        SettingsModal{},
    }));
}

fn sidebar(cx: *Cx) void {
    const s = cx.state(State);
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
                .padding = .{ .left = 6 },
            } }, .{
                iconBox(&icon_search, 16),
                TextInput{
                    .key = "search",
                    .placeholder = "Search threads",
                    .bind = &s.search,
                    .width = null,
                    .padding = 6,
                    .border_width = 0,
                    .accessible_name = "Search threads",
                },
                IconButton{
                    .key = "new-thread",
                    .icon = &icon_plus,
                    .on_click = cx.on(State.newThread, .{}),
                    .label = "New thread",
                },
            }),
            ui.box(.{ .style = .{ .padding = .{ .left = 10, .top = 8, .bottom = 2 } } }, .{
                ui.text("Today", .{ .size = 12, .color = rgba(palette.muted), .weight = .semibold }),
            }),
            ui.box(.{ .key = .{ .name = "threads" }, .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
                .gap = 4,
                .scroll = .{ .y = true },
            } }, .{ThreadList{}}),
            ProfilePill{},
        }),
        ui.box(.{ .style = .{
            .width = .{ .fixed = 1 },
            .height = .{ .grow = 1 },
            .background = rgba(palette.border),
        } }, .{}),
    }));
}

const ThreadList = struct {
    pub fn render(_: ThreadList, cx: *Cx) void {
        const s = cx.state(State);
        const query = std.mem.trim(u8, s.search, " ");
        var index = thread_count;
        // Newest first.
        while (index > 0) {
            index -= 1;
            const thread = &threads[index];
            if (query.len > 0 and !containsIgnoreCase(thread.title(), query)) continue;
            cx.render(ThreadRow{ .index = index, .active = index == s.active });
        }
    }
};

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
                    .size = 14,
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
                ui.text(initialOf(name), .{ .size = 13, .weight = .semibold, .color = rgba(palette.bg) }),
            }),
            ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 2 } }, .{
                ui.text(name, .{ .size = 13, .weight = .semibold, .color = rgba(palette.text), .overflow = .ellipsis }),
                ui.text("Settings", .{ .size = 12, .color = rgba(palette.muted) }),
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
        cx.render(ui.box(.{ .style = .{
            .width = .{ .grow = 1 },
            .height = .{ .grow = 1 },
            .alignment = .{ .cross = .center },
        } }, .{
            ui.box(.{
                .key = .{ .name = "transcript" },
                .style = .{
                    .width = .{ .grow = 1 },
                    .height = .{ .grow = 1 },
                    .alignment = .{ .cross = .center },
                    // An empty thread does not scroll, so no stray scrollbar shows.
                    .scroll = if (empty) null else .{ .y = true, .anchor = .end },
                },
            }, .{
                ui.box(.{ .style = .{
                    .width = .{ .grow = 1 },
                    .width_max = chat_width_max,
                    .height = if (empty) .{ .grow = 1 } else .fit,
                    .padding = .{ .left = 24, .right = 24, .top = 32, .bottom = 16 },
                    .gap = 24,
                    .alignment = if (empty) .center else .start,
                } }, .{Transcript{}}),
            }),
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
        ui.text(s.status(), .{ .size = 13, .color = rgba(palette.danger), .wrap = .words }),
    }));
}

const Transcript = struct {
    pub fn render(_: Transcript, cx: *Cx) void {
        const s = cx.state(State);
        const thread = &threads[s.active];
        const conversation = &thread.conversation;
        if (conversation.count == 0) {
            const prompt = if (s.canSend()) "How can I help?" else "Sign in with ChatGPT or add an API key in Settings.";
            cx.render(ui.text(prompt, .{ .size = 22, .weight = .semibold, .color = rgba(palette.secondary) }));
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

    pub fn render(self: Message, cx: *Cx) void {
        const size = cx.theme().font_size_base;
        const text = ui.text(self.body, .{ .size = size, .color = rgba(palette.text), .wrap = .words });
        if (self.entry.role == .assistant) {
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
            .size = cx.theme().font_size_base,
            .color = rgba(palette.muted.withAlpha(0.45 + 0.55 * wave)),
        }));
    }
};

/// Shown under a message that got no reply, with a way to send it again.
const FailedNote = struct {
    text: []const u8,

    pub fn render(self: FailedNote, cx: *Cx) void {
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .width = .{ .grow = 1 },
            .gap = 10,
            .alignment = .{ .main = .end, .cross = .center },
        } }, .{
            ui.text(self.text, .{ .size = 13, .color = rgba(palette.danger), .wrap = .words }),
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
            ui.text("Retry", .{ .size = 13, .weight = .semibold, .color = rgba(palette.text) }),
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
        const lines: u16 = @intCast(@min(std.mem.count(u8, s.draft, "\n") + 1, 8));
        const busy = threads[s.active].busy();
        cx.render(ui.box(.{ .style = .{
            .width = .{ .grow = 1 },
            .width_max = chat_width_max,
            .padding = .{ .left = 24, .right = 24, .bottom = 16 },
            .gap = 6,
        } }, .{
            ui.box(.{
                .actions = &.{.{ .action = ui.action(Send), .handler = cx.on(State.send, .{}) }},
                .style = .{
                    .direction = .row,
                    .width = .{ .grow = 1 },
                    .padding = .all(6),
                    .gap = 4,
                    .alignment = .{ .cross = .end },
                    .background = rgba(palette.surface),
                    .border = .{ .width = 1, .color = rgba(palette.border) },
                    .corner_radius = .all(12),
                },
            }, .{
                ComposerProbe{},
                TextArea{
                    .key = "composer",
                    .placeholder = "Message Halo",
                    .bind = &s.draft,
                    .width = null,
                    .rows = lines,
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
            }),
            ModelSelector{},
        }));
    }
};

const ModelSelector = struct {
    pub fn render(_: ModelSelector, cx: *Cx) void {
        const s = cx.state(State);
        const key: gooey.Key = .{ .name = "selector" };
        const hovered = cx.hovered(cx.id(key));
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
            ui.text(s.modelName(), .{ .size = 13, .weight = .semibold, .color = rgba(palette.secondary) }),
            ui.text(efforts[s.effort].name, .{ .size = 13, .color = rgba(palette.muted) }),
            iconBox(&icon_chevron, 14),
            if (s.selector_open) SelectorPopover{} else null,
        }));
    }
};

/// Opens upward from the selector: Model on the left, Effort on the right.
const SelectorPopover = struct {
    pub fn render(_: SelectorPopover, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{
            .key = .{ .name = "popover" },
            .layer = .{
                .kind = .popover,
                .anchor = .{ .parent = .{ .y = -(selector_height + 8) } },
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
            ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .height = .{ .grow = 1 }, .padding = .all(6), .gap = 4 } }, .{
                PaneTitle{ .title = "Model" },
                ui.box(.{ .key = .{ .name = "models" }, .style = .{
                    .width = .{ .grow = 1 },
                    .height = .{ .grow = 1 },
                    .gap = 4,
                    .scroll = .{ .y = true },
                } }, .{ModelRows{ .selected = s.modelIndex() }}),
            }),
            ui.box(.{ .style = .{
                .width = .{ .fixed = 1 },
                .height = .{ .grow = 1 },
                .background = rgba(palette.border),
            } }, .{}),
            ui.box(.{ .style = .{ .width = .{ .fixed = 200 }, .height = .{ .grow = 1 }, .padding = .all(6), .gap = 4 } }, .{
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
            ui.text(self.title, .{ .size = 12, .weight = .semibold, .color = rgba(palette.muted) }),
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
            ui.text(self.label, .{ .size = 14, .color = rgba(palette.text) }),
            if (self.hint) |hint| ui.text(hint, .{ .size = 13, .color = rgba(palette.muted) }) else null,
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
            .backdrop = Color.rgba(0, 0, 0, 0.45),
            .content_max_width = 760,
            .content_padding = 0,
            .content_background = palette.bg,
            .content_corner_radius = 14,
            .accessible_name = "Settings",
        });
    }
};

const pages = [_]struct { page: Page, name: []const u8 }{
    .{ .page = .general, .name = "General" },
    .{ .page = .appearance, .name = "Appearance" },
    .{ .page = .models, .name = "Models" },
    .{ .page = .api_keys, .name = "API keys" },
    .{ .page = .about, .name = "About" },
};

const SettingsPanel = struct {
    pub fn render(_: SettingsPanel, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .width = .{ .fixed = 760 },
            .height = .{ .fixed = 520 },
            .border = .{ .width = 1, .color = rgba(palette.border) },
            .corner_radius = .all(14),
        } }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = 200 },
                .height = .{ .grow = 1 },
                .padding = .all(12),
                .gap = 4,
            } }, .{
                ui.box(.{ .style = .{ .padding = .{ .left = 10, .top = 6, .bottom = 10 } } }, .{
                    ui.text("Settings", .{ .size = 16, .weight = .semibold, .color = rgba(palette.text) }),
                }),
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
                .padding = .all(24),
                .gap = 20,
            } }, .{
                ui.box(.{ .style = .{
                    .direction = .row,
                    .width = .{ .grow = 1 },
                    .alignment = .{ .main = .space_between, .cross = .center },
                } }, .{
                    ui.text(pageName(s.page), .{ .size = 18, .weight = .semibold, .color = rgba(palette.text) }),
                    IconButton{
                        .key = "close",
                        .icon = &icon_close,
                        .on_click = cx.on(State.closeSettings, .{}),
                        .label = "Close settings",
                    },
                }),
                PageBody{ .page = s.page },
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
            .models => cx.render(ModelsPage{}),
            .api_keys => cx.render(KeysPage{}),
            .about => cx.render(AboutPage{}),
        }
    }
};

fn note(text: []const u8) ui.Text.Element {
    return ui.text(text, .{ .size = 13, .color = rgba(palette.muted), .wrap = .words });
}

fn heading(text: []const u8) ui.Text.Element {
    return ui.text(text, .{ .size = 14, .weight = .semibold, .color = rgba(palette.text) });
}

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
            });
        }
    }
};

const Segment = struct {
    index: u32,
    label: []const u8,
    selected: bool,
    on_click: gooey.Handler,

    pub fn render(self: Segment, cx: *Cx) void {
        const key: gooey.Key = .{ .index = self.index };
        const hovered = cx.hovered(cx.id(key));
        cx.render(ui.box(.{
            .key = key,
            .on_click = self.on_click,
            .style = .{
                .padding = .symmetric(12, 6),
                .corner_radius = .all(6),
                .background = if (self.selected) rgba(palette.sel) else if (hovered) rgba(palette.hover) else null,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .radio, .label = self.label, .checked = self.selected },
        }, .{
            ui.text(self.label, .{
                .size = 13,
                .color = rgba(if (self.selected) palette.text else palette.secondary),
            }),
        }));
    }
};

const ModelsPage = struct {
    pub fn render(_: ModelsPage, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .height = .{ .grow = 1 }, .gap = 10 } }, .{
            note("The model new messages use. You can also change it below the composer. Effort applies to reasoning models (GPT 5 and later, and o-series). The list comes from your account."),
            ui.box(.{ .key = .{ .name = "model-list" }, .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
                .gap = 4,
                .scroll = .{ .y = true },
            } }, .{ModelRows{ .selected = s.modelIndex() }}),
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
                    .signing_in => Button{
                        .key = "cancel-sign-in",
                        .label = "Cancel",
                        .variant = .secondary,
                        .on_click = cx.on(State.cancelSignIn, .{}),
                    },
                    .signed_in => Button{
                        .key = "sign-out",
                        .label = "Sign out",
                        .variant = .secondary,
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
                ui.box(.{ .style = .{ .direction = .row, .width = .{ .grow = 1 }, .gap = 8, .alignment = .center_cross } }, .{
                    TextInput{
                        .key = "api-key",
                        .placeholder = "sk-...",
                        .bind = &s.key_draft,
                        .width = null,
                        .accessible_name = "OpenAI API key",
                    },
                    Button{
                        .key = "save-key",
                        .label = "Save",
                        .disabled = s.key_draft.len == 0,
                        .on_click = cx.on(State.saveKey, .{}),
                    },
                    if (s.key_state == .rejected and s.previous_key.len > 0) Button{
                        .key = "undo-key",
                        .label = "Undo",
                        .variant = .secondary,
                        .on_click = cx.on(State.undoKey, .{}),
                    } else null,
                    if (settings.api_key.len > 0) Button{
                        .key = "clear-key",
                        .label = "Remove",
                        .variant = .secondary,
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

const KeyStatus = struct {
    pub fn render(_: KeyStatus, cx: *Cx) void {
        const s = cx.state(State);
        if (s.auth == .signed_in) return cx.render(note("Halo uses your ChatGPT sign-in while you are signed in."));
        if (settings.api_key.len == 0) return cx.render(note("Paste a key from platform.openai.com. Halo keeps it until you quit."));
        switch (s.key_state) {
            .rejected => cx.render(ui.text("OpenAI rejected this key.", .{ .size = 13, .color = rgba(palette.danger) })),
            .checking => cx.render(note("Key saved. Checking it with OpenAI...")),
            .ok => cx.render(note("Key saved and working.")),
            .unchecked => cx.render(note("Key saved. Halo could not reach OpenAI to check it.")),
            .none => cx.render(note("A key is set for this session.")),
        }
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
                .size = 13,
                .weight = if (index == current) .medium else .regular,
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
