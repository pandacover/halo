//! A multi-line text box that wraps long lines at word boundaries.
//!
//! Gooey's TextArea breaks lines only at newlines and clips the rest. This
//! keeps its editing engine (typing, selection, undo, clipboard, IME) and
//! adds the layout: each logical line is split into rows that fit the box,
//! and painting, the caret, clicks and scrolling use those rows.
const std = @import("std");
const gooey = @import("gooey");

const ui = gooey.ui;
const Cx = gooey.Cx;
const Color = gooey.Color;
const AreaEngine = gooey.AreaEngine;
const assert = std.debug.assert;

pub const row_count_max = 512;
const unbounded: f32 = 1_000_000;

/// A masked box shows one bullet per character.
const bullet = "\u{2022}";
const bullet_count_max = 256;
const bullets: [bullet.len * bullet_count_max]u8 = blk: {
    var bytes: [bullet.len * bullet_count_max]u8 = undefined;
    for (0..bullet_count_max) |index| @memcpy(bytes[index * bullet.len ..][0..bullet.len], bullet);
    break :blk bytes;
};

const Row = struct { start: u32, end: u32 };

/// Rows from the last build, read by the paint pass. One per text box.
pub const Layout = struct {
    engine: *AreaEngine = undefined,
    rows: [row_count_max]Row = undefined,
    row_count: u32 = 0,
    size: u16 = 14,
    line_height: f32 = 20,
    ascender: f32 = 14,
    descender: f32 = 4,
    /// The width of one bullet when the box is masked, else 0.
    bullet_width: f32 = 0,
    scrollbar_thumb: Color = Color.black,

    fn baseline(self: *const Layout, top: f32) f32 {
        return top + (self.line_height - (self.ascender + self.descender)) * 0.5 + self.ascender;
    }

    /// What the paint pass draws for `text`: the text, or bullets when masked.
    fn shown(self: *const Layout, text: []const u8) []const u8 {
        if (self.bullet_width == 0) return text;
        return bullets[0 .. bullet.len * @min(text.len, bullet_count_max)];
    }

    fn rowOf(self: *const Layout, index: u32) u32 {
        assert(self.row_count > 0);
        var row: u32 = 0;
        // A caret at a soft break shows at the start of the next row.
        while (row + 1 < self.row_count and index >= self.rows[row + 1].start) row += 1;
        return row;
    }
};

pub const WrapArea = struct {
    key: []const u8,
    bind: *[]const u8,
    layout: *Layout,
    placeholder: []const u8 = "",
    /// Visible rows. With `rows_max`, the box grows with its text up to it.
    rows: u16 = 4,
    rows_max: ?u16 = null,
    padding: f32 = 8,
    border_width: f32 = 1,
    background: ?ui.ColorToken = null,
    /// Text size. Defaults to the theme's base size, so it follows Font size.
    size: ?u16 = null,
    /// Shows bullets instead of the text, for secrets. The text cannot be
    /// copied out, and screen readers are not given it.
    masked: bool = false,
    accessible_name: ?[]const u8 = null,

    const scrollbar_width: f32 = 6;

    pub fn render(self: WrapArea, cx: *Cx) void {
        assert(self.key.len > 0);
        const theme = cx.theme();
        const key = gooey.Key{ .name = self.key };
        const id = cx.id(key);
        const handle = cx.retain(AreaEngine, id, .{ .scope = id }, initEngine);
        const engine = cx.get(AreaEngine, handle);
        engine.syncBound(self.bind);
        const focused = cx.focused(id);
        setView(engine, theme, id, self.placeholder);

        // Font metrics are for the default face size; scale them to ours.
        const metrics = cx.fontMetrics();
        const size: u16 = self.size orelse theme.font_size_base;
        const scale = @as(f32, @floatFromInt(size)) / metrics.point_size;
        const line_height = @round(metrics.line_height * scale);
        const inset = self.padding + self.border_width;
        const width = if (cx.bounds(id)) |b| @max(1, b.width - inset * 2 - WrapArea.scrollbar_width) else unbounded;
        if (cx.bounds(id) == null) cx.requestRenderAfter(0);

        const layout = self.layout;
        layout.engine = engine;
        layout.size = size;
        layout.line_height = line_height;
        layout.ascender = metrics.ascender * scale;
        layout.descender = metrics.descender * scale;
        layout.bullet_width = if (self.masked) measure(cx, bullet, size) else 0;
        layout.scrollbar_thumb = theme.muted.withAlpha(0.4);
        wrap(cx, layout, engine.text(), width);

        const shown: u16 = if (self.rows_max) |max| @intCast(std.math.clamp(layout.row_count, self.rows, max)) else self.rows;
        const viewport_height = line_height * @as(f32, @floatFromInt(shown));

        if (cx.bounds(id)) |b| resolvePointer(cx, layout, .{ .x = b.x + inset, .y = b.y + inset }, viewport_height);
        follow(layout, viewport_height);
        engine.blink(cx, focused);

        cx.render(ui.box(.{
            .key = key,
            .focusable = true,
            .on_key = cx.on(AreaEngine.onKey, .{ .entity = handle }),
            .key_context = gooey.keymaps.context_area,
            .actions = engineActions(cx, handle, engine.hasSelection() and !self.masked).slice(),
            .on_pointer_drag = cx.on(AreaEngine.onPointerDrag, .{ .entity = handle }),
            .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .fixed = viewport_height + inset * 2 },
                .padding = .all(inset),
                .background = self.background orelse .surface,
                .border = .{
                    .width = self.border_width,
                    .color = if (focused) .border_focus else .border,
                },
                .corner_radius = .all(theme.radius_md),
                .cursor = .text,
            },
            .a11y = .{
                .role = .textarea,
                .label = self.accessible_name orelse self.placeholder,
                .value = if (engine.len > 0 and !self.masked) engine.text() else null,
                .selection = .{ .start = engine.selectionStart(), .end = engine.selectionEnd() },
            },
        }, .{
            ui.paint(Layout, layout, paint, .{ .width = .{ .grow = 1 }, .height = .{ .grow = 1 } }),
        }));
    }

    fn initEngine(engine: *AreaEngine) void {
        assert(engine.len == 0);
    }
};

fn setView(engine: *AreaEngine, theme: *const gooey.Theme, id: gooey.ElementId, placeholder: []const u8) void {
    const view = &engine.view;
    view.id = id;
    view.placeholder = placeholder;
    view.text_color = theme.text;
    view.placeholder_color = theme.muted;
    view.selection_color = theme.primary.withAlpha(0.3);
    view.caret_color = theme.text;
    view.preedit_underline_color = Color.rgb(0.3, 0.3, 0.3);
    view.scrollbar_track_color = theme.muted.withAlpha(0.1);
    view.scrollbar_thumb_color = theme.muted.withAlpha(0.4);
}

const EngineActions = struct {
    items: [7]ui.ActionBinding = undefined,
    len: u32 = 0,

    fn slice(self: *const EngineActions) []const ui.ActionBinding {
        return self.items[0..self.len];
    }
};

fn engineActions(cx: *Cx, handle: anytype, has_selection: bool) EngineActions {
    const handler = cx.on(AreaEngine.onAction, .{ .entity = handle });
    var result: EngineActions = .{};
    const always = [_]u64{
        ui.action(gooey.actions.TextCommand),
        ui.action(gooey.actions.Undo),
        ui.action(gooey.actions.Redo),
        ui.action(gooey.actions.SelectAll),
        ui.action(gooey.actions.Paste),
    };
    for (always) |action| {
        result.items[result.len] = .{ .action = action, .handler = handler };
        result.len += 1;
    }
    if (has_selection) {
        for ([_]u64{ ui.action(gooey.actions.Copy), ui.action(gooey.actions.Cut) }) |action| {
            result.items[result.len] = .{ .action = action, .handler = handler };
            result.len += 1;
        }
    }
    return result;
}

/// The width of `text` as the box shows it.
fn span(cx: *Cx, layout: *const Layout, text: []const u8) f32 {
    if (layout.bullet_width > 0) return layout.bullet_width * @as(f32, @floatFromInt(text.len));
    return measure(cx, text, layout.size);
}

fn paintSpan(layout: *const Layout, painter: *ui.Painter, text: []const u8, style: ui.PaintText) f32 {
    if (layout.bullet_width > 0) return layout.bullet_width * @as(f32, @floatFromInt(text.len));
    return painter.measureText(text, style);
}

fn measure(cx: *Cx, text: []const u8, size: u16) f32 {
    if (text.len == 0) return 0;
    return cx.measureText(text, .{ .size = size }, unbounded).width;
}

/// Splits each line into rows no wider than `width`, breaking after spaces.
/// A word wider than the box is broken between characters.
fn wrap(cx: *Cx, layout: *Layout, text: []const u8, width: f32) void {
    layout.row_count = 0;
    var line_start: u32 = 0;
    while (true) {
        const line_end: u32 = if (std.mem.indexOfScalarPos(u8, text, line_start, '\n')) |n| @intCast(n) else @intCast(text.len);
        wrapLine(cx, layout, text, line_start, line_end, width);
        if (line_end == text.len) break;
        line_start = line_end + 1;
    }
}

fn wrapLine(cx: *Cx, layout: *Layout, text: []const u8, start: u32, end: u32, width: f32) void {
    var row_start = start;
    var row_width: f32 = 0;
    var index = start;
    while (index < end) {
        // The next word and the spaces after it.
        var word_end = index;
        while (word_end < end and text[word_end] != ' ') word_end += 1;
        while (word_end < end and text[word_end] == ' ') word_end += 1;
        const word_width = span(cx, layout, text[index..word_end]);
        const trimmed = std.mem.trimEnd(u8, text[index..word_end], " ");
        const fits = row_width + span(cx, layout, trimmed) <= width;
        if (fits or (row_start == index and word_width <= width)) {
            row_width += word_width;
            index = word_end;
            continue;
        }
        if (row_start < index) {
            pushRow(layout, row_start, index);
            row_start = index;
            row_width = 0;
            continue;
        }
        // A single word wider than the box: break it between characters.
        var cut = index;
        while (cut < word_end) {
            const next = cut + (std.unicode.utf8ByteSequenceLength(text[cut]) catch 1);
            if (cut > index and span(cx, layout, text[index..next]) > width) break;
            cut = @intCast(@min(next, word_end));
        }
        pushRow(layout, row_start, cut);
        row_start = cut;
        index = cut;
        row_width = 0;
    }
    pushRow(layout, row_start, end);
}

fn pushRow(layout: *Layout, start: u32, end: u32) void {
    if (layout.row_count == row_count_max) {
        // Out of rows: extend the last one rather than lose text.
        layout.rows[row_count_max - 1].end = end;
        return;
    }
    layout.rows[layout.row_count] = .{ .start = start, .end = end };
    layout.row_count += 1;
}

fn scrollMax(layout: *const Layout, viewport_height: f32) f32 {
    return @max(0, @as(f32, @floatFromInt(layout.row_count)) * layout.line_height - viewport_height);
}

fn follow(layout: *Layout, viewport_height: f32) void {
    const engine = layout.engine;
    if (engine.caret_moved) {
        const top = @as(f32, @floatFromInt(layout.rowOf(engine.cursor))) * layout.line_height;
        if (top < engine.scroll_y) engine.scroll_y = top;
        if (top + layout.line_height > engine.scroll_y + viewport_height) {
            engine.scroll_y = top + layout.line_height - viewport_height;
        }
    }
    engine.scroll_y = std.math.clamp(engine.scroll_y, 0, scrollMax(layout, viewport_height));
}

/// The byte index nearest to a point inside the text.
fn hit(cx: *Cx, layout: *const Layout, x: f32, y: f32) u32 {
    const engine = layout.engine;
    const text = engine.text();
    const row_float = @floor((y + engine.scroll_y) / layout.line_height);
    const last: f32 = @floatFromInt(layout.row_count - 1);
    const row = layout.rows[@intFromFloat(std.math.clamp(row_float, 0, last))];
    var best = row.start;
    var index = row.start;
    var left: f32 = 0;
    while (index < row.end) {
        const next: u32 = @intCast(@min(row.end, index + (std.unicode.utf8ByteSequenceLength(text[index]) catch 1)));
        const right = span(cx, layout, text[row.start..next]);
        if (x < (left + right) / 2) break;
        best = next;
        left = right;
        index = next;
    }
    // At a soft break, stay on this row rather than jump to the next one.
    if (best == row.end and row.end < text.len and text[row.end] != '\n' and best > row.start) {
        const prev_space = text[best - 1] == ' ';
        if (prev_space) best -= 1;
    }
    return best;
}

fn wordAround(text: []const u8, index: u32) [2]u32 {
    var start = index;
    var end = index;
    const isWord = struct {
        fn f(c: u8) bool {
            return c != ' ' and c != '\n' and c != '\t';
        }
    }.f;
    while (start > 0 and isWord(text[start - 1])) start -= 1;
    while (end < text.len and isWord(text[end])) end += 1;
    return .{ start, end };
}

fn resolvePointer(cx: *Cx, layout: *Layout, origin: struct { x: f32, y: f32 }, viewport_height: f32) void {
    const engine = layout.engine;
    const pointer = &engine.pointer;
    if (pointer.pending_press) |press| {
        pointer.pending_press = null;
        const index = hit(cx, layout, press.point.x - origin.x, press.point.y - origin.y);
        if (press.click_count >= 2) {
            const word = wordAround(engine.text(), index);
            engine.anchor = word[0];
            engine.cursor = word[1];
        } else {
            engine.cursor = index;
            if (!press.shift) engine.anchor = index;
        }
        pointer.has_origin = true;
        pointer.origin_start = engine.anchor;
        pointer.origin_end = engine.anchor;
        engine.caret_moved = true;
        engine.preferred_column = null;
    }
    if (pointer.pending_move) |point| {
        pointer.pending_move = null;
        if (pointer.has_origin) {
            const y = std.math.clamp(point.y - origin.y, -layout.line_height, viewport_height + layout.line_height);
            engine.cursor = hit(cx, layout, point.x - origin.x, y);
            engine.anchor = pointer.origin_start;
            engine.caret_moved = true;
        }
    }
}

fn paint(layout: *const Layout, painter: *ui.Painter) void {
    const engine = layout.engine;
    const bounds = painter.bounds;
    painter.pushClip(bounds);
    defer painter.popClip();
    const style = ui.PaintText{ .size = layout.size, .color = engine.view.text_color };
    if (engine.len == 0 and engine.preedit_len == 0) {
        const baseline = layout.baseline(bounds.y);
        _ = painter.textOnBaseline(engine.view.placeholder, bounds.x, baseline, .{ .size = layout.size, .color = engine.view.placeholder_color });
    } else {
        const text = engine.text();
        var top = bounds.y - engine.scroll_y;
        for (layout.rows[0..layout.row_count]) |row| {
            defer top += layout.line_height;
            if (top > bounds.y + bounds.height) break;
            if (top + layout.line_height < bounds.y) continue;
            const line = text[row.start..row.end];
            if (engine.view.focused and engine.hasSelection()) {
                const from = @max(engine.selectionStart(), row.start);
                const to = @min(engine.selectionEnd(), row.end);
                if (from < to or (from == to and engine.selectionEnd() > row.end and from == row.end)) {
                    const x0 = paintSpan(layout, painter, line[0 .. from - row.start], style);
                    const x1 = paintSpan(layout, painter, line[0 .. to - row.start], style);
                    const tail: f32 = if (engine.selectionEnd() > row.end) 4 else 0;
                    painter.fill(.{ .x = bounds.x + x0, .y = top, .width = x1 - x0 + tail, .height = layout.line_height }, engine.view.selection_color);
                }
            }
            const baseline = layout.baseline(top);
            _ = painter.textOnBaseline(layout.shown(line), bounds.x, baseline, style);
        }
    }
    if (engine.view.focused) paintCaret(layout, painter);
    paintScrollbar(layout, painter);
}

fn paintCaret(layout: *const Layout, painter: *ui.Painter) void {
    const engine = layout.engine;
    const style = ui.PaintText{ .size = layout.size, .color = engine.view.caret_color };
    const row_index = layout.rowOf(engine.cursor);
    const row = layout.rows[row_index];
    const end = @max(row.start, @min(engine.cursor, row.end));
    const caret = ui.Rect{
        .x = painter.bounds.x + paintSpan(layout, painter, engine.text()[row.start..end], style),
        .y = painter.bounds.y + @as(f32, @floatFromInt(row_index)) * layout.line_height - engine.scroll_y,
        .width = 1.5,
        .height = layout.line_height,
    };
    const preedit = engine.preeditText();
    if (preedit.len == 0 and engine.view.caret_visible) painter.fill(caret, engine.view.caret_color);
    if (preedit.len > 0) {
        const baseline = layout.baseline(caret.y);
        const w = painter.textOnBaseline(preedit, caret.x, baseline, .{ .size = layout.size, .color = engine.view.text_color });
        painter.fill(.{ .x = caret.x, .y = baseline + 2, .width = w, .height = 1 }, engine.view.preedit_underline_color);
    }
    var ime_rect = caret;
    ime_rect.x += painter.measureText(preedit, style);
    painter.imeCursor(.{
        .owner = engine.view.id,
        .cursor_rect = ime_rect,
        .selected_start = engine.selectionStart(),
        .selected_end = engine.selectionEnd(),
    });
}

fn paintScrollbar(layout: *const Layout, painter: *ui.Painter) void {
    const engine = layout.engine;
    const bounds = painter.bounds;
    const content_height = @as(f32, @floatFromInt(layout.row_count)) * layout.line_height;
    if (content_height <= bounds.height) return;
    const track = ui.Rect{ .x = bounds.x + bounds.width - 4, .y = bounds.y, .width = 4, .height = bounds.height };
    const thumb_height = @max(20, bounds.height * bounds.height / content_height);
    const scroll_max = content_height - bounds.height;
    var thumb = track;
    thumb.y += (bounds.height - thumb_height) * engine.scroll_y / scroll_max;
    thumb.height = thumb_height;
    painter.fill(thumb, layout.scrollbar_thumb);
}
