//! Halo: a small desktop chat app.
//!
//! The UI talks to GTK 4 directly. Replies come from the OpenAI API through
//! zigai-sdk and are streamed into the window as they arrive.
const std = @import("std");
const zigai = @import("zigai");
const c = @import("gtk");

const Message = zigai.chat.Message;

const default_model = "gpt-4o-mini";
const system_prompt = "You are Halo, a helpful assistant. Keep answers clear and short.";
const no_key_hint = "Set OPENAI_API_KEY and restart Halo to start chatting.\n";

/// State shared between the GTK thread and the worker thread that streams a reply.
const Chat = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    client: ?*zigai.Client,
    model: []const u8,

    // Widgets. Only touched on the GTK thread.
    view: *c.GtkTextView = undefined,
    entry: *c.GtkEntry = undefined,
    send_button: *c.GtkWidget = undefined,

    /// Guards every field below.
    mutex: std.Io.Mutex = .init,
    /// Full conversation, owned strings. The system prompt is not stored here.
    history: std.ArrayList(Message) = .empty,
    /// Text waiting to be added to the conversation view.
    pending: std.ArrayList(u8) = .empty,
    busy: bool = false,

    fn lock(self: *Chat) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Chat) void {
        self.mutex.unlock(self.io);
    }

    /// Queues text for the conversation view. Safe from any thread.
    fn post(self: *Chat, text: []const u8) void {
        self.lock();
        self.pending.appendSlice(self.gpa, text) catch {};
        self.unlock();
        _ = c.g_idle_add(flushIdle, self);
    }

    /// Moves queued text into the view. Runs on the GTK thread.
    fn flushIdle(data: c.gpointer) callconv(.c) c.gboolean {
        const self: *Chat = @ptrCast(@alignCast(data));
        self.lock();
        const busy = self.busy;
        if (self.pending.items.len > 0) {
            const buffer = c.gtk_text_view_get_buffer(self.view);
            var end: c.GtkTextIter = undefined;
            c.gtk_text_buffer_get_end_iter(buffer, &end);
            c.gtk_text_buffer_insert(buffer, &end, self.pending.items.ptr, @intCast(self.pending.items.len));
            self.pending.clearRetainingCapacity();

            // Keep the newest text in view.
            c.gtk_text_buffer_get_end_iter(buffer, &end);
            const mark = c.gtk_text_buffer_create_mark(buffer, null, &end, 0);
            c.gtk_text_view_scroll_mark_onscreen(self.view, mark);
            c.gtk_text_buffer_delete_mark(buffer, mark);
        }
        self.unlock();
        c.gtk_widget_set_sensitive(self.send_button, @intFromBool(!busy));
        return 0; // G_SOURCE_REMOVE
    }

    /// Called on the GTK thread when the user sends a message.
    fn send(self: *Chat) void {
        const raw = std.mem.span(c.gtk_editable_get_text(@ptrCast(self.entry)));
        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (text.len == 0) return;

        if (self.client == null) {
            self.post(no_key_hint);
            return;
        }

        self.lock();
        if (self.busy) {
            self.unlock();
            return;
        }
        const owned = self.gpa.dupe(u8, text) catch {
            self.unlock();
            return;
        };
        self.history.append(self.gpa, .user(owned)) catch {
            self.gpa.free(owned);
            self.unlock();
            return;
        };
        const first = self.history.items.len == 1;
        self.busy = true;
        self.unlock();

        if (!first) self.post("\n");
        self.post("You: ");
        self.post(text);
        self.post("\n\nHalo: ");
        c.gtk_editable_set_text(@ptrCast(self.entry), "");

        const thread = std.Thread.spawn(.{}, worker, .{self}) catch {
            var empty: std.ArrayList(u8) = .empty;
            self.finish(error.ThreadSpawnFailed, &empty);
            return;
        };
        thread.detach();
    }

    /// Runs on its own thread: streams one reply and records it in the history.
    fn worker(self: *Chat) void {
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(self.gpa);
        self.finish(self.stream(&reply), &reply);
    }

    fn finish(self: *Chat, result: anyerror!void, reply: *std.ArrayList(u8)) void {
        if (result) |_| {
            self.post("\n");
        } else |err| {
            var buf: [128]u8 = undefined;
            self.post(std.fmt.bufPrint(&buf, "\n[error: {s}]\n", .{@errorName(err)}) catch "\n[error]\n");
        }

        self.lock();
        if (result) |_| {
            if (reply.toOwnedSlice(self.gpa)) |owned| {
                self.history.append(self.gpa, .assistant(owned)) catch self.gpa.free(owned);
            } else |_| {}
        } else |_| {
            // Drop the unanswered user message so the next request stays valid.
            if (self.history.pop()) |m| self.freeMessage(m);
        }
        self.busy = false;
        self.unlock();
        // Re-enable the Send button.
        _ = c.g_idle_add(flushIdle, self);
    }

    fn stream(self: *Chat, reply: *std.ArrayList(u8)) !void {
        // Snapshot the history so the GTK thread can keep using it safely.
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
            self.post(t);
        }
    }

    fn freeMessage(self: *Chat, m: Message) void {
        if (m.content) |content| switch (content) {
            .text => |t| self.gpa.free(t),
            else => {},
        };
    }

    fn deinit(self: *Chat) void {
        for (self.history.items) |m| self.freeMessage(m);
        self.history.deinit(self.gpa);
        self.pending.deinit(self.gpa);
    }
};

var running = true;

fn onSend(_: *c.GtkWidget, data: c.gpointer) callconv(.c) void {
    const chat: *Chat = @ptrCast(@alignCast(data));
    chat.send();
}

fn onCloseRequest(_: *c.GtkWindow, _: c.gpointer) callconv(.c) c.gboolean {
    running = false;
    c.g_main_context_wakeup(null);
    return 0; // let GTK close the window
}

fn connect(instance: anytype, signal: [*:0]const u8, handler: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(@ptrCast(instance), signal, @ptrCast(handler), data, null, 0);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var client_storage: zigai.Client = undefined;
    var client: ?*zigai.Client = null;
    if (zigai.Client.initFromEnv(gpa, init.io, init.environ_map, .{})) |cl| {
        client_storage = cl;
        client = &client_storage;
    } else |_| {}
    defer if (client) |cl| cl.deinit();

    var chat: Chat = .{
        .gpa = gpa,
        .io = init.io,
        .client = client,
        .model = init.environ_map.get("HALO_MODEL") orelse default_model,
    };
    defer chat.deinit();

    c.gtk_init();

    const window = c.gtk_window_new();
    c.gtk_window_set_title(@ptrCast(window), "Halo");
    c.gtk_window_set_default_size(@ptrCast(window), 640, 720);
    connect(window, "close-request", &onCloseRequest, null);

    const vbox = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8);
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top, c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set_margin| set_margin(vbox, 10);
    c.gtk_window_set_child(@ptrCast(window), vbox);

    // Conversation view.
    const view = c.gtk_text_view_new();
    c.gtk_text_view_set_editable(@ptrCast(view), 0);
    c.gtk_text_view_set_cursor_visible(@ptrCast(view), 0);
    c.gtk_text_view_set_wrap_mode(@ptrCast(view), c.GTK_WRAP_WORD_CHAR);
    const scroller = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_child(@ptrCast(scroller), view);
    c.gtk_widget_set_vexpand(scroller, 1);
    c.gtk_box_append(@ptrCast(vbox), scroller);

    // Input row.
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    const entry = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(@ptrCast(entry), "Message Halo");
    c.gtk_widget_set_hexpand(entry, 1);
    const button = c.gtk_button_new_with_label("Send");
    c.gtk_box_append(@ptrCast(row), entry);
    c.gtk_box_append(@ptrCast(row), button);
    c.gtk_box_append(@ptrCast(vbox), row);

    chat.view = @ptrCast(view);
    chat.entry = @ptrCast(entry);
    chat.send_button = button;
    connect(button, "clicked", &onSend, &chat);
    connect(entry, "activate", &onSend, &chat);

    if (client == null) chat.post(no_key_hint);

    c.gtk_window_present(@ptrCast(window));
    _ = c.gtk_widget_grab_focus(entry);

    while (running) _ = c.g_main_context_iteration(null, 1);

    // A reply may still be streaming on the worker thread. Exit right away
    // instead of freeing state the worker is still using.
    chat.lock();
    const busy = chat.busy;
    chat.unlock();
    if (busy) std.process.exit(0);
}
