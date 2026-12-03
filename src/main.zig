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

const Model = struct { name: []const u8, id: []const u8, reasoning: bool };

const models = [_]Model{
    .{ .name = "GPT 4o mini", .id = "gpt-4o-mini", .reasoning = false },
    .{ .name = "GPT 4o", .id = "gpt-4o", .reasoning = false },
    .{ .name = "GPT 4.1", .id = "gpt-4.1", .reasoning = false },
    .{ .name = "GPT 4.1 mini", .id = "gpt-4.1-mini", .reasoning = false },
    .{ .name = "GPT 4.1 nano", .id = "gpt-4.1-nano", .reasoning = false },
    .{ .name = "o4 mini", .id = "o4-mini", .reasoning = true },
    .{ .name = "o3", .id = "o3", .reasoning = true },
    .{ .name = "o3 mini", .id = "o3-mini", .reasoning = true },
};

const Effort = struct { name: []const u8, hint: []const u8, value: []const u8 };

const efforts = [_]Effort{
    // o-series models take low, medium or high, so Minimal is sent as low.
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

const Thread = struct {
    conversation: Conversation = .{},
    title_bytes: [title_bytes_max]u8 = undefined,
    title_len: u8 = 0,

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

fn openDataDir(io: std.Io) !std.Io.Dir {
    const path = settings.data_path.get() orelse return error.NoDataDir;
    return std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
}

// ---------------------------------------------------------------- jobs

/// Background job that streams one reply.
pub const Reply = struct {
    pub const Input = struct {
        thread: u32,
        /// How many entries of the thread to send.
        count: u32,
        model: u32,
        effort: u32,
        chatgpt: bool,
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
            .api_key = if (input.chatgpt) null else settings.api_key.get(),
            .api_key_provider = if (session) |*s| s.apiKeyProvider() else null,
            .base_url = if (input.chatgpt) null else settings.base_url.get(),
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

        const model = models[input.model];
        var stream = client.chat().completions().createStream(.{
            .model = model.id,
            .messages = messages.items,
            .reasoning_effort = if (model.reasoning) efforts[input.effort].value else null,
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
        kind: enum(u8) { url, email },
        len: u16,
        bytes: [2048]u8,
    };
    pub const posts_max: u32 = 2;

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

        var callback = try server.wait(io, &sign_in, .{});
        defer callback.deinit(gpa);
        if (client_id == null) try dir.writeFile(io, .{ .sub_path = client_id_file, .data = callback.client_id });

        var http: zigai.transport.StdTransport = .init(gpa, io);
        defer http.deinit();
        var creds = try sign_in.exchange(io, http.transport(), &callback, .{});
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
    reply: ?gooey.JobId = null,
    reply_thread: u32 = 0,

    model: u32 = 0,
    effort: u32 = 2,
    selector_open: bool = false,

    settings_open: bool = false,
    page: Page = .appearance,
    theme_mode: ThemeMode = .system,
    font_size: FontSize = .medium,
    sidebar_shown: bool = true,

    auth: Auth = .signed_out,
    sign_in: ?gooey.JobId = null,
    sign_in_url: Setting = .{},
    email: Setting = .{},

    status_bytes: [160]u8 = undefined,
    status_len: u32 = 0,

    pub fn onInit(self: *State, init: gooey.Init, effects: *Effects) void {
        main_io = init.io;
        if (init.environ.get("OPENAI_API_KEY")) |key| settings.api_key.set(key);
        if (init.environ.get("OPENAI_BASE_URL")) |url| settings.base_url.set(url);
        if (init.environ.get("HALO_MODEL")) |id| {
            for (models, 0..) |model, index| {
                if (std.mem.eql(u8, model.id, id)) self.model = @intCast(index);
            }
        }
        setDataPath(init.environ);
        self.loadAccount(init.io);
        threads[0] = .{};
        thread_count = 1;
        self.applyTheme(effects);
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

    // ---- threads

    pub fn newThread(self: *State) void {
        if (threads[self.active].conversation.count == 0) return;
        if (thread_count == thread_count_max) {
            return self.setStatus("You have reached {d} threads. Restart Halo to clear them.", .{thread_count_max});
        }
        threads[thread_count] = .{};
        self.active = thread_count;
        thread_count += 1;
        self.draft = "";
        self.status_len = 0;
    }

    pub fn openThread(self: *State, index: u32) void {
        std.debug.assert(index < thread_count);
        self.active = index;
        self.status_len = 0;
    }

    // ---- sending

    pub fn send(self: *State, effects: *Effects) void {
        if (self.reply != null) return;
        const text = std.mem.trim(u8, self.draft, " \t\r\n");
        if (text.len == 0) return;
        if (!self.canSend()) {
            return self.setStatus("Sign in with ChatGPT or add an API key in Settings to start chatting.", .{});
        }
        const thread = &threads[self.active];
        const conversation = &thread.conversation;
        if (!conversation.hasRoom(text.len)) {
            return self.setStatus("This thread is full. Start a new one.", .{});
        }

        if (conversation.count == 0) thread.setTitle(text);
        conversation.push(.user, text);
        const sent = conversation.count;
        conversation.push(.assistant, "");
        self.reply = effects.spawn(Reply, &.{
            .thread = self.active,
            .count = sent,
            .model = self.model,
            .effort = self.effort,
            .chatgpt = self.auth == .signed_in,
        }, .{
            .on_result = effects.handler(State.onChunk),
            .on_done = effects.handler(State.onDone),
        }) catch |err| switch (err) {
            error.JobBusy => {
                dropFailedTurn(self.active);
                return self.setStatus("Halo is busy. Try again in a moment.", .{});
            },
        };
        self.reply_thread = self.active;
        self.draft = "";
        self.status_len = 0;
    }

    pub fn stop(self: *State, effects: *Effects) void {
        if (self.reply) |id| effects.cancelJob(id);
    }

    pub fn onChunk(self: *State, effects: *Effects) void {
        const chunk = effects.jobResult(Reply).?;
        threads[self.reply_thread].conversation.extendLast(chunk.bytes[0..chunk.len]);
    }

    pub fn onDone(self: *State, effects: *Effects) void {
        self.reply = null;
        const conversation = &threads[self.reply_thread].conversation;
        const partial = conversation.entries[conversation.count - 1].len > 0;
        switch (effects.jobDone().?.outcome) {
            .finished => {},
            // Keep what arrived before Stop; drop the turn if nothing did.
            .cancelled => if (!partial) dropFailedTurn(self.reply_thread),
            .failed => |err| {
                dropFailedTurn(self.reply_thread);
                if (err == error.SignInExpired) {
                    self.signOut();
                    self.setStatus("Your ChatGPT sign-in expired. Sign in again in Settings.", .{});
                } else if (err == error.PlanUsageNotGranted) {
                    self.setStatus("Your ChatGPT plan does not allow this app yet.", .{});
                } else {
                    self.setStatus("Error: {t}", .{err});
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
        std.debug.assert(index < models.len);
        self.model = index;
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

    pub fn saveKey(self: *State) void {
        if (self.reply != null) return;
        const key = std.mem.trim(u8, self.key_draft, " \t\r\n");
        settings.api_key.set(key);
        self.key_draft = "";
    }

    pub fn clearKey(self: *State) void {
        if (self.reply != null) return;
        settings.api_key.len = 0;
    }

    // ---- ChatGPT sign-in

    pub fn startSignIn(self: *State, effects: *Effects) void {
        if (self.sign_in != null or self.auth == .signed_in) return;
        self.sign_in = effects.spawn(SignIn, &.{}, .{
            .on_result = effects.handler(State.onSignInResult),
            .on_done = effects.handler(State.onSignInDone),
        }) catch return self.setStatus("Halo is busy. Try again in a moment.", .{});
        self.auth = .signing_in;
        self.sign_in_url.len = 0;
        self.status_len = 0;
    }

    pub fn cancelSignIn(self: *State, effects: *Effects) void {
        if (self.sign_in) |id| effects.cancelJob(id);
    }

    pub fn onSignInResult(self: *State, effects: *Effects) void {
        const result = effects.jobResult(SignIn).?;
        const value = result.bytes[0..result.len];
        switch (result.kind) {
            .url => self.sign_in_url.set(value),
            .email => self.email.set(value),
        }
    }

    pub fn onSignInDone(self: *State, effects: *Effects) void {
        self.sign_in = null;
        switch (effects.jobDone().?.outcome) {
            .finished => self.auth = .signed_in,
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
        if (self.reply != null) return;
        self.auth = .signed_out;
        self.email.len = 0;
        const io = main_io orelse return;
        var dir = openDataDir(io) catch return;
        defer dir.close(io);
        // Keep the host id and client id so the next sign-in reuses them.
        dir.deleteFile(io, creds_file) catch {};
    }

    fn setStatus(self: *State, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.status_bytes, format, args) catch self.status_bytes[0..0];
        self.status_len = @intCast(text.len);
    }

    fn status(self: *const State) []const u8 {
        return self.status_bytes[0..self.status_len];
    }

    fn thinking(self: *const State) bool {
        if (self.reply == null or self.reply_thread != self.active) return false;
        const conversation = &threads[self.active].conversation;
        return conversation.entries[conversation.count - 1].len == 0;
    }
};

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

/// Removes an unanswered turn so the next request stays valid.
fn dropFailedTurn(thread: u32) void {
    const conversation = &threads[thread].conversation;
    conversation.dropLast(); // the reply
    conversation.dropLast(); // the user message
    if (conversation.count == 0) threads[thread].title_len = 0;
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
    .jobs = &.{ Reply, SignIn },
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
                .width = .{ .grow = 1 },
                .padding = .symmetric(10, 8),
                .corner_radius = .all(8),
                .background = background,
                .cursor = .pointer,
            },
            .a11y = .{ .role = .button, .label = threads[self.index].title(), .selected = self.active },
        }, .{
            ui.text(threads[self.index].title(), .{
                .size = 14,
                .color = rgba(if (self.active) palette.text else palette.secondary),
                .overflow = .ellipsis,
            }),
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
            ui.box(.{ .key = .{ .name = "transcript" }, .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
                .alignment = .{ .cross = .center },
                // An empty thread does not scroll, so no stray scrollbar shows.
                .scroll = if (empty) null else .{ .y = true, .anchor = .end },
            } }, .{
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
        const conversation = &threads[s.active].conversation;
        if (conversation.count == 0) {
            const prompt = if (s.canSend()) "How can I help?" else "Sign in with ChatGPT or add an API key in Settings.";
            cx.render(ui.text(prompt, .{ .size = 22, .weight = .semibold, .color = rgba(palette.secondary) }));
            return;
        }
        for (conversation.entries[0..conversation.count], 0..) |entry, index| {
            const last = index + 1 == conversation.count;
            if (entry.role == .assistant and entry.len == 0 and last) {
                if (s.thinking()) cx.render(Thinking{});
                continue;
            }
            cx.render(Message{ .entry = entry, .body = conversation.text(entry), .index = @intCast(index) });
        }
    }
};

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

/// Muted "Thinking" text that gently pulses until the first words arrive.
const Thinking = struct {
    pub fn render(_: Thinking, cx: *Cx) void {
        const seconds = @as(f64, @floatFromInt(cx.now() % (60 * std.time.ns_per_s))) / std.time.ns_per_s;
        const wave: f32 = @floatCast(0.5 + 0.5 * @sin(seconds * std.math.tau / 1.6));
        cx.requestRenderAfter(33);
        cx.render(ui.text("Thinking", .{
            .size = cx.theme().font_size_base,
            .color = rgba(palette.muted.withAlpha(0.45 + 0.55 * wave)),
        }));
    }
};

// ---------------------------------------------------------------- composer

const Composer = struct {
    pub fn render(_: Composer, cx: *Cx) void {
        const s = cx.state(State);
        const lines: u16 = @intCast(@min(std.mem.count(u8, s.draft, "\n") + 1, 8));
        const busy = s.reply != null;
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
            ui.text(models[s.model].name, .{ .size = 13, .weight = .semibold, .color = rgba(palette.secondary) }),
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
                } }, .{ModelRows{ .selected = s.model }}),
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
    selected: u32,

    pub fn render(self: ModelRows, cx: *Cx) void {
        for (models, 0..) |model, index| {
            cx.render(PickRow{
                .index = @intCast(index),
                .label = model.name,
                .hint = null,
                .selected = index == self.selected,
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
            note("The model new messages use. You can also change it below the composer. Effort only applies to o-series models."),
            ui.box(.{ .key = .{ .name = "model-list" }, .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
                .gap = 4,
                .scroll = .{ .y = true },
            } }, .{ModelRows{ .selected = s.model }}),
        }));
    }
};

const KeysPage = struct {
    pub fn render(_: KeysPage, cx: *Cx) void {
        const s = cx.state(State);
        const busy = s.reply != null;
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
                        .disabled = busy,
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
                note(if (s.auth == .signed_in)
                    "Halo uses your ChatGPT sign-in while you are signed in."
                else if (settings.api_key.len > 0)
                    "A key is set for this session."
                else
                    "Paste a key from platform.openai.com. Halo keeps it until you quit."),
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
                        .disabled = busy or s.key_draft.len == 0,
                        .on_click = cx.on(State.saveKey, .{}),
                    },
                    if (settings.api_key.len > 0) Button{
                        .key = "clear-key",
                        .label = "Remove",
                        .variant = .secondary,
                        .disabled = busy,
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
            .signing_in => cx.render(ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .gap = 6 } }, .{
                note("Finish signing in in your browser. If it did not open, visit this link:"),
                ui.text(s.sign_in_url.get() orelse "Starting...", .{
                    .size = 12,
                    .color = rgba(palette.secondary),
                    .wrap = .words,
                    .line_count_max = 3,
                    .overflow = .ellipsis,
                }),
            })),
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
