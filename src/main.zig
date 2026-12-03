//! Halo: a small desktop chat app.
//!
//! The UI is built with Capy. Replies come from the OpenAI API through
//! zigai-sdk and are streamed into the window as they arrive.
const std = @import("std");
const capy = @import("capy");
const zigai = @import("zigai");

const Message = zigai.chat.Message;

const default_model = "gpt-4o-mini";
const system_prompt = "You are Halo, a helpful assistant. Keep answers clear and short.";

/// State shared between the UI thread and the worker thread that streams a reply.
const Chat = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    client: ?*zigai.Client,
    model: []const u8,

    /// Guards every field below.
    mutex: std.Io.Mutex = .init,
    /// Full conversation, owned strings. The system prompt is not stored here.
    history: std.ArrayList(Message) = .empty,
    /// Text shown in the conversation view.
    transcript: std.ArrayList(u8) = .empty,
    /// Set by the worker when `transcript` changed and the view needs a refresh.
    dirty: bool = false,
    busy: bool = false,

    fn lock(self: *Chat) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Chat) void {
        self.mutex.unlock(self.io);
    }

    /// Appends to the transcript. Caller holds the lock.
    fn appendLocked(self: *Chat, text: []const u8) void {
        self.transcript.appendSlice(self.gpa, text) catch return;
        self.dirty = true;
    }

    fn append(self: *Chat, text: []const u8) void {
        self.lock();
        defer self.unlock();
        self.appendLocked(text);
    }

    /// Called on the UI thread when the user sends a message.
    fn send(self: *Chat, raw: []const u8) void {
        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (text.len == 0) return;

        self.lock();
        defer self.unlock();
        if (self.busy) return;

        if (self.client == null) {
            self.appendLocked("Set OPENAI_API_KEY and restart Halo to start chatting.\n\n");
            return;
        }

        const owned = self.gpa.dupe(u8, text) catch return;
        self.history.append(self.gpa, .user(owned)) catch {
            self.gpa.free(owned);
            return;
        };
        if (self.transcript.items.len > 0) self.appendLocked("\n");
        self.appendLocked("You: ");
        self.appendLocked(text);
        self.appendLocked("\n\nHalo: ");
        self.busy = true;

        const thread = std.Thread.spawn(.{}, worker, .{self}) catch {
            self.appendLocked("[could not start request]\n");
            self.busy = false;
            return;
        };
        thread.detach();
    }

    /// Runs on its own thread: streams one reply and records it in the history.
    fn worker(self: *Chat) void {
        defer capy.wakeEventLoop();

        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(self.gpa);

        const result = self.stream(&reply);

        self.lock();
        defer self.unlock();
        self.busy = false;
        if (result) |_| {
            const owned = reply.toOwnedSlice(self.gpa) catch return;
            self.history.append(self.gpa, .assistant(owned)) catch self.gpa.free(owned);
            self.appendLocked("\n");
        } else |err| {
            // Drop the unanswered user message so the next request stays valid.
            if (self.history.pop()) |m| self.freeMessage(m);
            var buf: [128]u8 = undefined;
            self.appendLocked(std.fmt.bufPrint(&buf, "\n[error: {s}]\n", .{@errorName(err)}) catch "\n[error]\n");
        }
    }

    fn stream(self: *Chat, reply: *std.ArrayList(u8)) !void {
        // Snapshot the history so the UI thread can keep appending safely.
        var messages: std.ArrayList(Message) = .empty;
        defer messages.deinit(self.gpa);
        {
            self.lock();
            defer self.unlock();
            try messages.append(self.gpa, .system(system_prompt));
            try messages.appendSlice(self.gpa, self.history.items);
        }

        var s = try self.client.?.chat().completions().createStream(.{
            .model = self.model,
            .messages = messages.items,
        }, .{});
        defer s.deinit();

        while (try s.next()) |chunk| {
            defer chunk.deinit();
            const t = chunk.value.text() orelse continue;
            try reply.appendSlice(self.gpa, t);
            self.append(t);
            capy.wakeEventLoop();
        }
    }

    fn freeMessage(self: *Chat, m: Message) void {
        if (m.content) |c| switch (c) {
            .text => |t| self.gpa.free(t),
            else => {},
        };
    }

    fn deinit(self: *Chat) void {
        for (self.history.items) |m| self.freeMessage(m);
        self.history.deinit(self.gpa);
        self.transcript.deinit(self.gpa);
    }
};

var chat: *Chat = undefined;
var input_text: *capy.Atom([]const u8) = undefined;

/// Runs when Send is clicked or Enter is pressed in the input box.
fn onSend(_: *anyopaque) anyerror!void {
    chat.send(input_text.get());
    input_text.set("");
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var client_storage: zigai.Client = undefined;
    var client: ?*zigai.Client = null;
    if (zigai.Client.initFromEnv(gpa, init.io, init.environ_map, .{})) |c| {
        client_storage = c;
        client = &client_storage;
    } else |_| {}
    defer if (client) |c| c.deinit();

    var state: Chat = .{
        .gpa = gpa,
        .io = init.io,
        .client = client,
        .model = init.environ_map.get("HALO_MODEL") orelse default_model,
    };
    defer state.deinit();
    chat = &state;
    if (client == null) state.append("Set OPENAI_API_KEY and restart Halo to start chatting.\n");

    try capy.init();
    defer capy.deinit();

    var transcript_atom = capy.Atom([]const u8).of("");
    defer transcript_atom.deinit();
    var input_atom = capy.Atom([]const u8).of("");
    defer input_atom.deinit();
    input_text = &input_atom;

    var window = try capy.Window.init();
    try window.set(capy.margin(capy.Rectangle.init(10, 10, 10, 10), capy.column(.{ .spacing = 8 }, .{
        capy.expanded(capy.textArea(.{ .text = "", .readOnly = true }).withBinding("text", &transcript_atom)),
        capy.row(.{ .spacing = 8 }, .{
            capy.expanded(capy.textField(.{ .text = "", .onclick = onSend }).withBinding("text", &input_atom)),
            capy.button(.{ .label = "Send", .onclick = onSend }),
        }),
    })));
    window.setTitle("Halo");
    window.setPreferredSize(640, 720);
    window.show();

    // UI-side copy of the transcript, so the atom never points at memory the worker may move.
    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(gpa);

    while (capy.stepEventLoop(.Blocking)) {
        state.lock();
        const changed = state.dirty;
        if (changed) {
            state.dirty = false;
            shown.clearRetainingCapacity();
            shown.appendSlice(gpa, state.transcript.items) catch {};
        }
        state.unlock();
        if (changed) transcript_atom.set(shown.items);
    }
}
