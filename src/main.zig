//! Halo: a small desktop chat app.
//!
//! The UI is built with Gooey. Replies come from the OpenAI API through
//! zigai-sdk, streamed in by a Gooey background job.
const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");
const zigai = @import("zigai");

const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const Button = components.Button;
const TextInput = components.TextInput;

const default_model = "gpt-4o-mini";
const system_prompt = "You are Halo, a helpful assistant. Keep answers clear and short.";

const message_count_max = 128;
const text_bytes_max = 128 * 1024;
const setting_bytes_max = 512;

/// Pressing Enter in the input box sends the message.
const Send = struct {};

const Role = enum { user, assistant };

const Entry = struct {
    role: Role,
    start: u32,
    len: u32,
};

/// The conversation. It lives outside `State` because the reply job reads it.
/// The job only reads entries before its own reply, and the main thread only
/// writes the reply entry while a job runs, so they never touch the same bytes.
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

var conversation: Conversation = .{};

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

/// Settings read from the environment at startup. Written once in `onInit`.
var settings: struct {
    api_key: Setting = .{},
    base_url: Setting = .{},
    model: Setting = .{},
} = .{};

/// Background job that streams one reply.
pub const Reply = struct {
    pub const Input = struct {
        /// How many conversation entries to send.
        count: u32,
    };
    pub const Result = struct {
        len: u16,
        bytes: [512]u8,
    };
    pub const posts_max: u32 = 16;

    const Job = gooey.Job(Result);

    pub fn run(input: *const Input, job: *Job) !void {
        const gpa = std.heap.smp_allocator;
        var client = try zigai.Client.init(gpa, job.io(), .{
            .api_key = settings.api_key.get(),
            .base_url = settings.base_url.get(),
        });
        defer client.deinit();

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

        var stream = try client.chat().completions().createStream(.{
            .model = settings.model.get() orelse default_model,
            .messages = messages.items,
        }, .{});
        defer stream.deinit();

        while (try stream.next()) |chunk| {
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
};

pub const State = struct {
    draft: []const u8 = "",
    reply: ?gooey.JobId = null,
    status_bytes: [160]u8 = undefined,
    status_len: u32 = 0,

    pub fn onInit(self: *State, init: gooey.Init, _: *Effects) void {
        if (init.environ.get("OPENAI_API_KEY")) |key| settings.api_key.set(key);
        if (init.environ.get("OPENAI_BASE_URL")) |url| settings.base_url.set(url);
        if (init.environ.get("HALO_MODEL")) |model| settings.model.set(model);
        if (settings.api_key.len == 0) self.setStatus("Set OPENAI_API_KEY and restart Halo to start chatting.", .{});
    }

    pub fn send(self: *State, effects: *Effects) void {
        if (self.reply != null) return;
        const text = std.mem.trim(u8, self.draft, " \t\r\n");
        if (text.len == 0) return;
        if (settings.api_key.len == 0) return;
        if (!conversation.hasRoom(text.len)) {
            return self.setStatus("This chat is full. Restart Halo to start a new one.", .{});
        }

        conversation.push(.user, text);
        const sent = conversation.count;
        conversation.push(.assistant, "");
        self.reply = effects.spawn(Reply, &.{ .count = sent }, .{
            .on_result = effects.handler(State.onChunk),
            .on_done = effects.handler(State.onDone),
        }) catch |err| switch (err) {
            error.JobBusy => {
                dropFailedTurn();
                return self.setStatus("Halo is busy. Try again in a moment.", .{});
            },
        };
        self.draft = "";
        self.status_len = 0;
    }

    pub fn onChunk(_: *State, effects: *Effects) void {
        const chunk = effects.jobResult(Reply).?;
        conversation.extendLast(chunk.bytes[0..chunk.len]);
    }

    pub fn onDone(self: *State, effects: *Effects) void {
        self.reply = null;
        switch (effects.jobDone().?.outcome) {
            .finished => {},
            .cancelled => dropFailedTurn(),
            .failed => |err| {
                dropFailedTurn();
                self.setStatus("Error: {t}", .{err});
            },
        }
    }

    fn setStatus(self: *State, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.status_bytes, format, args) catch self.status_bytes[0..0];
        self.status_len = @intCast(text.len);
    }

    fn status(self: *const State) []const u8 {
        return self.status_bytes[0..self.status_len];
    }
};

/// Removes an unanswered turn so the next request stays valid.
fn dropFailedTurn() void {
    conversation.dropLast(); // the partial reply
    conversation.dropLast(); // the user message
}

pub const App = gooey.App(State, render, .{
    .title = "Halo",
    .width = 640,
    .height = 720,
    .min_width = 360,
    .min_height = 400,
    .limits = .standard,
    .jobs = &.{Reply},
    .on_init = State.onInit,
    .keymap = gooey.keymaps.text_default ++ &[_]gooey.keymaps.Binding{
        .{ .keys = "enter", .action = ui.action(Send), .key_context = gooey.keymaps.context_input },
    },
});

pub const main = App.main;

pub fn render(cx: *Cx) void {
    const s = cx.state(State);
    cx.render(ui.box(.{ .style = .{
        .width = .{ .grow = 1 },
        .height = .{ .grow = 1 },
        .padding = .all(16),
        .gap = 12,
    } }, .{
        ui.box(.{ .key = .{ .name = "transcript" }, .style = .{
            .width = .{ .grow = 1 },
            .height = .{ .grow = 1 },
            .gap = 12,
            .scroll = .{ .anchor = .end },
        } }, .{Transcript{}}),
        ui.when(s.status_len > 0, statusLine),
        ui.box(.{
            .actions = &.{.{ .action = ui.action(Send), .handler = cx.on(State.send, .{}) }},
            .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .gap = 8,
                .alignment = .center_cross,
            },
        }, .{
            TextInput{
                .key = "message",
                .placeholder = "Message Halo",
                .bind = &s.draft,
                .width = null,
            },
            Button{
                .label = "Send",
                .disabled = s.reply != null,
                .on_click = cx.on(State.send, .{}),
            },
        }),
    }));
}

fn statusLine(cx: *Cx) void {
    const s = cx.state(State);
    cx.render(ui.text(s.status(), .{ .size = 13, .color = .muted, .wrap = .words }));
}

const Transcript = struct {
    pub fn render(_: Transcript, cx: *Cx) void {
        for (conversation.entries[0..conversation.count], 0..) |entry, index| {
            cx.render(Bubble{ .entry = entry, .index = @intCast(index) });
        }
    }
};

const Bubble = struct {
    entry: Entry,
    index: u32,

    pub fn render(self: Bubble, cx: *Cx) void {
        const from_user = self.entry.role == .user;
        const body = conversation.text(self.entry);
        cx.render(ui.box(.{ .key = .{ .index = self.index }, .style = .{
            .width = .{ .grow = 1 },
            .padding = .all(10),
            .gap = 4,
            .background = if (from_user) .surface else .bg,
            .corner_radius = .all(8),
        } }, .{
            ui.text(if (from_user) "You" else "Halo", .{ .size = 12, .weight = .semibold, .color = .muted }),
            ui.text(if (body.len == 0) "\u{2026}" else body, .{ .size = 15, .wrap = .words }),
        }));
    }
};
