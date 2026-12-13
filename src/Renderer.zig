//! Renders a ghostty-vt RenderState into an ARGB8888 pixel buffer.
//!
//! Per row: a background pass fills cell backgrounds, then text runs of
//! equal style are shaped with HarfBuzz and the resulting glyphs are
//! alpha-blended at their cells. Glyph clusters are snapped to their cell
//! origin so the grid stays aligned while ligatures still work.

const Renderer = @This();

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const vt = @import("ghostty-vt");
const Canvas = @import("Canvas.zig");
const CellDamageTracker = @import("CellDamageTracker.zig");
const Config = @import("Config.zig");
const Font = @import("Font.zig");
const GpuDrawList = @import("GpuDrawList.zig");
const Modal = @import("Modal.zig");
const TextShaper = @import("TextShaper.zig");
const glyph_constraints = @import("glyph_constraints.zig");
const kitty_graphics = @import("kitty_graphics.zig");
const pixel_copy = @import("pixel_copy.zig");
const pixel_raster = @import("pixel_raster.zig");
const resize = @import("resize.zig");

const log = std.log.scoped(.renderer);
const KittyImage = vt.kitty.graphics.Image;
const KittyPlacementViewport = kitty_graphics.KittyPlacementViewport;
const kittyDestRect = kitty_graphics.kittyDestRect;
const kittyItemOpaque = kitty_graphics.kittyItemOpaque;
const kitty_placeholder = vt.kitty.graphics.unicode.placeholder;
const search_match_alpha = 128;
/// Foreground weight for faint (SGR 2) text; the rest blends to background.
const faint_alpha = 128;

pub const ScrollbarThumb = pixel_raster.ScrollbarThumb;
/// One frame of the post-copy corner brackets around the visible selection.
/// Lengths are physical pixels.
pub const CopyBrackets = struct {
    /// Gap between the selection's bounding box and the inner bracket edges.
    gap: u31,
    /// Length of each arm, measured from the bracket's outer corner.
    arm: u31,
    thickness: u31,
    color: vt.color.RGB,
};
pub const KittyRenderItem = kitty_graphics.KittyRenderItem;
pub const collectKittyPlacements = kitty_graphics.collectKittyPlacements;
pub const kittyItemsEqual = kitty_graphics.kittyItemsEqual;

const PixelRange = pixel_raster.PixelRange;
const argb = pixel_raster.argb;
const blendCapsule = pixel_raster.blendCapsule;
const blendPixel = pixel_raster.blendPixel;
const blendRgb = pixel_raster.blendRgb;
const blitGlyph = pixel_raster.blitGlyph;
const fillRect = pixel_raster.fillRect;

alloc: std.mem.Allocator,
font: *Font,
text_shaper: TextShaper,
/// Selection colors; a null foreground uses the default foreground.
selection_bg: vt.color.RGB,
selection_fg: ?vt.color.RGB,
/// Highlight colors for the selected scrollback-search match.
search_bg: vt.color.RGB,
search_fg: vt.color.RGB,
/// Configured cursor fill when OSC 12 has not set a VT cursor color.
/// Null keeps the previous fallback of window foreground.
cursor_color: ?Config.TerminalColor,
/// Explicit text color under a focused block cursor. Null preserves the
/// terminal background fallback.
cursor_text: ?Config.TerminalColor,
/// Alpha applied to the default terminal background and window padding.
background_alpha: u8,
/// Whether background alpha also applies to explicit terminal cell
/// backgrounds. Selections, cursors, and renderer overlays stay opaque.
background_alpha_cells: bool,
/// Keyboard focus: unfocused windows draw the cursor as a hollow
/// rectangle regardless of the requested style. Set by the caller.
focused: bool = true,
/// When true, OSC 8 hyperlink cells get an underline affordance.
hyperlink_hints: bool = false,
/// Hovered automatically detected link, in viewport cell coordinates.
link_range: ?LinkRange = null,
/// Selected scrollback-search match, in viewport cell coordinates.
search_range: ?LinkRange = null,
/// Every visible scrollback-search match as a row-major cell mask. The
/// selected match takes precedence over this dimmed highlight.
search_matches: []const bool = &.{},
/// Per-cell resolved foreground colors for the row being rendered.
fg_scratch: std.ArrayList(vt.color.RGB),
/// Per-cell font face indices for the row being rendered.
face_scratch: std.ArrayList(u16),
/// Per-cell reverse-video state for color glyphs, including block cursor.
reverse_scratch: std.ArrayList(bool),
/// Per-row flag: the row's last render blitted ink above its own
/// pixel strip (accented capitals exceed the font ascender in many
/// fonts). renderDirty repaints a dirty row's neighbors only when
/// these bits demand it. Descender overshoot is not tracked: rows
/// render top to bottom, so ink below a row's strip has never
/// survived a neighboring repaint.
row_overhang: std.DynamicBitSetUnmanaged,
/// Whether the row currently being rendered blitted above its strip.
overhang_scratch: bool = false,
/// Horizontal framebuffer interval glyph blits may modify while a
/// partial row is being painted. Shaping still sees complete runs.
glyph_clip_x: ?PixelRange = null,
/// Grid-local pixel rectangles modified by the last renderDirty call.
rendered_rects: std.ArrayList(PixelRect),
cell_damage_tracker: CellDamageTracker,
track_cell_damage: bool,
/// measureDirtyDamage already measured the current state; the next
/// renderDirty consumes the result instead of measuring again.
cell_damage_measured: bool = false,
partial_cell_raster: bool,
/// Scratch codepoints for cluster-width measurement of overlay text.
codepoint_scratch: std.ArrayList(u21),
/// Scratch codepoints for per-cell grapheme cluster face resolution.
cluster_scratch: std.ArrayList(u21),
/// Final RGBA bytes for scaled Kitty variants. Unlike the terminal-owned
/// source data, these remain valid across renders of the long-lived worker.
kitty_scale_cache: std.AutoHashMapUnmanaged(KittyScaleKey, KittyScaleValue),
kitty_scale_cache_bytes: usize = 0,
kitty_frame: usize = 0,
/// Private observable for the focused cache test and profiling.
kitty_scale_count: usize = 0,
/// Physical framebuffer row stride. Zero means the visible width, which is
/// convenient for standalone renderer tests and tightly packed buffers.
buffer_stride: u31 = 0,
/// Unclipped grid, including the extra bottom row during precision scrolling.
scroll_pixels: std.ArrayList(u32) = .empty,
/// One row strip saved by renderDirty while repainting the row below it.
strip_scratch: std.ArrayList(u32) = .empty,

const kitty_scale_cache_max_entries = 32;
const kitty_scale_cache_max_bytes = 32 * 1024 * 1024;

const KittyScaleKey = struct {
    image_id: u32,
    generation: u64,
    format: @FieldType(KittyImage, "format"),
    image_width: u32,
    image_height: u32,
    source_x: u32,
    source_y: u32,
    source_width: u32,
    source_height: u32,
    dest_width: u32,
    dest_height: u32,
};

const KittyScaleValue = struct {
    bytes: []u8,
    last_used_frame: usize,
};

pub const InitOptions = struct {
    selection_background: ?vt.color.RGB = null,
    selection_foreground: ?vt.color.RGB = null,
    cursor_color: ?Config.TerminalColor = null,
    cursor_text: ?Config.TerminalColor = null,
    background_alpha: u8 = 255,
    background_alpha_cells: bool = false,
    /// Benchmark escape hatch for comparing the superseded row path.
    track_cell_damage: bool = true,
    partial_cell_raster: bool = true,
};

pub const ShapeStats = TextShaper.ShapeStats;
pub const CellDamageStats = CellDamageTracker.CellDamageStats;

pub const PixelRect = struct {
    x: u31,
    y: u31,
    width: u31,
    height: u31,
};

const CellFingerprint = CellDamageTracker.CellFingerprint;
const CellRange = CellDamageTracker.CellRange;

pub const LinkRange = struct {
    start: vt.Coordinate,
    end: vt.Coordinate,

    fn contains(self: LinkRange, x: usize, y: u31) bool {
        if (y < self.start.y or y > self.end.y) return false;
        if (self.start.y == self.end.y) {
            return x >= self.start.x and x <= self.end.x;
        }
        if (y == self.start.y) return x >= self.start.x;
        if (y == self.end.y) return x <= self.end.x;
        return true;
    }
};

pub fn init(alloc: std.mem.Allocator, font: *Font, opts: InitOptions) !Renderer {
    std.debug.assert(!opts.partial_cell_raster or opts.track_cell_damage);
    return .{
        .alloc = alloc,
        .font = font,
        .text_shaper = try .init(alloc, font),
        .selection_bg = opts.selection_background orelse Config.dark_theme.selection_background,
        .selection_fg = opts.selection_foreground,
        .search_bg = Config.dark_theme.copy_highlight,
        .search_fg = Config.dark_theme.copy_highlight_foreground,
        .cursor_color = opts.cursor_color,
        .cursor_text = opts.cursor_text,
        .background_alpha = opts.background_alpha,
        .background_alpha_cells = opts.background_alpha_cells,
        .fg_scratch = .empty,
        .face_scratch = .empty,
        .reverse_scratch = .empty,
        .row_overhang = .{},
        .rendered_rects = .empty,
        .cell_damage_tracker = .init(alloc),
        .track_cell_damage = opts.track_cell_damage,
        .partial_cell_raster = opts.partial_cell_raster,
        .codepoint_scratch = .empty,
        .cluster_scratch = .empty,
        .kitty_scale_cache = .empty,
        .buffer_stride = 0,
    };
}

pub fn deinit(self: *Renderer) void {
    self.text_shaper.deinit();
    self.fg_scratch.deinit(self.alloc);
    self.face_scratch.deinit(self.alloc);
    self.reverse_scratch.deinit(self.alloc);
    self.row_overhang.deinit(self.alloc);
    self.rendered_rects.deinit(self.alloc);
    self.cell_damage_tracker.deinit();
    self.codepoint_scratch.deinit(self.alloc);
    self.cluster_scratch.deinit(self.alloc);
    self.clearKittyScaleCache();
    self.kitty_scale_cache.deinit(self.alloc);
    self.scroll_pixels.deinit(self.alloc);
    self.strip_scratch.deinit(self.alloc);
    self.* = undefined;
}

fn clearKittyScaleCache(self: *Renderer) void {
    var it = self.kitty_scale_cache.valueIterator();
    while (it.next()) |value| self.alloc.free(value.bytes);
    self.kitty_scale_cache.clearRetainingCapacity();
    self.kitty_scale_cache_bytes = 0;
}

pub fn resetShapeStats(self: *Renderer) void {
    self.text_shaper.resetStats();
}

pub fn shapeStats(self: *const Renderer) ShapeStats {
    return self.text_shaper.readStats();
}

pub fn resetCellDamageStats(self: *Renderer) void {
    self.cell_damage_tracker.resetStats();
}

pub fn cellDamageStats(self: *const Renderer) CellDamageStats {
    return self.cell_damage_tracker.readStats();
}

fn pixelStride(self: *const Renderer, width: u31) u31 {
    const stride = if (self.buffer_stride == 0) width else self.buffer_stride;
    std.debug.assert(stride >= width);
    return stride;
}

/// A CPU canvas over `pixels` using `buffer_stride` (zero means `width`).
pub fn pixelCanvas(self: *const Renderer, pixels: []u32, width: u31, height: u31) Canvas {
    return .cpu(pixels, self.pixelStride(width), width, height);
}

/// Draw the full render state into `pixels`; see `draw`.
pub fn render(self: *Renderer, state: *const vt.RenderState, pixels: []u32, width: u31, height: u31) !void {
    return self.draw(state, self.pixelCanvas(pixels, width, height));
}

/// Draw the full render state onto `canvas`.
pub fn draw(
    self: *Renderer,
    state: *const vt.RenderState,
    canvas: Canvas,
) !void {
    self.cell_damage_measured = false;

    if (state.rows == 0 or state.cols == 0) {
        try canvas.fillRect(0, 0, canvas.width, canvas.height, self.backgroundPixel(state.colors.background));
        if (self.track_cell_damage) try self.snapshotCellFingerprints(state);
        return;
    }
    try self.row_overhang.resize(self.alloc, state.rows, false);

    const rows = state.row_data.slice();
    const all_cells = rows.items(.cells);
    const all_selections = rows.items(.selection);
    for (0..state.rows) |y| {
        try self.renderRow(
            state,
            all_cells[y].slice(),
            all_selections[y],
            @intCast(y),
            canvas,
        );
    }

    // Rows cover their own background; only the strip below the last
    // grid row remains.
    const grid_bottom = @as(usize, state.rows) * self.font.cell_height;
    if (grid_bottom < canvas.height) {
        try canvas.fillRect(
            0,
            @intCast(grid_bottom),
            canvas.width,
            canvas.height - @as(u31, @intCast(grid_bottom)),
            self.backgroundPixel(state.colors.background),
        );
    }
    if (self.track_cell_damage) try self.snapshotCellFingerprints(state);
}

/// Draw a fractional viewport using one populated below-viewport overscan row.
/// `offset` is the physical-pixel crop from the top, less than a cell height.
/// Grid-anchored preedit text is cropped with the terminal. Overlays anchored
/// to the window must be drawn after this call. This is a full repaint; callers
/// must also repaint fully when returning to offset zero.
pub fn drawScrolled(
    self: *Renderer,
    state: *const vt.RenderState,
    items: []const KittyRenderItem,
    preedit: ?[]const u8,
    canvas: Canvas,
    offset: u31,
) !void {
    std.debug.assert(offset > 0 and offset < self.font.cell_height);
    std.debug.assert(state.viewportStart() == 0 and state.overscan.below == 1);
    const expanded_height = canvas.height + self.font.cell_height;

    // Borrow the snapshot without changing its ownership or viewport contract.
    // Rendering and clipping the extended grid together keeps glyph overhang,
    // selection backgrounds, and Kitty z layers on the same pixel lattice.
    var expanded = state.*;
    expanded.rows += 1;
    const track = self.track_cell_damage;
    self.track_cell_damage = false;
    defer self.track_cell_damage = track;

    // GPU views translate and clip instead of cropping a scratch buffer.
    const expanded_canvas: Canvas = switch (canvas.target) {
        .pixels => blk: {
            try self.scroll_pixels.resize(self.alloc, @as(usize, canvas.width) * expanded_height);
            break :blk .cpu(self.scroll_pixels.items, canvas.width, canvas.width, expanded_height);
        },
        .gpu => canvas.translated(-@as(i32, offset), canvas.width, expanded_height),
    };
    if (items.len > 0) {
        try self.drawWithKittyItems(&expanded, items, expanded_canvas);
    } else {
        try self.draw(&expanded, expanded_canvas);
    }
    if (preedit) |text| {
        try self.drawPreedit(&expanded, expanded_canvas, text);
    }
    switch (canvas.target) {
        .pixels => |pixels| for (0..canvas.height) |y| {
            copyPixels(
                pixels[y * canvas.stride ..][0..canvas.width],
                self.scroll_pixels.items[(y + offset) * canvas.width ..][0..canvas.width],
            );
        },
        .gpu => {},
    }
}

/// Full render interleaving kitty placements with the grid by z layer.
/// Items must come from collectKittyPlacements; their image data may
/// point at caller-owned copies, so this never touches the terminal.
pub fn renderWithKittyItems(
    self: *Renderer,
    state: *const vt.RenderState,
    items: []const KittyRenderItem,
    pixels: []u32,
    width: u31,
    height: u31,
) !void {
    return self.drawWithKittyItems(state, items, self.pixelCanvas(pixels, width, height));
}

pub fn drawWithKittyItems(
    self: *Renderer,
    state: *const vt.RenderState,
    items: []const KittyRenderItem,
    canvas: Canvas,
) !void {
    self.kitty_frame +%= 1;

    // An opaque above-text image covering the framebuffer determines
    // every output pixel. Video players send exactly this shape, so do
    // not clear and rasterize the terminal grid only to overwrite it.
    if (items.len > 0) {
        const final = items[items.len - 1];
        const rect = kittyDestRect(final, self.font.cell_width, self.font.cell_height);
        if (final.z >= 0 and kittyItemOpaque(final) and
            rect.x0 <= 0 and rect.y0 <= 0 and rect.x1 >= canvas.width and rect.y1 >= canvas.height)
        {
            try self.renderKittyPlacement(canvas, final.image, final.viewport, false);
            if (self.track_cell_damage) try self.snapshotCellFingerprints(state);
            return;
        }
    }

    try canvas.fillRect(0, 0, canvas.width, canvas.height, self.backgroundPixel(state.colors.background));
    if (state.rows == 0 or state.cols == 0) {
        if (self.track_cell_damage) try self.snapshotCellFingerprints(state);
        return;
    }

    try self.renderKittyItems(items, canvas, .below_bg);

    const rows = state.row_data.slice();
    const all_cells = rows.items(.cells);
    const all_selections = rows.items(.selection);
    for (0..state.rows) |y| {
        try self.prepareRow(
            state,
            all_cells[y].slice(),
            all_selections[y],
            @intCast(y),
            canvas,
            .styled,
        );
    }

    try self.renderKittyItems(items, canvas, .below_text);

    for (0..state.rows) |y| {
        try self.prepareRow(
            state,
            all_cells[y].slice(),
            all_selections[y],
            @intCast(y),
            canvas,
            .none,
        );
        try self.renderRowForeground(
            state,
            all_cells[y].slice(),
            @intCast(y),
            canvas,
        );
    }

    try self.renderKittyItems(items, canvas, .above_text);
    if (self.track_cell_damage) try self.snapshotCellFingerprints(state);
}

/// Draw only rows marked dirty in `state`, preserving other pixels.
/// A dirty row's neighbors are repainted only when the row_overhang
/// bits demand it: the row above when the dirty row's previous
/// content inked into it, and the row below's ink, clipped to the
/// dirty row, when it reaches into the dirty row's freshly cleared
/// strip. Modified grid-pixel rectangles are recorded in
/// `rendered_rects` for repair and surface damage.
pub fn renderDirty(self: *Renderer, state: *vt.RenderState, pixels: []u32, width: u31, height: u31) !void {
    return self.drawDirty(state, self.pixelCanvas(pixels, width, height));
}

/// `renderDirty` onto a canvas holding the previously drawn frame.
pub fn drawDirty(
    self: *Renderer,
    state: *vt.RenderState,
    canvas: Canvas,
) !void {
    self.rendered_rects.clearRetainingCapacity();
    if (state.rows == 0 or state.cols == 0) return;
    if (self.font.multi_row_overhang) {
        try self.draw(state, canvas);
        if (canvas.width > 0 and canvas.height > 0) {
            try self.rendered_rects.append(self.alloc, .{
                .x = 0,
                .y = 0,
                .width = canvas.width,
                .height = canvas.height,
            });
        }
        return;
    }
    if (self.track_cell_damage and !self.cell_damage_measured) try self.measureCellDamage(state);
    self.cell_damage_measured = false;
    try self.row_overhang.resize(self.alloc, state.rows, false);

    const rows = state.row_data.slice();
    const all_cells = rows.items(.cells);
    const all_selections = rows.items(.selection);
    const all_dirty = rows.items(.dirty);
    var rendered_until: usize = 0;
    for (all_dirty[0..state.rows], 0..) |dirty, y| {
        if (!dirty or !self.rowRepaints(y)) continue;
        if (self.font.neighbor_row_overhang) {
            // Shrunk cells ink in both directions; repaint both neighbors.
            for (@max(y -| 1, rendered_until)..@min(state.rows, y + 2)) |row| {
                try self.repaintRow(state, row, null, canvas);
            }
            rendered_until = @min(state.rows, y + 2);
            continue;
        }
        const inks_up = y > 0 and self.row_overhang.isSet(y);
        const inked_from_below = y + 1 < state.rows and self.row_overhang.isSet(y + 1);
        if (inks_up and y - 1 >= rendered_until) {
            // Clear the ink this row's previous content left above it. The
            // row above is unchanged, so its own ink above stays as it is.
            const keep = y >= 2 and self.row_overhang.isSet(y - 1);
            if (keep) try self.saveStrip(y - 2, canvas);
            try self.repaintRow(state, y - 1, null, canvas);
            if (keep) self.restoreStrip(y - 2, canvas);
        }
        const cell_damage = if (self.partial_cell_raster and !inks_up and !inked_from_below)
            self.cell_damage_tracker.damageForRow(y)
        else
            null;
        try self.repaintRow(state, y, cell_damage, canvas);
        if (inked_from_below and !(all_dirty[y + 1] and self.rowRepaints(y + 1))) {
            // Redraw the unchanged row below only where it inks into this
            // row's freshly cleared strip.
            const strip_end: u31 = @intCast(@min(@as(u64, y + 1) * self.font.cell_height, canvas.height));
            const below = all_cells[y + 1].slice();
            const above_strip_end = canvas.view(0, 0, canvas.width, strip_end);
            try self.prepareRow(state, below, all_selections[y + 1], @intCast(y + 1), above_strip_end, .none);
            try self.renderRowForeground(state, below, @intCast(y + 1), above_strip_end);
        }
        rendered_until = y + 1;
    }
}

/// Whether renderDirty repaints dirty row `y` at all.
fn rowRepaints(self: *const Renderer, y: usize) bool {
    return !self.partial_cell_raster or self.cell_damage_tracker.damageForRow(y) != null;
}

/// Repaint row `y` entirely, or only `cell_range` when given, and record the
/// modified rectangle.
fn repaintRow(
    self: *Renderer,
    state: *const vt.RenderState,
    y: usize,
    cell_range: ?CellRange,
    canvas: Canvas,
) !void {
    const rows = state.row_data.slice();
    const cells = rows.items(.cells)[y].slice();
    const selection = rows.items(.selection)[y];
    if (cell_range) |range| {
        try self.renderRowCells(state, cells, selection, range, @intCast(y), canvas);
        try self.recordRenderedRect(range, y, state.cols, canvas.width, canvas.height);
    } else {
        try self.renderRow(state, cells, selection, @intCast(y), canvas);
        try self.recordRenderedRect(.{ .start = 0, .end = state.cols }, y, state.cols, canvas.width, canvas.height);
    }
}

/// Measure the dirty rows' cell damage ahead of renderDirty and return how
/// many cells it would repaint, letting callers prefer a full render (and
/// skip stale-buffer repair) when most of the grid changed. Returns null
/// when renderDirty would not use cell damage.
pub fn measureDirtyDamage(self: *Renderer, state: *const vt.RenderState) !?usize {
    if (!self.partial_cell_raster or self.font.multi_row_overhang) return null;
    if (state.rows == 0 or state.cols == 0) return null;
    try self.measureCellDamage(state);
    self.cell_damage_measured = true;
    var cells: usize = 0;
    for (state.row_data.items(.dirty)[0..state.rows], 0..) |dirty, y| {
        if (!dirty) continue;
        const range = self.cell_damage_tracker.damageForRow(y) orelse continue;
        cells += range.end - range.start;
    }
    return cells;
}

fn stripPixels(self: *const Renderer, y: usize, canvas: Canvas) struct { start: usize, end: usize } {
    const stride: usize = canvas.stride;
    const top = @min(y * self.font.cell_height, canvas.height);
    const bottom = @min((y + 1) * self.font.cell_height, canvas.height);
    return .{ .start = top * stride, .end = if (bottom > top) (bottom - 1) * stride + canvas.width else top * stride };
}

/// Preserve row `y`'s strip across the next repaint until restoreStrip.
/// GPU canvases discard drawing above the strip's bottom edge instead of
/// copying it, which leaves the same pixels.
fn saveStrip(self: *Renderer, y: usize, canvas: Canvas) !void {
    switch (canvas.target) {
        .pixels => |pixels| {
            const strip = self.stripPixels(y, canvas);
            try self.strip_scratch.resize(self.alloc, strip.end - strip.start);
            @memcpy(self.strip_scratch.items, pixels[strip.start..strip.end]);
        },
        .gpu => |list| {
            std.debug.assert(list.clip_min_y == std.math.minInt(i32));
            const bottom = @min((y + 1) * self.font.cell_height, canvas.height);
            list.clip_min_y = canvas.origin_y + @as(i32, @intCast(bottom));
        },
    }
}

fn restoreStrip(self: *Renderer, y: usize, canvas: Canvas) void {
    switch (canvas.target) {
        .pixels => |pixels| {
            const strip = self.stripPixels(y, canvas);
            @memcpy(pixels[strip.start..strip.end], self.strip_scratch.items);
        },
        .gpu => |list| list.clip_min_y = std.math.minInt(i32),
    }
}

fn recordRenderedRect(
    self: *Renderer,
    cell_range: CellRange,
    row: usize,
    cols: usize,
    width: u31,
    height: u31,
) !void {
    const cell_width: u64 = self.font.cell_width;
    const cell_height: u64 = self.font.cell_height;
    const x_start: u31 = @intCast(@min(@as(u64, cell_range.start) * cell_width, width));
    const x_end: u31 = if (cell_range.end == cols)
        width
    else
        @intCast(@min(@as(u64, cell_range.end) * cell_width, width));
    var y_start: u31 = @intCast(@min(@as(u64, row) * cell_height, height));
    const y_end: u31 = @intCast(@min(@as(u64, row + 1) * cell_height, height));
    if (self.overhang_scratch) y_start -|= self.font.cell_height;
    if (x_end <= x_start or y_end <= y_start) return;
    try self.rendered_rects.append(self.alloc, .{
        .x = @intCast(x_start),
        .y = @intCast(y_start),
        .width = @intCast(x_end - x_start),
        .height = @intCast(y_end - y_start),
    });
}

fn snapshotCellFingerprints(self: *Renderer, state: *const vt.RenderState) !void {
    const rows: usize = state.rows;
    const cols: usize = state.cols;
    try self.cell_damage_tracker.beginSnapshot(rows, cols, state.colors);

    const row_data = state.row_data.slice();
    const all_cells = row_data.items(.cells);
    const all_selections = row_data.items(.selection);
    for (0..rows) |y| {
        const cells = all_cells[y].slice();
        for (0..cols) |x| {
            self.cell_damage_tracker.snapshotCell(
                y,
                x,
                self.cellFingerprint(state, cells, all_selections[y], x, @intCast(y)),
            );
        }
    }
}

fn measureCellDamage(self: *Renderer, state: *const vt.RenderState) !void {
    const rows: usize = state.rows;
    const cols: usize = state.cols;
    const row_data = state.row_data.slice();
    const all_cells = row_data.items(.cells);
    const all_selections = row_data.items(.selection);
    const all_dirty = row_data.items(.dirty);
    switch (try self.cell_damage_tracker.beginMeasurement(rows, cols, state.colors, all_dirty)) {
        .snapshot => {
            for (0..rows) |y| {
                const cells = all_cells[y].slice();
                for (0..cols) |x| {
                    self.cell_damage_tracker.snapshotCell(
                        y,
                        x,
                        self.cellFingerprint(state, cells, all_selections[y], x, @intCast(y)),
                    );
                }
            }
            return;
        },
        .compare => {},
    }

    for (all_dirty[0..rows], 0..) |dirty, y| {
        if (!dirty) continue;
        const cells = all_cells[y].slice();
        const fingerprints = try self.cell_damage_tracker.rowScratch(cols);
        if (self.rowHasVisualState(state, all_selections[y], @intCast(y))) {
            for (0..cols) |x| {
                fingerprints[x] = self.cellFingerprint(
                    state,
                    cells,
                    all_selections[y],
                    x,
                    @intCast(y),
                );
            }
        } else {
            // Most rows carry no cursor, selection, link, or search state:
            // their fingerprints are just the cell contents.
            const raws = cells.items(.raw);
            const styles = cells.items(.style);
            const graphemes = cells.items(.grapheme);
            for (fingerprints, raws[0..cols], styles[0..cols], graphemes[0..cols]) |*fingerprint, raw, style, grapheme| {
                fingerprint.* = .{
                    .raw = raw,
                    .style = if (raw.style_id == 0) .{} else style,
                    .grapheme = if (raw.content_tag == .codepoint_grapheme)
                        std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(grapheme))
                    else
                        0,
                    .visual = 0,
                    .cursor_style = 0,
                };
            }
        }
        self.cell_damage_tracker.measureRow(y, cells.items(.raw), fingerprints);
    }
}

/// Whether any cell of row `y` may have a nonzero `visual` or
/// `cursor_style` fingerprint field.
fn rowHasVisualState(
    self: *const Renderer,
    state: *const vt.RenderState,
    selection: ?[2]vt.size.CellCountInt,
    y: u31,
) bool {
    if (selection != null or self.hyperlink_hints or self.search_matches.len > 0) return true;
    if (state.cursor.visible) {
        if (state.cursor.viewport) |viewport| if (viewport.y == y) return true;
    }
    for ([_]?LinkRange{ self.link_range, self.search_range }) |maybe_range| {
        const range = maybe_range orelse continue;
        if (y >= range.start.y and y <= range.end.y) return true;
    }
    return false;
}

fn cellFingerprint(
    self: *const Renderer,
    state: *const vt.RenderState,
    cells: std.MultiArrayList(vt.RenderState.Cell).Slice,
    selection: ?[2]vt.size.CellCountInt,
    x: usize,
    y: u31,
) CellFingerprint {
    const raw = cells.items(.raw)[x];
    const selected = if (selection) |range| x >= range[0] and x <= range[1] else false;
    const cursor_here = cursor: {
        if (!state.cursor.visible) break :cursor false;
        const viewport = state.cursor.viewport orelse break :cursor false;
        if (viewport.y != y) break :cursor false;
        break :cursor x == viewport.x -| @intFromBool(viewport.wide_tail);
    };
    const hyperlink = (self.hyperlink_hints and raw.hyperlink) or
        if (self.link_range) |range| range.contains(x, y) else false;
    const search_selected = if (self.search_range) |range| range.contains(x, y) else false;
    const search_index = @as(usize, y) * state.cols + x;
    const search_match = search_index < self.search_matches.len and self.search_matches[search_index];
    const visual = @as(u8, @intFromBool(selected)) |
        @as(u8, @intFromBool(cursor_here)) << 1 |
        @as(u8, @intFromBool(cursor_here and self.focused)) << 2 |
        @as(u8, @intFromBool(hyperlink)) << 3 |
        @as(u8, @intFromBool(search_selected)) << 4 |
        @as(u8, @intFromBool(search_match)) << 5;
    return .{
        .raw = raw,
        .style = if (raw.style_id == 0) .{} else cells.items(.style)[x],
        .grapheme = if (raw.content_tag == .codepoint_grapheme)
            std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(cells.items(.grapheme)[x]))
        else
            0,
        .visual = visual,
        .cursor_style = if (cursor_here) @intCast(@backingInt(state.cursor.visual_style)) else 0,
    };
}

/// Move renderer-owned row state with a framebuffer scroll. Fingerprints
/// for newly exposed rows are invalid until renderDirty repaints them.
pub fn shiftCellState(self: *Renderer, rows: usize, cols: usize, shift_rows: isize) !void {
    const shift: usize = @abs(shift_rows);
    std.debug.assert(shift > 0 and shift < rows);
    if (self.row_overhang.bit_length != rows) {
        try self.row_overhang.resize(self.alloc, rows, true);
        self.row_overhang.setRangeValue(.{ .start = 0, .end = rows }, true);
    } else if (shift_rows > 0) {
        for (0..rows - shift) |y| {
            self.row_overhang.setValue(y, self.row_overhang.isSet(y + shift));
        }
        self.row_overhang.setRangeValue(.{ .start = rows - shift, .end = rows }, true);
    } else {
        var y = rows;
        while (y > shift) {
            y -= 1;
            self.row_overhang.setValue(y, self.row_overhang.isSet(y - shift));
        }
        self.row_overhang.setRangeValue(.{ .start = 0, .end = shift }, true);
    }

    if (self.track_cell_damage) try self.cell_damage_tracker.shift(rows, cols, shift_rows);
}

/// Whether moving the framebuffer by `shift_rows` (see shiftCellState) would
/// keep ink from a row that scrolls out. Moving content up keeps each
/// retained row's lower neighbor, and ink above the grid is clipped either
/// way. Moving content down discards the row below the new last row, whose
/// glyphs may have inked into it. Call before shiftCellState.
pub fn scrollDiscardsInk(self: *const Renderer, rows: usize, shift_rows: isize) bool {
    std.debug.assert(shift_rows != 0 and @abs(shift_rows) < rows);
    if (shift_rows > 0) return false;
    if (self.row_overhang.bit_length != rows) return true;
    return self.row_overhang.isSet(rows - @abs(shift_rows));
}

pub fn drawPreedit(
    self: *Renderer,
    state: *const vt.RenderState,
    canvas: Canvas,
    text: []const u8,
) !void {
    if (text.len == 0) return;
    const cursor = state.cursor.viewport orelse return;
    if (cursor.y >= state.rows) return;

    var x: u31 = @intCast(cursor.x -| @intFromBool(cursor.wide_tail));
    const y: u31 = @intCast(cursor.y);
    const baseline_y: i32 = @as(i32, y) * self.font.cell_height + self.font.baseline;
    const cps = try self.overlayCodepoints(text);

    var i: usize = 0;
    while (i < cps.len) {
        const cluster = vt.unicode.graphemeWidth(u21, cps[i..]);
        if (cluster.len == 0) break;
        i += cluster.len;

        const span: u31 = cluster.width;
        if (span == 0) continue;
        if (x >= state.cols) break;
        const clipped_span: u31 = @min(span, state.cols - x);
        const cp = cps[i - cluster.len];

        try canvas.fillRect(
            x * self.font.cell_width,
            y * self.font.cell_height,
            clipped_span * self.font.cell_width,
            self.font.cell_height,
            self.backgroundPixel(state.colors.background),
        );

        const face_idx = self.font.faceForCodepoint(self.alloc, cp);
        if (face_idx == Font.sprite_face_index) {
            const g = try self.font.spriteGlyph(self.alloc, cp, @intCast(@min(span, 2)));
            self.noteOverhang(@as(i32, self.font.baseline) - g.bearing_y, g.height);
            try canvas.blitGlyph(
                g,
                @as(i32, x) * self.font.cell_width + g.bearing_x,
                baseline_y - g.bearing_y,
                argb(state.colors.foreground),
                false,
                self.glyph_clip_x,
            );
        } else {
            const face = self.font.face(face_idx);
            const glyph_idx = c.FT_Get_Char_Index(face.ft_face, cp);
            if (glyph_idx != 0) {
                const g = try face.glyphPhase(self.alloc, glyph_idx, @intCast(@min(span, 2)), glyph_constraints.isSymbol(cp), .{}, self.font.thickenLevel(state.colors.foreground));
                try canvas.blitGlyph(
                    g,
                    @as(i32, x) * self.font.cell_width + g.bearing_x,
                    baseline_y - g.bearing_y,
                    argb(state.colors.foreground),
                    false,
                    self.glyph_clip_x,
                );
            }
        }
        try self.blitDecoration(.underline, x, y, argb(state.colors.foreground), canvas);
        x += span;
    }
}

pub fn drawLinkHint(
    self: *Renderer,
    state: *const vt.RenderState,
    canvas: Canvas,
    uri: []const u8,
) !void {
    try self.renderTextOverlay(
        canvas,
        uri,
        .bottom_left,
        self.selection_bg,
        self.selection_fg orelse state.colors.foreground,
    );
}

pub fn drawSearch(
    self: *Renderer,
    state: *const vt.RenderState,
    canvas: Canvas,
    text: []const u8,
    no_match: bool,
) !void {
    try self.renderTextOverlay(
        canvas,
        text,
        .top_right,
        if (no_match) state.colors.palette[1] else self.selection_bg,
        self.selection_fg orelse state.colors.foreground,
    );
}

/// Draw `modal` centered on the grid over a scrim that dims the whole
/// surface. Colors come from the terminal's foreground, background, and
/// palette, so the dialog follows light and dark themes and OSC 4/10/11
/// changes. Blue (palette 4) rings the focused choice.
pub fn drawModal(
    self: *Renderer,
    state: *const vt.RenderState,
    canvas: Canvas,
    grid: Canvas,
    modal: *const Modal,
) !void {
    const fg = state.colors.foreground;
    const bg = state.colors.background;
    // Light themes need less black for the same dimming; on dark themes the
    // dialog also lifts its surface toward the foreground to stand out.
    const dark = lightness(bg) < lightness(fg);
    try canvas.blendRect(0, 0, canvas.width, canvas.height, argb(.{ .r = 0, .g = 0, .b = 0 }), if (dark) 150 else 110);
    const surface = if (dark) blendRgb(fg, bg, 20) else bg;
    const border = blendRgb(fg, surface, 80);
    const muted = blendRgb(fg, surface, 150);
    const well = blendRgb(fg, surface, 16);
    const idle = blendRgb(fg, surface, 36);
    const focus = state.colors.palette[4];

    const l = modal.layout(state.cols, state.rows);
    const cw = self.font.cell_width;
    const ch = self.font.cell_height;
    const box_x: u31 = l.x * cw;
    const box_y: u31 = l.y * ch;
    const box_w: u31 = l.width * cw;
    const box_h: u31 = l.height * ch;
    try grid.fillRect(box_x, box_y, box_w, box_h, argb(surface));
    const t: u31 = @intCast(@max(1, self.font.sprite_metrics.box_thickness));
    try grid.fillRect(box_x, box_y, box_w, t, argb(border));
    try grid.fillRect(box_x, box_y + box_h - t, box_w, t, argb(border));
    try grid.fillRect(box_x, box_y, t, box_h, argb(border));
    try grid.fillRect(box_x + box_w - t, box_y, t, box_h, argb(border));

    const content = &modal.content;
    try self.drawModalLine(grid, l.title, l.inner_x, l.title_y, l.inner_width, fg, .bold);
    if (l.detail_len > 0) {
        try grid.fillRect((l.inner_x - 1) * cw, l.detail_y * ch, (l.inner_width + 2) * cw, @as(u31, l.detail_len) * ch, argb(well));
    }
    for (l.detail[0..l.detail_len], 0..) |line, i| {
        try self.drawModalLine(grid, line, l.inner_x, l.detail_y + @as(u16, @intCast(i)), l.inner_width, fg, .regular);
    }
    for (l.message[0..l.message_len], 0..) |line, i| {
        try self.drawModalLine(grid, line, l.inner_x, l.message_y + @as(u16, @intCast(i)), l.inner_width, muted, .regular);
    }

    // Buttons grow a quarter cell above and below their label row, into the
    // blank row above and the bottom padding row.
    const button_pad_y: u31 = ch / 4;
    const row_y: u31 = l.buttons_y * ch - button_pad_y;
    const button_h: u31 = ch + 2 * button_pad_y;
    // The ring sits in the gaps between buttons, clear of their fill.
    const ring_t: u31 = 2 * t;
    const ring_gap: u31 = 2 * t;
    var x: u31 = l.buttons_x;
    for (content.choices, 0..) |choice, i| {
        const label_width: u31 = @intCast(Modal.textWidth(choice.label));
        const width = label_width + 2 * Modal.button_padding;
        const focused = i == modal.focused;
        try grid.fillRect(x * cw, row_y, width * cw, button_h, argb(idle));
        if (focused) {
            const out = ring_gap + ring_t;
            const rx = x * cw - out;
            const ry = row_y - out;
            const rw = width * cw + 2 * out;
            const rh = button_h + 2 * out;
            try grid.fillRect(rx, ry, rw, ring_t, argb(focus));
            try grid.fillRect(rx, ry + rh - ring_t, rw, ring_t, argb(focus));
            try grid.fillRect(rx, ry, ring_t, rh, argb(focus));
            try grid.fillRect(rx + rw - ring_t, ry, ring_t, rh, argb(focus));
        }
        const label_x = x + Modal.button_padding;
        try self.drawModalLine(grid, .{ .text = choice.label }, label_x, l.buttons_y, label_width, fg, if (focused) .bold else .regular);
        if (choice.key) |key| underline: {
            const index = for (choice.label, 0..) |byte, j| {
                if (std.ascii.toLower(byte) == key) break j;
            } else break :underline;
            const column: u31 = @intCast(Modal.textWidth(choice.label[0..index]));
            const metrics = self.font.sprite_metrics;
            try grid.fillRect((label_x + column) * cw, l.buttons_y * ch + @as(u31, @intCast(metrics.underline_position)), cw, @intCast(@max(1, metrics.underline_thickness)), argb(fg));
        }
        x += width + Modal.button_gap;
    }
}

fn drawModalLine(
    self: *Renderer,
    canvas: Canvas,
    line: Modal.Line,
    x: u31,
    row: u16,
    width: u31,
    fg: vt.color.RGB,
    style: Font.FaceStyle,
) !void {
    const y = @as(u31, row) * self.font.cell_height;
    const used = try self.drawOverlayRun(canvas, try self.overlayCodepoints(line.text), x, y, width, fg, style);
    if (line.ellipsis) _ = try self.drawOverlayRun(canvas, &.{0x2026}, x + used, y, width - used, fg, style);
}

/// Rec. 709 weights on encoded channels; enough to tell a light theme from a
/// dark one.
fn lightness(rgb: vt.color.RGB) u32 {
    return 2126 * @as(u32, rgb.r) + 7152 * @as(u32, rgb.g) + 722 * @as(u32, rgb.b);
}

/// Draw a macOS-style overlay scrollbar: a narrow adaptive pill with no
/// track. Geometry is in full-surface physical pixels rather than grid-local
/// pixels, so the thumb stays against the window edge when padding is used.
pub fn drawScrollbarThumb(
    self: *Renderer,
    state: *const vt.RenderState,
    canvas: Canvas,
    thumb: ScrollbarThumb,
) !void {
    _ = self;
    try canvas.blendCapsule(
        thumb,
        argb(state.colors.foreground),
    );
}

/// Draw corner brackets around the bounding box of the selected cells in
/// `state`. `canvas` is the full surface, so brackets may extend into the
/// padding; the grid starts at (`grid_x`, `grid_y`) and its rows are cropped
/// by `scroll_offset` pixels as in drawScrolled.
pub fn drawCopyBrackets(
    self: *Renderer,
    state: *const vt.RenderState,
    canvas: Canvas,
    grid_x: u31,
    grid_y: u31,
    grid_height: u31,
    scroll_offset: u31,
    brackets: CopyBrackets,
) !void {
    std.debug.assert(scroll_offset < self.font.cell_height);
    if (brackets.arm == 0 or brackets.thickness == 0) return;
    const rows = @as(usize, state.rows) + if (scroll_offset != 0) @as(usize, state.overscan.below) else 0;
    const selections = state.row_data.items(.selection)[0..rows];
    var first_row: ?usize = null;
    var last_row: usize = 0;
    var first_col: usize = std.math.maxInt(usize);
    var last_col: usize = 0;
    for (selections, 0..) |selection, y| {
        const range = selection orelse continue;
        if (first_row == null) first_row = y;
        last_row = y;
        first_col = @min(first_col, range[0]);
        last_col = @max(last_col, range[1]);
    }
    const top_row = first_row orelse return;

    const cw: i64 = self.font.cell_width;
    const ch: i64 = self.font.cell_height;
    const grid_top: i64 = grid_y;
    const grid_bottom: i64 = grid_top + grid_height;
    const x0 = grid_x + @as(i64, @intCast(first_col)) * cw;
    const x1 = grid_x + @as(i64, @intCast(last_col + 1)) * cw;
    // A selection continuing past the viewport is boxed at the grid edge.
    const y0 = std.math.clamp(grid_top + @as(i64, @intCast(top_row)) * ch - scroll_offset, grid_top, grid_bottom);
    const y1 = std.math.clamp(grid_top + @as(i64, @intCast(last_row + 1)) * ch - scroll_offset, grid_top, grid_bottom);
    if (y1 <= y0) return;

    const gap: i64 = brackets.gap;
    const t: i64 = brackets.thickness;
    const arm: i64 = @max(brackets.arm, brackets.thickness);
    // Outer corners of the bracket frame, kept on the surface so a selection
    // touching an unpadded window edge still shows all four brackets.
    const left = @max(x0 - gap - t, 0);
    const right = @min(x1 + gap + t, canvas.width);
    const top = @max(y0 - gap - t, 0);
    const bottom = @min(y1 + gap + t, canvas.height);
    const color = argb(brackets.color);
    const bars = [_][4]i64{
        .{ left, top, left + arm, top + t },
        .{ left, top, left + t, top + arm },
        .{ right - arm, top, right, top + t },
        .{ right - t, top, right, top + arm },
        .{ left, bottom - t, left + arm, bottom },
        .{ left, bottom - arm, left + t, bottom },
        .{ right - arm, bottom - t, right, bottom },
        .{ right - t, bottom - arm, right, bottom },
    };
    for (bars) |bar| {
        const bx0 = std.math.clamp(bar[0], 0, canvas.width);
        const by0 = std.math.clamp(bar[1], 0, canvas.height);
        const bx1 = std.math.clamp(bar[2], 0, canvas.width);
        const by1 = std.math.clamp(bar[3], 0, canvas.height);
        if (bx1 <= bx0 or by1 <= by0) continue;
        try canvas.fillRect(@intCast(bx0), @intCast(by0), @intCast(bx1 - bx0), @intCast(by1 - by0), color);
    }
}

const OverlayPosition = enum { bottom_left, top_right };

const OverlayText = struct {
    start: usize,
    width: u31,
};

fn overlayText(cps: []const u21, max_width: u31, suffix: bool) OverlayText {
    var total: usize = 0;
    var i: usize = 0;
    while (i < cps.len) {
        const cluster = vt.unicode.graphemeWidth(u21, cps[i..]);
        if (cluster.len == 0) break;
        i += cluster.len;
        total += cluster.width;
    }

    if (!suffix) {
        var width_: usize = 0;
        i = 0;
        while (i < cps.len) {
            const cluster = vt.unicode.graphemeWidth(u21, cps[i..]);
            if (cluster.len == 0 or width_ + cluster.width > max_width) break;
            i += cluster.len;
            width_ += cluster.width;
        }
        return .{ .start = 0, .width = @intCast(width_) };
    }

    i = 0;
    while (i < cps.len and total > max_width) {
        const cluster = vt.unicode.graphemeWidth(u21, cps[i..]);
        if (cluster.len == 0) break;
        i += cluster.len;
        total -= cluster.width;
    }
    return .{ .start = i, .width = @intCast(total) };
}

fn renderTextOverlay(
    self: *Renderer,
    canvas: Canvas,
    text: []const u8,
    position: OverlayPosition,
    bg: vt.color.RGB,
    fg: vt.color.RGB,
) !void {
    if (text.len == 0 or canvas.width == 0 or canvas.height < self.font.cell_height) return;

    const cols: u31 = @max(1, canvas.width / self.font.cell_width);
    const padding: u31 = @intFromBool(cols > 2);
    const max_text_width = cols - padding * 2;
    const cps = try self.overlayCodepoints(text);
    const visible = overlayText(cps, max_text_width, position == .top_right);
    const box_width = visible.width + padding * 2;
    const box_x: u31 = if (position == .top_right) cols - box_width else 0;
    const y: u31 = if (position == .top_right) 0 else canvas.height - self.font.cell_height;

    try canvas.fillRect(
        box_x * self.font.cell_width,
        y,
        box_width * self.font.cell_width,
        self.font.cell_height,
        argb(bg),
    );

    _ = try self.drawOverlayRun(canvas, cps[visible.start..], box_x + padding, y, visible.width, fg, .regular);
}

/// Draw codepoints left to right from cell column `x_start` on the cell row
/// whose top is `y`, stopping before a cluster would pass `max_width` cells.
/// Returns the cells used.
fn drawOverlayRun(
    self: *Renderer,
    canvas: Canvas,
    cps: []const u21,
    x_start: u31,
    y: u31,
    max_width: u31,
    fg: vt.color.RGB,
    style: Font.FaceStyle,
) !u31 {
    const baseline_y: i32 = @as(i32, @intCast(y)) + self.font.baseline;
    var x = x_start;
    var i: usize = 0;
    const text_end = x_start + max_width;
    while (i < cps.len and x < text_end) {
        const cluster = vt.unicode.graphemeWidth(u21, cps[i..]);
        if (cluster.len == 0) break;
        const cp = cps[i];
        const span: u31 = cluster.width;
        if (x + span > text_end) break;
        i += cluster.len;
        if (span == 0) continue;

        const face_idx = self.font.faceForCluster(self.alloc, &.{cp}, style);
        if (face_idx == Font.sprite_face_index) {
            const g = try self.font.spriteGlyph(self.alloc, cp, @intCast(@min(span, 2)));
            self.noteOverhang(@as(i32, self.font.baseline) - g.bearing_y, g.height);
            try canvas.blitGlyph(
                g,
                @as(i32, x) * self.font.cell_width + g.bearing_x,
                baseline_y - g.bearing_y,
                argb(fg),
                false,
                self.glyph_clip_x,
            );
        } else {
            const face = self.font.face(face_idx);
            const glyph_idx = c.FT_Get_Char_Index(face.ft_face, cp);
            if (glyph_idx != 0) {
                const g = try face.glyphPhase(self.alloc, glyph_idx, @intCast(@min(span, 2)), glyph_constraints.isSymbol(cp), .{}, self.font.thickenLevel(fg));
                try canvas.blitGlyph(
                    g,
                    @as(i32, x) * self.font.cell_width + g.bearing_x,
                    baseline_y - g.bearing_y,
                    argb(fg),
                    false,
                    self.glyph_clip_x,
                );
            }
        }
        x += span;
    }
    return x - x_start;
}

fn renderKittyItems(
    self: *Renderer,
    items: []const KittyRenderItem,
    canvas: Canvas,
    layer: KittyGraphicsLayer,
) !void {
    for (items) |item| {
        if (!layer.matches(item.z)) continue;
        try self.renderKittyPlacement(canvas, item.image, item.viewport, layer != .above_text);
    }
}

const KittyGraphicsLayer = enum {
    below_bg,
    below_text,
    above_text,

    fn matches(self: KittyGraphicsLayer, z: i32) bool {
        const bg_limit = std.math.minInt(i32) / 2;
        return switch (self) {
            .below_bg => z < bg_limit,
            .below_text => z >= bg_limit and z < 0,
            .above_text => z >= 0,
        };
    }
};

fn renderKittyPlacement(
    self: *Renderer,
    canvas: Canvas,
    image: KittyImage,
    viewport: KittyPlacementViewport,
    /// Below the text layer: text coverage correction sees it as background.
    background: bool,
) !void {
    if (image.width == 0 or image.height == 0 or image.data.len() == 0) return;

    const dest_width = viewport.pixel_width;
    const dest_height = viewport.pixel_height;
    if (dest_width == 0 or dest_height == 0) return;

    const source_width = viewport.source_width;
    const source_height = viewport.source_height;
    if (source_width == 0 or source_height == 0) return;

    const dest_x = @as(i64, viewport.viewport_col) * self.font.cell_width + viewport.offset_x;
    const dest_y = @as(i64, viewport.viewport_row) * self.font.cell_height + viewport.offset_y;

    // Senders like mpv pre-scale frames to the cell area and place them
    // without c=/r=, making dest dims equal source dims. Blit straight
    // from the image bytes: no staging buffers, no resampler.
    const unscaled = dest_width == source_width and dest_height == source_height;
    const pixels = switch (canvas.target) {
        .pixels => |pixels| pixels,
        .gpu => |list| return self.drawGpuKittyPlacement(canvas, list, image, viewport, unscaled, dest_x, dest_y, background),
    };
    if (unscaled) {
        blitKittyUnscaled(pixels, canvas.stride, canvas.width, canvas.height, image, viewport, dest_x, dest_y);
        return;
    }

    const scaled = try self.scaledKittyRgba(image, viewport) orelse return;
    defer if (!scaled.cached) self.alloc.free(scaled.bytes);

    blendRgba(pixels, canvas.stride, canvas.width, canvas.height, scaled.bytes, dest_width, dest_height, dest_x, dest_y);
}

/// Upload the placement's final RGBA texels once per image generation and
/// crop, then draw them 1:1. Scaling and format conversion are the CPU
/// renderer's, so both backends produce the same texels.
fn drawGpuKittyPlacement(
    self: *Renderer,
    canvas: Canvas,
    list: *GpuDrawList,
    image: KittyImage,
    viewport: KittyPlacementViewport,
    unscaled: bool,
    dest_x: i64,
    dest_y: i64,
    background: bool,
) !void {
    const key: GpuDrawList.ImageKey = .{
        .image_id = image.id,
        .generation = image.generation,
        .format = @backingInt(image.format),
        .image_width = image.width,
        .image_height = image.height,
        .source_x = viewport.source_x,
        .source_y = viewport.source_y,
        .source_width = viewport.source_width,
        .source_height = viewport.source_height,
        .dest_width = viewport.pixel_width,
        .dest_height = viewport.pixel_height,
    };
    const slot = list.findImage(key) orelse slot: {
        const upload = if (unscaled) upload: {
            var rgba = try self.alloc.alloc(u8, @as(usize, viewport.source_width) * viewport.source_height * 4);
            defer self.alloc.free(rgba);
            if (!copyKittySourceRgba(&rgba, image, viewport)) return;
            break :upload list.uploadImage(key, rgba, viewport.source_width, viewport.source_height);
        } else upload: {
            const scaled = try self.scaledKittyRgba(image, viewport) orelse return;
            defer if (!scaled.cached) self.alloc.free(scaled.bytes);
            break :upload list.uploadImage(key, scaled.bytes, viewport.pixel_width, viewport.pixel_height);
        };
        break :slot upload catch |err| switch (err) {
            // Every slot holds an image this frame draws. Leave this one
            // out rather than fail the frame, which would end the app.
            error.TooManyImages => {
                log.warn("skipping kitty image {d}: all {d} GPU image slots are in use this frame", .{ image.id, GpuDrawList.max_images });
                return;
            },
            else => |e| return e,
        };
    };
    try canvas.drawImage(slot, viewport.pixel_width, viewport.pixel_height, dest_x, dest_y, background);
}

fn scaledKittyRgba(
    self: *Renderer,
    image: KittyImage,
    viewport: KittyPlacementViewport,
) !?struct { bytes: []const u8, cached: bool } {
    const key: KittyScaleKey = .{
        .image_id = image.id,
        .generation = image.generation,
        .format = image.format,
        .image_width = image.width,
        .image_height = image.height,
        .source_x = viewport.source_x,
        .source_y = viewport.source_y,
        .source_width = viewport.source_width,
        .source_height = viewport.source_height,
        .dest_width = viewport.pixel_width,
        .dest_height = viewport.pixel_height,
    };
    if (self.kitty_scale_cache.getPtr(key)) |value| {
        value.last_used_frame = self.kitty_frame;
        return .{ .bytes = value.bytes, .cached = true };
    }

    const scaled_len = @as(usize, viewport.pixel_width) * viewport.pixel_height * 4;
    const cacheable = self.makeKittyScaleRoom(scaled_len);

    var source = try self.alloc.alloc(u8, @as(usize, viewport.source_width) * viewport.source_height * 4);
    defer self.alloc.free(source);
    if (!copyKittySourceRgba(&source, image, viewport)) return null;

    const scaled = try self.alloc.alloc(u8, scaled_len);
    errdefer self.alloc.free(scaled);
    try resizeRgba(self.alloc, source, viewport.source_width, viewport.source_height, scaled, viewport.pixel_width, viewport.pixel_height);
    self.kitty_scale_count += 1;
    if (!cacheable) return .{ .bytes = scaled, .cached = false };

    try self.kitty_scale_cache.put(self.alloc, key, .{
        .bytes = scaled,
        .last_used_frame = self.kitty_frame,
    });
    self.kitty_scale_cache_bytes += scaled.len;
    return .{ .bytes = scaled, .cached = true };
}

fn makeKittyScaleRoom(self: *Renderer, new_bytes: usize) bool {
    if (new_bytes > kitty_scale_cache_max_bytes) return false;
    while (self.kitty_scale_cache.count() >= kitty_scale_cache_max_entries or
        self.kitty_scale_cache_bytes + new_bytes > kitty_scale_cache_max_bytes)
    {
        var oldest_key: ?KittyScaleKey = null;
        var oldest_age: usize = 0;
        var it = self.kitty_scale_cache.iterator();
        while (it.next()) |entry| {
            const age = self.kitty_frame -% entry.value_ptr.last_used_frame;
            // Protect this frame and the previous one: a miss early in the
            // draw order must not evict reusable images encountered later.
            if (age > 1 and (oldest_key == null or age > oldest_age)) {
                oldest_key = entry.key_ptr.*;
                oldest_age = age;
            }
        }

        const key = oldest_key orelse return false;
        const removed = self.kitty_scale_cache.fetchRemove(key).?;
        self.kitty_scale_cache_bytes -= removed.value.bytes.len;
        self.alloc.free(removed.value.bytes);
    }
    return true;
}

/// Draw an unscaled placement directly from the terminal-owned image
/// bytes: one pass per row with the destination rect clipped up front,
/// converting from the image's wire format as it writes.
fn blitKittyUnscaled(
    pixels: []u32,
    stride: u31,
    width: u31,
    height: u31,
    image: KittyImage,
    viewport: KittyPlacementViewport,
    dest_x: i64,
    dest_y: i64,
) void {
    std.debug.assert(viewport.pixel_width == viewport.source_width);
    std.debug.assert(viewport.pixel_height == viewport.source_height);

    const channels: usize = switch (image.format) {
        .gray => 1,
        .gray_alpha => 2,
        .rgb => 3,
        .rgba => 4,
        .png => return,
    };
    const expected_len = @as(usize, image.width) * image.height * channels;
    const data = image.data.bytes() orelse return;
    if (data.len < expected_len) return;

    const x_begin: i64 = @max(dest_x, 0);
    const y_begin: i64 = @max(dest_y, 0);
    const x_end: i64 = @min(dest_x + viewport.source_width, width);
    const y_end: i64 = @min(dest_y + viewport.source_height, height);
    if (x_end <= x_begin or y_end <= y_begin) return;

    const cols: usize = @intCast(x_end - x_begin);
    const rows: usize = @intCast(y_end - y_begin);
    const dest_col: usize = @intCast(x_begin);
    const dest_row: usize = @intCast(y_begin);
    const src_x = viewport.source_x + @as(usize, @intCast(x_begin - dest_x));
    const src_y = viewport.source_y + @as(usize, @intCast(y_begin - dest_y));

    for (0..rows) |row| {
        const src_off = ((src_y + row) * image.width + src_x) * channels;
        const src = data[src_off..];
        const dst = pixels[(dest_row + row) * stride + dest_col ..][0..cols];
        switch (image.format) {
            .rgb => copyOpaqueRgbSpan(dst, src[0 .. cols * 3]),
            .rgba => for (dst, 0..) |*px, i| {
                const s = src[i * 4 ..][0..4];
                switch (s[3]) {
                    0 => {},
                    0xff => px.* = 0xff000000 |
                        (@as(u32, s[0]) << 16) | (@as(u32, s[1]) << 8) | s[2],
                    else => px.* = blendPixel(px.*, s),
                }
            },
            .gray => for (dst, 0..) |*px, i| {
                const gray: u32 = src[i];
                px.* = 0xff000000 | (gray << 16) | (gray << 8) | gray;
            },
            .gray_alpha => for (dst, 0..) |*px, i| {
                const gray = src[i * 2];
                px.* = blendPixel(px.*, &.{ gray, gray, gray, src[i * 2 + 1] });
            },
            .png => unreachable,
        }
    }
}

/// Expand packed RGB into the framebuffer's opaque ARGB8888 format.
/// Kitty video frames are normally RGB and cover millions of pixels,
/// so shuffle four pixels at a time instead of assembling each u32
/// channel by channel. ARGB8888 is BGRA in memory only on little-endian
/// targets; keep the channel-explicit fallback everywhere else.
fn copyOpaqueRgbSpan(noalias dst: []u32, noalias src: []const u8) void {
    std.debug.assert(src.len == dst.len * 3);
    if (comptime builtin.target.cpu.arch.endian() != .little) {
        for (dst, 0..) |*pixel, i| {
            const rgb = src[i * 3 ..][0..3];
            pixel.* = 0xff000000 |
                (@as(u32, rgb[0]) << 16) | (@as(u32, rgb[1]) << 8) | rgb[2];
        }
        return;
    }

    const ByteVector = @Vector(16, u8);
    const PixelVector = @Vector(4, u32);
    const bgra_lanes: [16]i32 = .{
        2,  1,  0, 12,
        5,  4,  3, 13,
        8,  7,  6, 14,
        11, 10, 9, 15,
    };
    const alpha_mask: PixelVector = @splat(0xff000000);

    var i: usize = 0;
    // A vector load reads 16 bytes for 12 bytes of output. Leave enough
    // source at the end of the span rather than reading across a row or
    // past the image allocation.
    while (i + 6 <= dst.len) : (i += 4) {
        const source: ByteVector = src[i * 3 ..][0..16].*;
        const bgra: ByteVector = @shuffle(u8, source, source, bgra_lanes);
        dst[i..][0..4].* = @as(PixelVector, @bitCast(bgra)) | alpha_mask;
    }
    for (dst[i..], 0..) |*pixel, tail_i| {
        const rgb = src[(i + tail_i) * 3 ..][0..3];
        pixel.* = 0xff000000 |
            (@as(u32, rgb[0]) << 16) | (@as(u32, rgb[1]) << 8) | rgb[2];
    }
}

fn copyKittySourceRgba(
    dst: *[]u8,
    image: KittyImage,
    viewport: KittyPlacementViewport,
) bool {
    const channels: usize = switch (image.format) {
        .gray => 1,
        .gray_alpha => 2,
        .rgb => 3,
        .rgba => 4,
        .png => return false,
    };
    const expected_len = @as(usize, image.width) * image.height * channels;
    const data = image.data.bytes() orelse return false;
    if (data.len < expected_len) return false;

    var out: usize = 0;
    for (0..viewport.source_height) |row| {
        const source_y = viewport.source_y + row;
        for (0..viewport.source_width) |col| {
            const source_x = viewport.source_x + col;
            const offset = (@as(usize, source_y) * image.width + source_x) * channels;
            switch (image.format) {
                .gray => {
                    const gray = data[offset];
                    dst.*[out + 0] = gray;
                    dst.*[out + 1] = gray;
                    dst.*[out + 2] = gray;
                    dst.*[out + 3] = 0xff;
                },
                .gray_alpha => {
                    const gray = data[offset];
                    dst.*[out + 0] = gray;
                    dst.*[out + 1] = gray;
                    dst.*[out + 2] = gray;
                    dst.*[out + 3] = data[offset + 1];
                },
                .rgb => {
                    dst.*[out + 0] = data[offset + 0];
                    dst.*[out + 1] = data[offset + 1];
                    dst.*[out + 2] = data[offset + 2];
                    dst.*[out + 3] = 0xff;
                },
                .rgba => {
                    dst.*[out + 0] = data[offset + 0];
                    dst.*[out + 1] = data[offset + 1];
                    dst.*[out + 2] = data[offset + 2];
                    dst.*[out + 3] = data[offset + 3];
                },
                .png => unreachable,
            }
            out += 4;
        }
    }
    return true;
}

fn resizeRgba(
    alloc: std.mem.Allocator,
    source: []const u8,
    source_width: u32,
    source_height: u32,
    dest: []u8,
    dest_width: u32,
    dest_height: u32,
) !void {
    // Upscaling is the common Kitty case (small images and video frames
    // stretched over a cell area), and animated content rescales every
    // frame. Bilinear filtering matches GPU terminals' texture sampling and
    // is several times cheaper than the floating-point filter pipeline,
    // which remains for downscaling where it avoids aliasing.
    if (dest_width >= source_width and dest_height >= source_height) {
        return upscaleRgbaBilinear(alloc, source, source_width, source_height, dest, dest_width, dest_height);
    }
    try resize.resize(alloc, .rgba, dest, dest_width, dest_height, source, @as(usize, source_width) * 4, source_width, source_height);
}

/// Fixed-point bilinear resampling of RGBA bytes with pixel-center
/// alignment and edge clamping. Channels interpolate independently in
/// encoded space.
fn upscaleRgbaBilinear(
    alloc: std.mem.Allocator,
    source: []const u8,
    source_width: u32,
    source_height: u32,
    dest: []u8,
    dest_width: u32,
    dest_height: u32,
) !void {
    std.debug.assert(source_width > 0 and source_height > 0);
    std.debug.assert(dest_width >= source_width and dest_height >= source_height);
    std.debug.assert(source.len >= @as(usize, source_width) * source_height * 4);
    std.debug.assert(dest.len >= @as(usize, dest_width) * dest_height * 4);
    const row_len = @as(usize, dest_width) * 4;

    const columns = try alloc.alloc(SourcePosition, dest_width);
    defer alloc.free(columns);
    for (columns, 0..) |*column, dx| column.* = sourcePosition(dx, source_width, dest_width);

    // The two source rows bracketing the current output row, filtered
    // horizontally to value * 256. Upscaling revisits each row pair for
    // several output rows, so keep them until the bracket moves.
    const filtered = try alloc.alloc(u16, row_len * 2);
    defer alloc.free(filtered);
    var top = filtered[0..row_len];
    var bottom = filtered[row_len..];
    var top_y: ?u32 = null;
    var bottom_y: ?u32 = null;

    for (0..dest_height) |dy| {
        const pos = sourcePosition(dy, source_height, dest_height);
        const y0 = pos.index;
        const y1 = @min(y0 + 1, source_height - 1);
        if (top_y != y0) {
            if (bottom_y == y0) {
                std.mem.swap([]u16, &top, &bottom);
                bottom_y = top_y;
            } else {
                filterRgbaRow(source, source_width, y0, columns, top);
            }
            top_y = y0;
        }
        if (bottom_y != y1) {
            filterRgbaRow(source, source_width, y1, columns, bottom);
            bottom_y = y1;
        }

        const out = dest[dy * row_len ..][0..row_len];
        const wb: u32 = pos.weight;
        const wt: u32 = 256 - wb;
        const V = @Vector(16, u32);
        var i: usize = 0;
        while (i + 16 <= out.len) : (i += 16) {
            const t: V = @as(@Vector(16, u16), top[i..][0..16].*);
            const b: V = @as(@Vector(16, u16), bottom[i..][0..16].*);
            const mixed = (t * @as(V, @splat(wt)) + b * @as(V, @splat(wb)) + @as(V, @splat(1 << 15))) >> @splat(16);
            out[i..][0..16].* = @as(@Vector(16, u8), @intCast(mixed));
        }
        while (i < out.len) : (i += 1) {
            out[i] = @intCast((top[i] * wt + bottom[i] * wb + (1 << 15)) >> 16);
        }
    }
}

/// A source sample position: `index` blended toward `index + 1` by
/// `weight / 256`.
const SourcePosition = struct { index: u32, weight: u16 };

fn sourcePosition(dest_index: usize, source_len: u32, dest_len: u32) SourcePosition {
    // Destination pixel center in source pixel coordinates, minus half a
    // source pixel so the position is relative to source pixel centers;
    // 8 fractional bits.
    const center = @as(i64, @intCast((2 * dest_index + 1) * source_len * 256 / (2 * @as(u64, dest_len)))) - 128;
    if (center <= 0) return .{ .index = 0, .weight = 0 };
    const index: u32 = @intCast(center >> 8);
    if (index >= source_len - 1) return .{ .index = source_len - 1, .weight = 0 };
    return .{ .index = index, .weight = @intCast(center & 255) };
}

/// Horizontally interpolate source row `y` at each column position,
/// writing value * 256 per channel.
fn filterRgbaRow(source: []const u8, source_width: u32, y: u32, columns: []const SourcePosition, out: []u16) void {
    std.debug.assert(out.len == columns.len * 4);
    const row = source[@as(usize, y) * source_width * 4 ..][0 .. @as(usize, source_width) * 4];
    for (columns, 0..) |column, dx| {
        const x1 = @min(column.index + 1, source_width - 1);
        const left: @Vector(4, u16) = @as(@Vector(4, u8), row[column.index * 4 ..][0..4].*);
        const right: @Vector(4, u16) = @as(@Vector(4, u8), row[x1 * 4 ..][0..4].*);
        const right_weight: @Vector(4, u16) = @splat(column.weight);
        const left_weight: @Vector(4, u16) = @splat(256 - column.weight);
        // 255 * 256 fits u16, and the weights sum to 256.
        out[dx * 4 ..][0..4].* = left * left_weight + right * right_weight;
    }
}

fn blendRgba(
    pixels: []u32,
    stride: u31,
    width: u31,
    height: u31,
    rgba: []const u8,
    image_width: u32,
    image_height: u32,
    dest_x: i64,
    dest_y: i64,
) void {
    for (0..image_height) |src_y| {
        const y = dest_y + @as(i64, @intCast(src_y));
        if (y < 0 or y >= height) continue;

        for (0..image_width) |src_x| {
            const x = dest_x + @as(i64, @intCast(src_x));
            if (x < 0 or x >= width) continue;

            const src_offset = (@as(usize, src_y) * image_width + src_x) * 4;
            const alpha = rgba[src_offset + 3];
            if (alpha == 0) continue;

            const dst_idx = @as(usize, @intCast(y)) * stride + @as(usize, @intCast(x));
            if (alpha == 0xff) {
                pixels[dst_idx] = 0xff000000 |
                    (@as(u32, rgba[src_offset + 0]) << 16) |
                    (@as(u32, rgba[src_offset + 1]) << 8) |
                    @as(u32, rgba[src_offset + 2]);
                continue;
            }

            pixels[dst_idx] = blendPixel(pixels[dst_idx], rgba[src_offset..][0..4]);
        }
    }
}

fn renderRow(
    self: *Renderer,
    state: *const vt.RenderState,
    cells: std.MultiArrayList(vt.RenderState.Cell).Slice,
    selection: ?[2]vt.size.CellCountInt,
    y: u31,
    canvas: Canvas,
) !void {
    try self.prepareRow(state, cells, selection, y, canvas, .all);
    try self.renderRowForeground(state, cells, y, canvas);
}

fn renderRowCells(
    self: *Renderer,
    state: *const vt.RenderState,
    cells: std.MultiArrayList(vt.RenderState.Cell).Slice,
    selection: ?[2]vt.size.CellCountInt,
    cell_range: CellRange,
    y: u31,
    canvas: Canvas,
) !void {
    std.debug.assert(self.glyph_clip_x == null);
    self.glyph_clip_x = .{
        .start = @intCast(cell_range.start * self.font.cell_width),
        .end = @intCast(cell_range.end * self.font.cell_width),
    };
    defer self.glyph_clip_x = null;
    try self.prepareRowCells(state, cells, selection, cell_range, y, canvas, .all);
    try self.renderRowForegroundCells(state, cells, cell_range, y, canvas);
}

/// Cell SGR colors after reverse video, used to resolve `cell-foreground`
/// / `cell-background` cursor colors. Faint, selection, and search are
/// not applied, matching Ghostty.
fn cursorCellRgb(
    style: vt.Style,
    cell: anytype,
    colors: *const vt.RenderState.Colors,
) struct { fg: vt.color.RGB, bg: vt.color.RGB } {
    const fg = style.fg(.{ .default = colors.foreground, .palette = &colors.palette });
    const bg = style.bg(cell, &colors.palette) orelse colors.background;
    if (style.flags.inverse) return .{ .fg = bg, .bg = fg };
    return .{ .fg = fg, .bg = bg };
}

fn cursorFill(
    self: *const Renderer,
    colors: *const vt.RenderState.Colors,
    cell_fg: vt.color.RGB,
    cell_bg: vt.color.RGB,
) vt.color.RGB {
    if (colors.cursor) |color| return color;
    if (self.cursor_color) |configured| return configured.resolve(cell_fg, cell_bg);
    return colors.foreground;
}

fn cursorGlyph(
    self: *const Renderer,
    colors: *const vt.RenderState.Colors,
    cell_fg: vt.color.RGB,
    cell_bg: vt.color.RGB,
) vt.color.RGB {
    if (self.cursor_text) |configured| return configured.resolve(cell_fg, cell_bg);
    return colors.background;
}

/// Which cell backgrounds prepareRow paints. `.all` covers the entire
/// row rect (unstyled cells and the right margin get the default
/// background), so callers need no separate clear pass. `.styled`
/// leaves unstyled pixels untouched, letting below-text kitty images
/// show through.
const Backgrounds = enum { none, styled, all };

fn prepareRow(
    self: *Renderer,
    state: *const vt.RenderState,
    cells: std.MultiArrayList(vt.RenderState.Cell).Slice,
    selection: ?[2]vt.size.CellCountInt,
    y: u31,
    canvas: Canvas,
    backgrounds: Backgrounds,
) !void {
    return self.prepareRowCells(
        state,
        cells,
        selection,
        .{ .start = 0, .end = @min(@as(usize, state.cols), cells.len) },
        y,
        canvas,
        backgrounds,
    );
}

fn prepareRowCells(
    self: *Renderer,
    state: *const vt.RenderState,
    cells: std.MultiArrayList(vt.RenderState.Cell).Slice,
    selection: ?[2]vt.size.CellCountInt,
    cell_range: CellRange,
    y: u31,
    canvas: Canvas,
    backgrounds: Backgrounds,
) !void {
    const font = self.font;
    const colors = &state.colors;
    const raws = cells.items(.raw);
    const styles = cells.items(.style);
    const cols: u31 = @min(state.cols, cells.len);
    std.debug.assert(cell_range.start <= cell_range.end and cell_range.end <= cols);

    const cursor_x: ?u31 = cursor: {
        if (!state.cursor.visible) break :cursor null;
        const viewport = state.cursor.viewport orelse break :cursor null;
        if (viewport.y != y) break :cursor null;
        break :cursor @intCast(viewport.x -| @intFromBool(viewport.wide_tail));
    };

    // Background + foreground-color + face-resolution pass. Adjacent
    // cells sharing a background color coalesce into one fill.
    try self.fg_scratch.resize(self.alloc, cols);
    try self.face_scratch.resize(self.alloc, cols);
    try self.reverse_scratch.resize(self.alloc, cols);
    const y_px: u31 = y * font.cell_height;
    const graphemes = cells.items(.grapheme);
    const default_bg_pixel = self.backgroundPixel(colors.background);
    var bg_run: BgRun = .{};
    // Partial repaints only shape the text runs touching their cells.
    const scan = textScanRange(raws, cell_range, cols);
    for (scan.start..scan.end) |x| {
        const style: vt.Style = if (raws[x].style_id == 0) .{} else styles[x];
        self.face_scratch.items[x] = face: {
            switch (raws[x].content_tag) {
                .codepoint, .codepoint_grapheme => {},
                else => break :face 0,
            }
            const cp = raws[x].content.codepoint.data;
            if (cp == 0 or cp == kitty_placeholder) break :face 0;
            const extras: []const u21 =
                if (raws[x].content_tag == .codepoint_grapheme) graphemes[x] else &.{};
            if (cp == ' ' and extras.len == 0) break :face 0;
            const face_style: Font.FaceStyle = .init(style.flags.bold, style.flags.italic);
            if (extras.len == 0) break :face self.font.faceForCluster(self.alloc, &.{cp}, face_style);
            self.cluster_scratch.clearRetainingCapacity();
            try self.cluster_scratch.append(self.alloc, cp);
            try self.cluster_scratch.appendSlice(self.alloc, extras);
            break :face self.font.faceForCluster(self.alloc, self.cluster_scratch.items, face_style);
        };
        var fg = style.fg(.{ .default = colors.foreground, .palette = &colors.palette });
        var bg = style.bg(&raws[x], &colors.palette);
        var reverse_color_glyph = false;
        if (style.flags.inverse) {
            const old_fg = fg;
            fg = bg orelse colors.background;
            bg = old_fg;
        }
        // Faint (SGR 2) dims the glyph halfway toward its background.
        if (style.flags.faint) fg = blendRgb(fg, bg orelse colors.background, faint_alpha);
        var background_uses_alpha = self.background_alpha_cells and bg != null;
        // Selection overrides cell colors: fixed background, default
        // foreground, so selected text reads uniformly.
        const selected = if (selection) |sel| x >= sel[0] and x <= sel[1] else false;
        const search_selected = if (self.search_range) |range| range.contains(x, y) else false;
        const search_index = @as(usize, y) * state.cols + x;
        const search_match = search_index < self.search_matches.len and self.search_matches[search_index];
        var dim_search_bg = false;
        if (selected) {
            bg = self.selection_bg;
            fg = self.selection_fg orelse colors.foreground;
            reverse_color_glyph = false;
            background_uses_alpha = false;
        } else if (search_selected) {
            bg = self.search_bg;
            fg = self.search_fg;
            reverse_color_glyph = false;
            background_uses_alpha = false;
        } else if (search_match) {
            dim_search_bg = true;
        }
        // Focused block cursor: recolor its glyph. Its background is painted
        // after the cell backgrounds so it can retain the font's natural
        // canvas.height when the cell canvas.height is adjusted. All other cursor shapes
        // (and any unfocused cursor) overlay a sprite after drawing instead.
        if (cursor_x != null and cursor_x.? == x and
            state.cursor.visual_style == .block and self.focused)
        {
            const cell = cursorCellRgb(style, &raws[x], colors);
            fg = self.cursorGlyph(colors, cell.fg, cell.bg);
            reverse_color_glyph = false;
            dim_search_bg = false;
        }
        self.fg_scratch.items[x] = fg;
        self.reverse_scratch.items[x] = reverse_color_glyph;
        if (backgrounds != .none and x >= cell_range.start and x < cell_range.end) {
            const color: ?u32 = if (dim_search_bg) color: {
                const mixed = blendRgb(self.search_bg, bg orelse colors.background, search_match_alpha);
                break :color if (bg == null or background_uses_alpha)
                    self.backgroundPixel(mixed)
                else
                    argb(mixed);
            } else if (bg) |bg_color|
                if (background_uses_alpha) self.backgroundPixel(bg_color) else argb(bg_color)
            else switch (backgrounds) {
                .all => default_bg_pixel,
                else => null,
            };
            if (color) |pixel| {
                const px_start = @as(u31, @intCast(x)) * font.cell_width;
                const px_end = px_start + font.cell_width * glyph_constraints.cellSpan(raws[x]);
                // Wide heads overlap their spacer tail; extend instead
                // of restarting when the color holds.
                if (bg_run.active and pixel == bg_run.color and px_start <= bg_run.end_px) {
                    bg_run.end_px = @max(bg_run.end_px, px_end);
                } else {
                    try bg_run.flush(canvas, y_px, font.cell_height);
                    bg_run = .{ .active = true, .color = pixel, .start_px = px_start, .end_px = px_end };
                }
            } else {
                try bg_run.flush(canvas, y_px, font.cell_height);
            }
        }
    }
    // In .all mode the row rect must be fully covered: extend to the
    // buffer's right edge past the last column.
    if (backgrounds == .all and cell_range.end == cols) {
        const margin_start: u31 = cols * font.cell_width;
        if (margin_start < canvas.width) {
            const color = self.backgroundPixel(colors.background);
            if (bg_run.active and color == bg_run.color) {
                bg_run.end_px = canvas.width;
            } else {
                try bg_run.flush(canvas, y_px, font.cell_height);
                bg_run = .{ .active = true, .color = color, .start_px = margin_start, .end_px = canvas.width };
            }
        }
    }
    try bg_run.flush(canvas, y_px, font.cell_height);

    if (cursor_x) |cx| {
        if (self.focused and state.cursor.visual_style == .block and
            cx >= cell_range.start and cx < cell_range.end)
        {
            const style: vt.Style = if (raws[cx].style_id == 0) .{} else styles[cx];
            const cell = cursorCellRgb(style, &raws[cx], colors);
            const cursor_height = font.sprite_metrics.cursor_height;
            const top = @as(i64, y_px) + @divTrunc(
                @as(i64, font.cell_height) - cursor_height,
                2,
            );
            const bottom = top + cursor_height;
            const clipped_top: u31 = @intCast(std.math.clamp(top, 0, canvas.height));
            const clipped_bottom: u31 = @intCast(std.math.clamp(bottom, 0, canvas.height));
            if (clipped_bottom > clipped_top) {
                const cursor_width = font.cell_width * glyph_constraints.cellSpan(raws[cx]);
                try canvas.fillRect(
                    cx * font.cell_width,
                    clipped_top,
                    cursor_width,
                    clipped_bottom - clipped_top,
                    argb(self.cursorFill(colors, cell.fg, cell.bg)),
                );
            }
        }
    }
}

/// Cells whose faces and colors the text runs touching `range` need: the
/// range widened to the surrounding text so runs shape completely.
fn textScanRange(raws: []const vt.Cell, range: CellRange, cols: usize) CellRange {
    var start = range.start;
    while (start > 0 and CellDamageTracker.cellHasText(raws[start - 1])) start -= 1;
    var end = range.end;
    while (end < cols and CellDamageTracker.cellHasText(raws[end])) end += 1;
    return .{ .start = start, .end = end };
}

/// A pending run of adjacent equal-color cell backgrounds.
const BgRun = struct {
    active: bool = false,
    color: u32 = 0,
    start_px: u31 = 0,
    end_px: u31 = 0,

    fn flush(run: *BgRun, canvas: Canvas, y_px: u31, h: u31) !void {
        if (!run.active) return;
        run.active = false;
        try canvas.fillRect(run.start_px, y_px, run.end_px - run.start_px, h, run.color);
    }
};

fn renderRowForeground(
    self: *Renderer,
    state: *const vt.RenderState,
    cells: std.MultiArrayList(vt.RenderState.Cell).Slice,
    y: u31,
    canvas: Canvas,
) !void {
    return self.renderRowForegroundCells(
        state,
        cells,
        .{ .start = 0, .end = @min(@as(usize, state.cols), cells.len) },
        y,
        canvas,
    );
}

fn renderRowForegroundCells(
    self: *Renderer,
    state: *const vt.RenderState,
    cells: std.MultiArrayList(vt.RenderState.Cell).Slice,
    cell_range: CellRange,
    y: u31,
    canvas: Canvas,
) !void {
    const colors = &state.colors;
    const raws = cells.items(.raw);
    const styles = cells.items(.style);
    const graphemes = cells.items(.grapheme);
    const cols: u31 = @min(state.cols, cells.len);
    std.debug.assert(cell_range.start <= cell_range.end and cell_range.end <= cols);
    const range_start: u31 = @intCast(cell_range.start);
    const range_end: u31 = @intCast(cell_range.end);
    self.overhang_scratch = false;
    defer if (y < self.row_overhang.bit_length) {
        self.row_overhang.setValue(y, self.overhang_scratch);
    };

    const cursor_x: ?u31 = cursor: {
        if (!state.cursor.visible) break :cursor null;
        const viewport = state.cursor.viewport orelse break :cursor null;
        if (viewport.y != y) break :cursor null;
        break :cursor @intCast(viewport.x -| @intFromBool(viewport.wide_tail));
    };

    // Text pass: shape and draw runs of consecutive cells with the same
    // style and font face.
    const faces = self.face_scratch.items;
    const scan = textScanRange(raws, cell_range, cols);
    const scan_end: u31 = @intCast(scan.end);
    var run_start: u31 = @intCast(scan.start);
    var x: u31 = run_start;
    while (x < scan_end) : (x += 1) {
        const has_text = switch (raws[x].content_tag) {
            .codepoint => raws[x].content.codepoint.data != 0 and
                raws[x].content.codepoint.data != ' ' and
                raws[x].content.codepoint.data != kitty_placeholder,
            .codepoint_grapheme => raws[x].content.codepoint.data != 0 and
                raws[x].content.codepoint.data != kitty_placeholder,
            else => false,
        };
        // Break runs at the cursor cell so ligatures split around the cursor.
        const breaks_run = !has_text or
            raws[x].style_id != raws[run_start].style_id or
            faces[x] != faces[run_start] or
            (cursor_x != null and (x == cursor_x.? or run_start == cursor_x.?));
        if (breaks_run) {
            if (run_start <= range_end and x >= range_start) {
                try self.drawRun(raws, styles, graphemes, run_start, x, cols, y, canvas);
            }
            run_start = if (has_text) x else x + 1;
        }
    }
    if (run_start <= range_end and scan_end >= range_start) {
        try self.drawRun(raws, styles, graphemes, run_start, scan_end, cols, y, canvas);
    }

    // Decoration pass: underlines, strikethrough, overline, and hyperlink
    // hints overlay the glyphs, in the style's underline color (or the
    // resolved fg).
    for (cell_range.start..cell_range.end) |dx| {
        const show_hyperlink = (self.hyperlink_hints and raws[dx].hyperlink) or
            if (self.link_range) |range| range.contains(dx, y) else false;
        if (raws[dx].style_id == 0 and !show_hyperlink) continue;
        const style: vt.Style = if (raws[dx].style_id == 0) .{} else styles[dx];
        const underline: ?vt.sgr.Attribute.Underline = switch (style.flags.underline) {
            .none => null,
            else => |u| u,
        };
        if (underline == null and !style.flags.strikethrough and !style.flags.overline and !show_hyperlink)
            continue;

        const cell_x: u31 = @intCast(dx);
        if (show_hyperlink) {
            try self.blitDecoration(.underline, cell_x, y, argb(self.fg_scratch.items[dx]), canvas);
        }
        if (underline) |u| {
            const kind: @import("sprite.zig").Decoration = switch (u) {
                .single => .underline,
                .double => .underline_double,
                .curly => .underline_curly,
                .dotted => .underline_dotted,
                .dashed => .underline_dashed,
                .none => unreachable,
            };
            const color = style.underlineColor(&colors.palette) orelse self.fg_scratch.items[dx];
            try self.blitDecoration(kind, cell_x, y, argb(color), canvas);
        }
        if (style.flags.strikethrough) {
            const color = self.fg_scratch.items[dx];
            try self.blitDecoration(.strikethrough, cell_x, y, argb(color), canvas);
        }
        if (style.flags.overline) {
            const color = self.fg_scratch.items[dx];
            try self.blitDecoration(.overline, cell_x, y, argb(color), canvas);
        }
    }

    // Non-block cursor shapes (DECSCUSR bar/underline, hollow block)
    // overlay the cell rather than recoloring it. Without keyboard
    // focus the cursor is always a hollow rectangle.
    if (cursor_x) |cx| cursor: {
        if (cx < range_start or cx >= range_end) break :cursor;
        const kind: ?@import("sprite.zig").Decoration = if (!self.focused)
            .cursor_hollow_rect
        else switch (state.cursor.visual_style) {
            .block => null, // handled via color swap in the color pass
            .bar => .cursor_bar,
            .underline => .cursor_underline,
            .block_hollow => .cursor_hollow_rect,
        };
        if (kind) |k| {
            const cell = cursorCellRgb(state.cursor.style, &state.cursor.cell, colors);
            const color = self.cursorFill(colors, cell.fg, cell.bg);
            try self.blitDecoration(k, cx, y, argb(color), canvas);
        }
    }
}

/// Record a glyph blit whose ink starts above the current row's strip
/// (`rel_top` is relative to the strip top). Feeds row_overhang via
/// renderRowForeground.
fn noteOverhang(self: *Renderer, rel_top: i32, glyph_height: u31) void {
    if (glyph_height > 0 and rel_top < 0) self.overhang_scratch = true;
}

fn blitDecoration(
    self: *Renderer,
    kind: @import("sprite.zig").Decoration,
    cell_x: u31,
    y: u31,
    color: u32,
    canvas: Canvas,
) !void {
    const font = self.font;
    const g = try font.decorationGlyph(self.alloc, kind);
    self.noteOverhang(@as(i32, font.baseline) - g.bearing_y, g.height);
    const baseline_y: i32 = @as(i32, y) * font.cell_height + font.baseline;
    try canvas.blitGlyph(
        g,
        @as(i32, cell_x) * font.cell_width + g.bearing_x,
        baseline_y - g.bearing_y,
        color,
        false,
        self.glyph_clip_x,
    );
}

/// Shape cells [start, end) as one HarfBuzz run and blit the glyphs.
/// The run's face is the one resolved for its first cell.
fn drawRun(
    self: *Renderer,
    raws: []const vt.Cell,
    styles: []const vt.Style,
    graphemes: []const []const u21,
    start: u31,
    end: u31,
    cols: u31,
    y: u31,
    canvas: Canvas,
) !void {
    if (start >= end) return;
    const font = self.font;

    // Sprite glyphs are drawn directly, one per cell: they never shape
    // and their geometry comes from cell metrics, not a font.
    if (self.face_scratch.items[start] == Font.sprite_face_index) {
        const baseline_y: i32 = @as(i32, y) * font.cell_height + font.baseline;
        for (start..end) |x| {
            const raw = raws[x];
            if (raw.wide == .spacer_tail or raw.wide == .spacer_head) continue;
            const cp = raw.content.codepoint.data;
            if (cp == 0) continue;
            const cell_span: u2 = @intCast(@min(glyph_constraints.cellSpan(raw), 2));
            const g = try font.spriteGlyph(self.alloc, cp, cell_span);
            self.noteOverhang(@as(i32, font.baseline) - g.bearing_y, g.height);
            try canvas.blitGlyph(
                g,
                @as(i32, @intCast(x)) * font.cell_width + g.bearing_x,
                baseline_y - g.bearing_y,
                argb(self.fg_scratch.items[x]),
                false,
                self.glyph_clip_x,
            );
        }
        return;
    }

    const face_index = self.face_scratch.items[start];
    const run_style: vt.Style = if (raws[start].style_id == 0) .{} else styles[start];
    const face_style: Font.FaceStyle = .init(run_style.flags.bold, run_style.flags.italic);

    // Build the run's cache key: the face and style plus (run-relative
    // cluster, codepoint) pairs. Relative clusters make the shape result
    // position-independent, so the same text hits one entry anywhere
    // on screen.
    try self.text_shaper.beginKey(face_index, face_style);
    var non_space = false;
    for (start..end) |x| {
        const raw = raws[x];
        if (raw.wide == .spacer_tail or raw.wide == .spacer_head) continue;
        const cp = raw.content.codepoint.data;
        if (cp != ' ' or raw.content_tag == .codepoint_grapheme) non_space = true;
        const rel: u32 = @intCast(x - start);
        try self.text_shaper.appendKeyCodepoints(rel, cp, if (raw.content_tag == .codepoint_grapheme) graphemes[x] else &.{});
    }
    if (!non_space) return;

    const shaped = try self.text_shaper.shape(face_index, face_style, end - start);

    const baseline_y: i32 = @as(i32, y) * font.cell_height + font.baseline;
    var pen_x: i64 = 0; // 26.6 physical pixels, including the grid anchor.
    var cluster: u32 = std.math.maxInt(u32);
    for (shaped) |sg| {
        const abs_cluster: u32 = start + sg.cluster;
        // Snap each new cluster to its cell so the grid stays aligned.
        if (abs_cluster != cluster) {
            cluster = abs_cluster;
            pen_x = @as(i64, cluster) * font.cell_width * 64;
        }
        const cluster_x: usize = @intCast(cluster);
        const constraint_width = glyph_constraints.constraintWidth(raws, cluster_x, cols);
        const cp = glyph_constraints.cellCodepoint(raws[cluster_x]);
        const origin_x = Font.splitPosition(pen_x + sg.x_offset);
        const origin_y = Font.splitPosition(-@as(i64, sg.y_offset));
        const g = font.face(sg.face).glyphPhase(
            self.alloc,
            sg.glyph,
            constraint_width,
            glyph_constraints.isSymbol(cp),
            .{ .x = origin_x.phase, .y = origin_y.phase },
            font.thickenLevel(self.fg_scratch.items[cluster]),
        ) catch |err| switch (err) {
            error.FontLoadFailed => {
                log.warn("skipping glyph render face={d} glyph={d} codepoint=U+{X}: {}", .{
                    sg.face,
                    sg.glyph,
                    cp,
                    err,
                });
                pen_x += sg.x_advance;
                continue;
            },
            else => |e| return e,
        };
        self.noteOverhang(@as(i32, font.baseline) + origin_y.pixel - g.bearing_y, g.height);
        try canvas.blitGlyph(
            g,
            origin_x.pixel + g.bearing_x,
            baseline_y + origin_y.pixel - g.bearing_y,
            argb(self.fg_scratch.items[cluster]),
            self.reverse_scratch.items[cluster],
            self.glyph_clip_x,
        );
        pen_x += sg.x_advance;
    }
}

fn overlayCodepoints(self: *Renderer, text: []const u8) ![]const u21 {
    self.codepoint_scratch.clearRetainingCapacity();
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |cp| try self.codepoint_scratch.append(self.alloc, cp);
    return self.codepoint_scratch.items;
}

/// Copy pixels into a buffer the CPU will not read back (a wl_shm
/// buffer). Large copies use non-temporal stores on x86_64: they skip
/// the read-for-ownership of every destination cache line (about a
/// third of the bus traffic) and keep the copy from evicting the
/// render working set.
pub fn copyPixels(noalias dst: []u32, noalias src: []const u32) void {
    return pixel_copy.copyPixels(dst, src);
}

/// Pack a background color in wl_shm's premultiplied ARGB8888 form.
pub fn backgroundPixel(self: *const Renderer, rgb: vt.color.RGB) u32 {
    return pixel_raster.premultipliedArgb(rgb, self.background_alpha);
}

test "kitty unscaled blit converts rgb and clips" {
    const untouched: u32 = 0xff111111;
    var pixels: [9]u32 = @splat(untouched); // 3x3 framebuffer
    const image: KittyImage = .{
        .width = 2,
        .height = 2,
        .format = .rgb,
        .data = .{ .complete = &.{
            10, 20, 30, 40,  50,  60,
            70, 80, 90, 100, 110, 120,
        } },
    };
    const viewport: KittyPlacementViewport = .{
        .viewport_col = 0,
        .viewport_row = 0,
        .offset_x = 0,
        .offset_y = 0,
        .pixel_width = 2,
        .pixel_height = 2,
        .source_x = 0,
        .source_y = 0,
        .source_width = 2,
        .source_height = 2,
    };

    // Left column clips off the framebuffer: only source column 1 lands.
    blitKittyUnscaled(&pixels, 3, 3, 3, image, viewport, -1, 1);
    try std.testing.expectEqual(@as(u32, 0xff28323c), pixels[3]); // src (1,0)
    try std.testing.expectEqual(@as(u32, 0xff646e78), pixels[6]); // src (1,1)
    for ([_]usize{ 0, 1, 2, 4, 5, 7, 8 }) |i| {
        try std.testing.expectEqual(untouched, pixels[i]);
    }

    // Fully off-screen placements draw nothing.
    var before = pixels;
    blitKittyUnscaled(&pixels, 3, 3, 3, image, viewport, 3, 0);
    try std.testing.expectEqualSlices(u32, &before, &pixels);
}

test "kitty unscaled blit honors rgba alpha" {
    const bg: u32 = 0xff111111;
    var pixels: [4]u32 = @splat(bg); // 2x2 framebuffer
    const image: KittyImage = .{
        .width = 2,
        .height = 2,
        .format = .rgba,
        .data = .{ .complete = &.{
            200, 200, 200, 0,   200, 200, 200, 255,
            200, 200, 200, 128, 0,   0,   0,   255,
        } },
    };
    const viewport: KittyPlacementViewport = .{
        .viewport_col = 0,
        .viewport_row = 0,
        .offset_x = 0,
        .offset_y = 0,
        .pixel_width = 2,
        .pixel_height = 2,
        .source_x = 0,
        .source_y = 0,
        .source_width = 2,
        .source_height = 2,
    };

    blitKittyUnscaled(&pixels, 2, 2, 2, image, viewport, 0, 0);
    try std.testing.expectEqual(bg, pixels[0]); // alpha 0 skipped
    try std.testing.expectEqual(@as(u32, 0xffc8c8c8), pixels[1]); // opaque
    // Piecewise sRGB decode of 200 and 17, mixing at alpha 128/255,
    // and encode rounds to 147.
    const mixed: u32 = 0xff939393;
    try std.testing.expectEqual(mixed, pixels[2]);
    try std.testing.expectEqual(@as(u32, 0xff000000), pixels[3]);
}

test "kitty placement clips offsets above signed 32-bit range" {
    const alloc = std.testing.allocator;
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const image: KittyImage = .{
        .width = 1,
        .height = 1,
        .format = .rgb,
        .data = .{ .complete = &.{ 255, 255, 255 } },
    };
    const viewport: KittyPlacementViewport = .{
        .viewport_col = 0,
        .viewport_row = 0,
        .offset_x = @as(u32, std.math.maxInt(i32)) + 1,
        .offset_y = @as(u32, std.math.maxInt(i32)) + 1,
        .pixel_width = 1,
        .pixel_height = 1,
        .source_x = 0,
        .source_y = 0,
        .source_width = 1,
        .source_height = 1,
    };
    var pixels = [_]u32{0xff000000};

    try renderer.renderKittyPlacement(.cpu(&pixels, 1, 1, 1), image, viewport, false);
    try std.testing.expectEqual(@as(u32, 0xff000000), pixels[0]);
}

test "scaled kitty placement reuses cached rgba variant" {
    const alloc = std.testing.allocator;
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const image: KittyImage = .{
        .id = 17,
        .width = 2,
        .height = 2,
        .format = .rgb,
        .data = .{ .complete = &.{
            10, 20, 30, 40,  50,  60,
            70, 80, 90, 100, 110, 120,
        } },
        .generation = 3,
    };
    const viewport: KittyPlacementViewport = .{
        .viewport_col = 0,
        .viewport_row = 0,
        .offset_x = 0,
        .offset_y = 0,
        .pixel_width = 3,
        .pixel_height = 3,
        .source_x = 0,
        .source_y = 0,
        .source_width = 2,
        .source_height = 2,
    };
    var pixels: [9]u32 = @splat(0xff000000);

    try renderer.renderKittyPlacement(.cpu(&pixels, 3, 3, 3), image, viewport, false);
    const first = pixels;
    @memset(&pixels, 0xff000000);
    try renderer.renderKittyPlacement(.cpu(&pixels, 3, 3, 3), image, viewport, false);

    try std.testing.expectEqualSlices(u32, &first, &pixels);
    try std.testing.expectEqual(@as(usize, 1), renderer.kitty_scale_count);
    try std.testing.expectEqual(@as(u32, 1), renderer.kitty_scale_cache.count());
}

test "upscaled kitty placement interpolates bilinearly between pixel centers" {
    const alloc = std.testing.allocator;
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    // Red varies with x, green with y, and blue is lit only at (1, 1), so
    // it checks the two-dimensional weights.
    const image: KittyImage = .{
        .id = 18,
        .width = 2,
        .height = 2,
        .format = .rgba,
        .data = .{ .complete = &.{
            0, 0,   0, 255, 255, 0,   0,   255,
            0, 255, 0, 255, 255, 255, 255, 255,
        } },
        .generation = 1,
    };
    const viewport: KittyPlacementViewport = .{
        .viewport_col = 0,
        .viewport_row = 0,
        .offset_x = 0,
        .offset_y = 0,
        .pixel_width = 4,
        .pixel_height = 4,
        .source_x = 0,
        .source_y = 0,
        .source_width = 2,
        .source_height = 2,
    };
    var pixels: [16]u32 = @splat(0xff000000);
    try renderer.renderKittyPlacement(.cpu(&pixels, 4, 4, 4), image, viewport, false);

    // At 2x, destination centers fall at source positions -0.25 (clamped),
    // 0.25, 0.75, and 1.25 (clamped): weights 0, 1/4, 3/4, 1, rounded.
    const ramp = [4]u32{ 0, 64, 191, 255 };
    const blue = [4][4]u32{
        .{ 0, 0, 0, 0 },
        .{ 0, 16, 48, 64 },
        .{ 0, 48, 143, 191 },
        .{ 0, 64, 191, 255 },
    };
    for (0..4) |y| {
        for (0..4) |x| {
            const expected = 0xff000000 | ramp[x] << 16 | ramp[y] << 8 | blue[y][x];
            try std.testing.expectEqual(expected, pixels[y * 4 + x]);
        }
    }

    // A non-integer ratio must stay centered: a mirrored ramp maps to
    // mirrored output.
    const source = [_]u8{ 0, 0, 0, 0, 128, 128, 128, 128, 255, 255, 255, 255 };
    var dest: [7 * 4]u8 = undefined;
    try resizeRgba(alloc, &source, 3, 1, &dest, 7, 1);
    try std.testing.expectEqual(@as(u8, 0), dest[0]);
    try std.testing.expectEqual(@as(u8, 255), dest[6 * 4]);
    for (0..7) |x| {
        const sum = @as(i32, dest[x * 4]) + dest[(6 - x) * 4];
        try std.testing.expect(@abs(sum - 255) <= 1);
        if (x > 0) try std.testing.expect(dest[x * 4] >= dest[(x - 1) * 4]);
    }
}

test "scaled kitty cache protects a stable working set of 33 across frames" {
    const alloc = std.testing.allocator;
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const viewport: KittyPlacementViewport = .{
        .viewport_col = 0,
        .viewport_row = 0,
        .offset_x = 0,
        .offset_y = 0,
        .pixel_width = 2,
        .pixel_height = 2,
        .source_x = 0,
        .source_y = 0,
        .source_width = 1,
        .source_height = 1,
    };
    const pixel = [_]u8{ 23, 47, 89, 255 };
    const expected = pixel ++ pixel ++ pixel ++ pixel;

    for (1..4) |frame| {
        renderer.kitty_frame = frame;
        for (0..33) |i| {
            // Put the uncached image first on alternate frames, before hits
            // have refreshed the cached entries' last-used frame.
            const id = (i + (if (frame % 2 == 0) @as(usize, 32) else 0)) % 33;
            const image: KittyImage = .{
                .id = @intCast(id + 1),
                .width = 1,
                .height = 1,
                .format = .rgb,
                .data = .{ .complete = &.{ 23, 47, 89 } },
            };
            const scaled = (try renderer.scaledKittyRgba(image, viewport)).?;
            try std.testing.expectEqualSlices(u8, &expected, scaled.bytes);
            if (!scaled.cached) alloc.free(scaled.bytes);
        }
        try std.testing.expectEqual(@as(usize, 33 + frame - 1), renderer.kitty_scale_count);
    }
    try std.testing.expectEqual(@as(u32, 32), renderer.kitty_scale_cache.count());
}

test "scaled kitty cache evicts only the stale bytes needed" {
    const alloc = std.testing.allocator;
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const keys = [_]KittyScaleKey{
        .{ .image_id = 1, .generation = 0, .format = .rgb, .image_width = 1, .image_height = 1, .source_x = 0, .source_y = 0, .source_width = 1, .source_height = 1, .dest_width = 1, .dest_height = 1 },
        .{ .image_id = 2, .generation = 0, .format = .rgb, .image_width = 1, .image_height = 1, .source_x = 0, .source_y = 0, .source_width = 1, .source_height = 1, .dest_width = 1, .dest_height = 1 },
        .{ .image_id = 3, .generation = 0, .format = .rgb, .image_width = 1, .image_height = 1, .source_x = 0, .source_y = 0, .source_width = 1, .source_height = 1, .dest_width = 1, .dest_height = 1 },
    };
    renderer.kitty_frame = 10;
    const entry_bytes = kitty_scale_cache_max_bytes / 3;
    for (keys, 0..) |key, i| {
        const bytes = try alloc.alloc(u8, entry_bytes);
        try renderer.kitty_scale_cache.put(alloc, key, .{
            .bytes = bytes,
            .last_used_frame = if (i == 0) 8 else 9,
        });
        renderer.kitty_scale_cache_bytes += bytes.len;
    }

    try std.testing.expect(!renderer.makeKittyScaleRoom(kitty_scale_cache_max_bytes + 1));
    try std.testing.expectEqual(@as(u32, 3), renderer.kitty_scale_cache.count());
    try std.testing.expect(renderer.makeKittyScaleRoom(entry_bytes));
    try std.testing.expect(!renderer.kitty_scale_cache.contains(keys[0]));
    try std.testing.expect(renderer.kitty_scale_cache.contains(keys[1]));
    try std.testing.expect(renderer.kitty_scale_cache.contains(keys[2]));
    try std.testing.expectEqual(@as(usize, 2 * entry_bytes), renderer.kitty_scale_cache_bytes);
}

test "copyOpaqueRgbSpan matches scalar conversion across vector boundaries" {
    var source: [3 + 23 * 3]u8 = undefined;
    for (&source, 0..) |*byte, i| byte.* = @truncate(i * 37 + 11);

    for ([_]usize{ 0, 1, 5, 6, 15, 16, 17, 23 }) |len| {
        var actual: [23]u32 = @splat(0);
        const rgb = source[3..][0 .. len * 3];
        copyOpaqueRgbSpan(actual[0..len], rgb);
        for (actual[0..len], 0..) |pixel, i| {
            try std.testing.expectEqual(
                0xff000000 |
                    (@as(u32, rgb[i * 3]) << 16) |
                    (@as(u32, rgb[i * 3 + 1]) << 8) |
                    rgb[i * 3 + 2],
                pixel,
            );
        }
    }
}

test "emoji keycap grapheme selects emoji fallback face" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{
        .cols = 4,
        .rows = 1,
        .default_modes = .{ .grapheme_cluster = true },
    });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);

    stream.nextSlice("1\xEF\xB8\x8F\xE2\x83\xA3");
    try state.update(alloc, &term);

    const cells = state.row_data.get(0).cells.slice();
    const raws = cells.items(.raw);
    const graphemes = cells.items(.grapheme);
    try testing.expectEqual(.codepoint_grapheme, raws[0].content_tag);
    try testing.expectEqual(@as(u21, '1'), raws[0].content.codepoint.data);
    try testing.expectEqualSlices(u21, &.{ 0xFE0F, 0x20E3 }, graphemes[0]);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    const keycap_face = font.faceForCluster(alloc, &.{ '1', 0xFE0F, 0x20E3 }, .regular);
    if (keycap_face == 0) return error.SkipZigTest;
    // The chosen face must cover the whole cluster, keycap included.
    try testing.expect(font.face(keycap_face).hasCodepoint('1'));
    try testing.expect(font.face(keycap_face).hasCodepoint(0x20E3));

    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const width: u31 = font.cell_width * 4;
    const height: u31 = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    try renderer.prepareRow(&state, cells, null, 0, .cpu(pixels, width, width, height), .none);
    try testing.expectEqual(keycap_face, renderer.face_scratch.items[0]);

    try renderer.text_shaper.beginKey(keycap_face, .regular);
    try renderer.text_shaper.appendKeyCodepoints(0, raws[0].content.codepoint.data, graphemes[0]);
    try testing.expectEqualSlices(u32, &.{ keycap_face, @backingInt(Font.FaceStyle.regular), 0, '1', 0, 0xFE0F, 0, 0x20E3 }, renderer.text_shaper.keyItems());
    try testing.expect(try renderer.shapeKeyHasColorGlyph(keycap_face));

    try renderer.render(&state, pixels, width, height);
    try testing.expect(chromaticPixelCount(pixels) > 0);
}

test "emoji presentation graphemes select emoji fallback face" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const grinning: u21 = 0x1F600;

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    const emoji_face = font.faceForCodepoint(alloc, grinning);
    if (emoji_face == 0) return error.SkipZigTest;
    const emoji_glyph_idx = c.FT_Get_Char_Index(font.face(emoji_face).ft_face, grinning);
    if (emoji_glyph_idx == 0) return error.SkipZigTest;
    const emoji_glyph = try font.face(emoji_face).glyph(alloc, emoji_glyph_idx, 2, false);
    if (emoji_glyph.format != .bgra) return error.SkipZigTest;

    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 8, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);

    const width: u31 = font.cell_width * 8;
    const height: u31 = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);

    const cases = [_][]const u8{
        "\xE2\x9D\xA4\xEF\xB8\x8F", // heart emoji
        "\xC2\xA9\xEF\xB8\x8F", // copyright emoji
        "\xE2\x84\xA2\xEF\xB8\x8F", // trademark emoji
        "\xE2\x98\x80\xEF\xB8\x8F", // sun emoji
        "\xE2\x9D\xA4\xEF\xB8\x8F\xE2\x80\x8D\xF0\x9F\x94\xA5", // heart on fire
    };

    for (cases) |text| {
        term.fullReset();
        stream.nextSlice(text);
        try state.update(alloc, &term);

        const cells = state.row_data.get(0).cells.slice();
        const raws = cells.items(.raw);
        const graphemes = cells.items(.grapheme);
        renderer.cluster_scratch.clearRetainingCapacity();
        try renderer.cluster_scratch.append(alloc, raws[0].content.codepoint.data);
        if (raws[0].content_tag == .codepoint_grapheme)
            try renderer.cluster_scratch.appendSlice(alloc, graphemes[0]);
        const case_face = font.faceForCluster(alloc, renderer.cluster_scratch.items, .regular);
        try testing.expect(case_face != 0);

        try renderer.prepareRow(&state, cells, null, 0, .cpu(pixels, width, width, height), .none);
        try testing.expectEqual(case_face, renderer.face_scratch.items[0]);

        try renderer.text_shaper.beginKey(case_face, .regular);
        try renderer.text_shaper.appendKeyCodepoints(
            0,
            raws[0].content.codepoint.data,
            if (raws[0].content_tag == .codepoint_grapheme) graphemes[0] else &.{},
        );
        try testing.expect(try renderer.shapeKeyHasColorGlyph(case_face));

        try renderer.render(&state, pixels, width, height);
        try testing.expect(chromaticPixelCount(pixels) > 0);
    }
}

test "default emoji presentation squares select emoji fallback face" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const grinning: u21 = 0x1F600;
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    const emoji_face = font.faceForCodepoint(alloc, grinning);
    if (emoji_face == 0) return error.SkipZigTest;
    const emoji_glyph_idx = c.FT_Get_Char_Index(font.face(emoji_face).ft_face, grinning);
    if (emoji_glyph_idx == 0) return error.SkipZigTest;
    const emoji_glyph = try font.face(emoji_face).glyph(alloc, emoji_glyph_idx, 2, false);
    if (emoji_glyph.format != .bgra) return error.SkipZigTest;

    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 12, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);

    const width: u31 = font.cell_width * 12;
    const height: u31 = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);

    const cases = [_][]const u8{
        "\xE2\xAC\x9B", // black large square
        "\xE2\xAC\x9C", // white large square
        "\xE2\xAD\x90", // star
        "\xE2\x9A\xAB", // black circle
        "\xE2\x9A\xAA", // white circle
        "\xF0\x9F\x9F\xAB", // brown square
        "\xF0\x9F\x9F\xA5", // red square
    };

    for (cases) |text| {
        term.fullReset();
        stream.nextSlice(text);
        try state.update(alloc, &term);

        const cells = state.row_data.get(0).cells.slice();
        const raws = cells.items(.raw);
        const graphemes = cells.items(.grapheme);
        const case_face = font.faceForCodepoint(alloc, raws[0].content.codepoint.data);
        try testing.expect(case_face != 0);

        try renderer.prepareRow(&state, cells, null, 0, .cpu(pixels, width, width, height), .none);
        try testing.expectEqual(case_face, renderer.face_scratch.items[0]);

        try renderer.text_shaper.beginKey(case_face, .regular);
        try renderer.text_shaper.appendKeyCodepoints(
            0,
            raws[0].content.codepoint.data,
            if (raws[0].content_tag == .codepoint_grapheme) graphemes[0] else &.{},
        );
        try testing.expect(try renderer.shapeKeyHasColorGlyph(case_face));

        try renderer.render(&state, pixels, width, height);
    }
}

fn shapeKeyHasColorGlyph(self: *Renderer, face_index: u16) !bool {
    const shaped = try self.text_shaper.shapeRun(face_index, .regular);
    for (shaped) |sg| {
        const glyph = self.font.face(sg.face).glyph(self.alloc, sg.glyph, 2, false) catch continue;
        if (glyph.format == .bgra) return true;
    }
    return false;
}

fn chromaticPixelCount(pixels: []const u32) usize {
    var count: usize = 0;
    for (pixels) |px| {
        const r: u8 = @truncate(px >> 16);
        const g: u8 = @truncate(px >> 8);
        const b: u8 = @truncate(px);
        if (r != g or g != b) count += 1;
    }
    return count;
}

test "termtest emoji graphemes occupy two grid cells" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const cases = [_][]const u8{
        "⬛",
        "⚫",
        "◼️",
        "🟫",
        "🤎",
        "◾",
        "🟥",
        "🔴",
        "❤️",
        "🟧",
        "🟠",
        "🔶",
        "🟨",
        "🟡",
        "⭐",
        "⬜",
        "⚪",
        "💫",
        "▫️",
        "▪️",
        "🧱",
        "🪵",
        "🌑",
        "💥",
        "🌋",
        "❤️‍🔥",
        "🔥",
        "♨️",
        "✨",
        "🌟",
        "⚡",
        "🙂",
        "😐",
        "😃",
        "😅",
        "🙃",
        "🥵",
        "😵‍💫",
        "🤯",
        "🧑‍🚒",
        "👩‍🚒",
        "👨‍🚒",
        "🧑‍🏭",
        "👩‍🏭",
        "👨‍🏭",
        "👨‍👩‍👧‍👦",
        "👩‍👩‍👧‍👦",
        "👨‍👨‍👧‍👦",
    };

    for (cases) |text| {
        var term: vt.Terminal = try .init(std.testing.io, alloc, .{
            .cols = 4,
            .rows = 1,
            .default_modes = .{ .grapheme_cluster = true },
        });
        defer term.deinit(alloc);
        var stream = term.vtStream();
        defer stream.deinit();

        stream.nextSlice(text);

        var state: vt.RenderState = .empty;
        defer state.deinit(alloc);
        try state.update(alloc, &term);

        const raws = state.row_data.get(0).cells.items(.raw);
        try testing.expectEqual(.wide, raws[0].wide);
        try testing.expectEqual(.spacer_tail, raws[1].wide);
    }
}

test "termtest emoji graphemes keep width across stream splits" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const cases = [_][]const u8{
        "❤️‍🔥",
        "😵‍💫",
        "🧑‍🚒",
        "🧑‍🏭",
        "👨‍👩‍👧‍👦",
    };

    for (cases) |text| {
        var term: vt.Terminal = try .init(std.testing.io, alloc, .{
            .cols = 12,
            .rows = 1,
            .default_modes = .{ .grapheme_cluster = true },
        });
        defer term.deinit(alloc);
        var stream = term.vtStream();
        defer stream.deinit();

        for (text) |byte| stream.nextSlice((&byte)[0..1]);

        var state: vt.RenderState = .empty;
        defer state.deinit(alloc);
        try state.update(alloc, &term);

        const raws = state.row_data.get(0).cells.items(.raw);
        try testing.expectEqual(.wide, raws[0].wide);
        try testing.expectEqual(.spacer_tail, raws[1].wide);
        try testing.expectEqual(@as(u21, 0), glyph_constraints.cellCodepoint(raws[2]));
    }
}

test "scrollback viewport scrolls and renders older content" {
    const alloc = std.testing.allocator;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 10, .rows = 4 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    for (0..20) |i| {
        var buf: [16]u8 = undefined;
        stream.nextSlice(std.fmt.bufPrint(&buf, "line{d}\r\n", .{i}) catch unreachable);
    }

    const pages = &term.screens.active.pages;
    try std.testing.expect(pages.viewport == .active);

    // At the bottom: the viewport shows the most recent lines.
    const bottom = try term.screens.active.dumpStringAlloc(alloc, .{ .viewport = .{} });
    defer alloc.free(bottom);
    try std.testing.expect(std.mem.indexOf(u8, bottom, "line19") != null);

    // Scroll up six lines: older content, no longer pinned to active.
    pages.scroll(.{ .delta_row = -6 });
    try std.testing.expect(pages.viewport != .active);
    const scrolled = try term.screens.active.dumpStringAlloc(alloc, .{ .viewport = .{} });
    defer alloc.free(scrolled);
    try std.testing.expect(std.mem.indexOf(u8, scrolled, "line19") == null);
    try std.testing.expect(std.mem.indexOf(u8, scrolled, "line13") != null);

    // RenderState follows the scrolled viewport.
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);
    const rows = state.row_data.slice();
    const first_cells = rows.items(.cells)[0].slice();
    // First visible row should start with 'l' of a line label.
    try std.testing.expectEqual(@as(u21, 'l'), first_cells.items(.raw)[0].content.codepoint.data);

    // Scrolling back to active restores the bottom.
    pages.scroll(.active);
    try std.testing.expect(pages.viewport == .active);
}

test "preedit renders sprite glyphs alongside font glyphs" {
    try testSpriteOverlay(.preedit);
}

test "search and link overlays render sprite glyphs alongside font glyphs" {
    try testSpriteOverlay(.search);
    try testSpriteOverlay(.link);
}

fn testSpriteOverlay(kind: enum { preedit, search, link }) !void {
    const alloc = std.testing.allocator;
    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 2, .rows = 1 });
    defer term.deinit(alloc);
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();
    const width: u31 = font.cell_width * 2;
    const height: u31 = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    @memset(pixels, 0);

    // The full block must use the sprite face; the adjacent A uses a font.
    try std.testing.expectEqual(Font.sprite_face_index, font.faceForCodepoint(alloc, 0x2588));
    switch (kind) {
        .preedit => try renderer.drawPreedit(&state, renderer.pixelCanvas(pixels, width, height), "█A"),
        .search => try renderer.drawSearch(&state, renderer.pixelCanvas(pixels, width, height), "█A", false),
        .link => try renderer.drawLinkHint(&state, renderer.pixelCanvas(pixels, width, height), "█A"),
    }
    const fg = argb(if (kind == .preedit) state.colors.foreground else renderer.selection_fg orelse state.colors.foreground);
    const bg = if (kind == .preedit) renderer.backgroundPixel(state.colors.background) else argb(renderer.selection_bg);
    const center = @as(usize, height / 2) * width + font.cell_width / 2;
    try std.testing.expectEqual(fg, pixels[center]);

    // Check the upper portion to exclude the preedit underline decoration.
    var font_pixels: usize = 0;
    for (0..height / 2) |y| {
        for (font.cell_width..width) |x| {
            if (pixels[y * width + x] != bg) font_pixels += 1;
        }
    }
    try std.testing.expect(font_pixels > 0);
}

test "smooth scroll crops text and overscan without touching stride padding" {
    const alloc = std.testing.allocator;
    const text = "\x1b[?25l\x1b[41mAA──AA\r\n\x1b[42mBB──BB\r\n\x1b[44mCC──CC";
    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 6, .rows = 2 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice(text);
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    // Independent, ordinary three-row viewport supplies the uncropped image.
    var reference: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 6, .rows = 3 });
    defer reference.deinit(alloc);
    var reference_stream = reference.vtStream();
    defer reference_stream.deinit();
    reference_stream.nextSlice(text);
    var reference_state: vt.RenderState = .empty;
    defer reference_state.deinit(alloc);
    try reference_state.update(alloc, &reference);
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();
    const width = font.cell_width * 6;
    const height = font.cell_height * 2;
    const expected = try alloc.alloc(u32, @as(usize, width) * font.cell_height * 3);
    defer alloc.free(expected);
    reference_state.cursor.viewport = .{ .x = 0, .y = 2, .wide_tail = false };
    try renderer.render(&reference_state, expected, width, font.cell_height * 3);
    try renderer.drawPreedit(&reference_state, renderer.pixelCanvas(expected, width, font.cell_height * 3), "IME");
    const stride = width + 3;
    const pixels = try alloc.alloc(u32, @as(usize, stride) * height);
    defer alloc.free(pixels);
    renderer.buffer_stride = stride;
    try renderer.render(&state, pixels, width, height);
    state.clean();
    term.screens.active.pages.scroll(.top);
    state.overscan_request = .{ .below = 1 };
    try state.update(alloc, &term);
    try std.testing.expectEqual(@as(usize, 3), state.row_data.len);
    try std.testing.expectEqual(@as(u16, 1), state.overscan.below);
    // Model App's cursor fixup when the active cursor occupies the overscan
    // row. Its preedit must move and clip with the terminal grid.
    state.cursor.viewport = .{ .x = 0, .y = 2, .wide_tail = false };
    for ([_]u31{ 1, font.cell_height / 3, font.cell_height - 1 }) |offset| {
        @memset(pixels, 0xdeadbeef);
        try renderer.drawScrolled(&state, &.{}, "IME", renderer.pixelCanvas(pixels, width, height), offset);
        for (0..height) |y| {
            try std.testing.expectEqualSlices(u32, expected[(y + offset) * width ..][0..width], pixels[y * stride ..][0..width]);
            for (pixels[y * stride + width ..][0..3]) |pixel| try std.testing.expectEqual(@as(u32, 0xdeadbeef), pixel);
        }
    }
    // Returning to a whole-row viewport must not retain the crop or extra row.
    state.overscan_request = .{};
    try state.update(alloc, &term);
    try renderer.render(&state, pixels, width, height);
    for (0..height) |y| {
        try std.testing.expectEqualSlices(u32, expected[y * width ..][0..width], pixels[y * stride ..][0..width]);
    }
}

test "render a simple grid" {
    const alloc = std.testing.allocator;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 8, .rows = 2 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("hi \x1b[31mred\x1b[0m");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const width: u31 = font.cell_width * 8;
    const height: u31 = font.cell_height * 2;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);

    try renderer.render(&state, pixels, width, height);

    // Something must have been drawn over the background.
    const bg = argb(state.colors.background);
    var non_bg: usize = 0;
    for (pixels) |px| {
        if (px != bg) non_bg += 1;
    }
    try std.testing.expect(non_bg > 0);
}

test "cursor splits shaping runs" {
    const alloc = std.testing.allocator;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 8, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    // Write "abc", then move the cursor onto 'b'.
    stream.nextSlice("abc\x1b[1;2H");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const width: u31 = font.cell_width * 8;
    const height: u31 = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);

    try renderer.render(&state, pixels, width, height);

    // "a", "b" (under the cursor), and "c" shape as three separate runs,
    // so ligatures cannot form across the cursor cell.
    try std.testing.expectEqual(@as(usize, 3), renderer.text_shaper.readStats().cache_misses);
}

test "cursor colors resolve from cells unless OSC 12 is set" {
    const alloc = std.testing.allocator;
    const window_bg: vt.color.RGB = .{ .r = 10, .g = 20, .b = 30 };
    const window_fg: vt.color.RGB = .{ .r = 240, .g = 230, .b = 220 };
    const cell_fg: vt.color.RGB = .{ .r = 200, .g = 10, .b = 20 };
    const cell_bg: vt.color.RGB = .{ .r = 30, .g = 40, .b = 50 };
    const osc_cursor: vt.color.RGB = .{ .r = 9, .g = 8, .b = 7 };

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 2, .rows = 1 });
    defer term.deinit(alloc);
    term.colors.background = .init(window_bg);
    term.colors.foreground = .init(window_fg);
    term.colors.cursor = .unset;

    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[38;2;200;10;20;48;2;30;40;50m \x1b[1;1H");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{
        .cursor_color = .cell_foreground,
        .cursor_text = .cell_background,
    });
    defer renderer.deinit();

    const width: u31 = font.cell_width * 2;
    const height: u31 = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);

    const center = @as(usize, font.cell_height / 2) * width + font.cell_width / 2;
    try renderer.render(&state, pixels, width, height);
    try std.testing.expectEqual(argb(cell_fg), pixels[center]);

    stream.nextSlice("\x1b[H\x1b[7;38;2;200;10;20;48;2;30;40;50m \x1b[1;1H");
    try state.update(alloc, &term);
    try renderer.render(&state, pixels, width, height);
    try std.testing.expectEqual(argb(cell_bg), pixels[center]);

    term.colors.cursor.set(osc_cursor);
    try state.update(alloc, &term);
    try renderer.render(&state, pixels, width, height);
    try std.testing.expectEqual(argb(osc_cursor), pixels[center]);
}

test "focused block cursor keeps natural height in an expanded cell" {
    const alloc = std.testing.allocator;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 1, .rows = 1 });
    defer term.deinit(alloc);
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{ .cell_height = .{ .absolute = 4 } }, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const width = font.cell_width;
    const height = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    try renderer.render(&state, pixels, width, height);

    const x = font.cell_width / 2;
    try std.testing.expectEqual(argb(state.colors.background), pixels[x]);
    try std.testing.expectEqual(
        argb(state.colors.foreground),
        pixels[@as(usize, 2) * width + x],
    );
}

test "cursor fill and glyph helpers follow TerminalColor" {
    const alloc = std.testing.allocator;
    const colors: vt.RenderState.Colors = .{
        .background = .{ .r = 1, .g = 2, .b = 3 },
        .foreground = .{ .r = 4, .g = 5, .b = 6 },
        .cursor = null,
        .palette = vt.color.default,
    };
    const fg: vt.color.RGB = .{ .r = 10, .g = 20, .b = 30 };
    const bg: vt.color.RGB = .{ .r = 40, .g = 50, .b = 60 };

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    try std.testing.expectEqual(colors.foreground, renderer.cursorFill(&colors, fg, bg));
    try std.testing.expectEqual(colors.background, renderer.cursorGlyph(&colors, fg, bg));

    renderer.cursor_color = .cell_foreground;
    renderer.cursor_text = .cell_background;
    try std.testing.expectEqual(fg, renderer.cursorFill(&colors, fg, bg));
    try std.testing.expectEqual(bg, renderer.cursorGlyph(&colors, fg, bg));

    renderer.cursor_color = .cell_background;
    renderer.cursor_text = .cell_foreground;
    try std.testing.expectEqual(bg, renderer.cursorFill(&colors, fg, bg));
    try std.testing.expectEqual(fg, renderer.cursorGlyph(&colors, fg, bg));

    var osc_colors = colors;
    osc_colors.cursor = .{ .r = 9, .g = 8, .b = 7 };
    try std.testing.expectEqual(osc_colors.cursor.?, renderer.cursorFill(&osc_colors, fg, bg));
}

test "background opacity cells controls explicit cell backgrounds" {
    const alloc = std.testing.allocator;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 2, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?25l\x1b[41m \x1b[0m ");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{ .background_alpha = 128 });
    defer renderer.deinit();

    const width: u31 = font.cell_width * 2;
    const height: u31 = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    try renderer.render(&state, pixels, width, height);

    const y = font.cell_height / 2;
    const explicit_bg = pixels[@as(usize, y) * width + font.cell_width / 2];
    const default_bg = pixels[@as(usize, y) * width + font.cell_width + font.cell_width / 2];
    try std.testing.expectEqual(argb(state.colors.palette[1]), explicit_bg);
    try std.testing.expectEqual(renderer.backgroundPixel(state.colors.background), default_bg);

    renderer.background_alpha_cells = true;
    try renderer.render(&state, pixels, width, height);
    const faded_explicit_bg = pixels[@as(usize, y) * width + font.cell_width / 2];
    try std.testing.expectEqual(renderer.backgroundPixel(state.colors.palette[1]), faded_explicit_bg);
}

test "render rectangular selection spans" {
    const alloc = std.testing.allocator;
    const selection_bg: vt.color.RGB = .{ .r = 0x12, .g = 0x34, .b = 0x56 };

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 8, .rows = 5 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?25l");

    const screen = term.screens.active;
    try screen.select(vt.Selection.init(
        screen.pages.pin(.{ .active = .{ .x = 2, .y = 1 } }).?,
        screen.pages.pin(.{ .active = .{ .x = 4, .y = 3 } }).?,
        true,
    ));

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    const rows = state.row_data.slice();
    const selections = rows.items(.selection);
    try std.testing.expectEqual(null, selections[0]);
    try std.testing.expectEqualSlices(vt.size.CellCountInt, &.{ 2, 4 }, &selections[1].?);
    try std.testing.expectEqualSlices(vt.size.CellCountInt, &.{ 2, 4 }, &selections[2].?);
    try std.testing.expectEqualSlices(vt.size.CellCountInt, &.{ 2, 4 }, &selections[3].?);
    try std.testing.expectEqual(null, selections[4]);

    var renderer: Renderer = try .init(alloc, &font, .{
        .selection_background = selection_bg,
        .background_alpha = 128,
        .background_alpha_cells = true,
    });
    defer renderer.deinit();

    const width: u31 = font.cell_width * 8;
    const height: u31 = font.cell_height * 5;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);

    try renderer.render(&state, pixels, width, height);

    const selected = argb(selection_bg);
    const background = renderer.backgroundPixel(state.colors.background);
    for (0..5) |y| {
        for (0..8) |x| {
            const px = (y * font.cell_height + font.cell_height / 2) * width +
                (x * font.cell_width + font.cell_width / 2);
            const expected = if (y >= 1 and y <= 3 and x >= 2 and x <= 4)
                selected
            else
                background;
            try std.testing.expectEqual(expected, pixels[px]);
        }
    }
}

test "copy brackets frame the bounding box of a stream selection" {
    const alloc = std.testing.allocator;

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 8, .rows = 5 });
    defer term.deinit(alloc);

    // The first row starts late and the last ends early, but the middle row
    // spans the grid, so the box covers every column of rows 1 to 3.
    const screen = term.screens.active;
    try screen.select(vt.Selection.init(
        screen.pages.pin(.{ .active = .{ .x = 5, .y = 1 } }).?,
        screen.pages.pin(.{ .active = .{ .x = 2, .y = 3 } }).?,
        false,
    ));
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const pad: u31 = 10;
    const width: u31 = font.cell_width * 8 + pad * 2;
    const height: u31 = font.cell_height * 5 + pad * 2;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    @memset(pixels, 0);

    const color: vt.color.RGB = .{ .r = 0xfd, .g = 0xea, .b = 0x3d };
    try renderer.drawCopyBrackets(&state, .cpu(pixels, width, width, height), pad, pad, font.cell_height * 5, 0, .{
        .gap = 2,
        .arm = 6,
        .thickness = 2,
        .color = color,
    });

    // Outer frame: 4 px (gap + thickness) outside rows 1-3 and columns 0-7.
    const left: usize = pad - 4;
    const right: usize = pad + font.cell_width * 8 + 4;
    const top: usize = pad + font.cell_height - 4;
    const bottom: usize = pad + font.cell_height * 4 + 4;
    const at = struct {
        fn f(p: []const u32, w: u31, x: usize, y: usize) u32 {
            return p[y * w + x];
        }
    }.f;
    const ink = argb(color);
    // Each corner's outer pixel and the far ends of both arms are inked.
    for ([_][2]usize{ .{ left, top }, .{ right - 1, top }, .{ left, bottom - 1 }, .{ right - 1, bottom - 1 } }) |corner| {
        try std.testing.expectEqual(ink, at(pixels, width, corner[0], corner[1]));
    }
    try std.testing.expectEqual(ink, at(pixels, width, left + 5, top));
    try std.testing.expectEqual(ink, at(pixels, width, left, top + 5));
    try std.testing.expectEqual(ink, at(pixels, width, right - 6, bottom - 1));
    try std.testing.expectEqual(ink, at(pixels, width, right - 1, bottom - 6));
    // Arms stop at their length, and nothing is drawn inside the gap.
    try std.testing.expectEqual(@as(u32, 0), at(pixels, width, left + 6, top));
    try std.testing.expectEqual(@as(u32, 0), at(pixels, width, left, top + 6));
    try std.testing.expectEqual(@as(u32, 0), at(pixels, width, left + 2, top + 2));
    try std.testing.expectEqual(@as(u32, 0), at(pixels, width, right - 7, top));

    // Without padding the left brackets move onto the surface edge.
    @memset(pixels, 0);
    try renderer.drawCopyBrackets(&state, .cpu(pixels, width, width, height), 0, pad, font.cell_height * 5, 0, .{
        .gap = 2,
        .arm = 6,
        .thickness = 2,
        .color = color,
    });
    try std.testing.expectEqual(ink, at(pixels, width, 0, top + 5));
    try std.testing.expectEqual(ink, at(pixels, width, 5, bottom - 1));
}

test "render kitty image placement" {
    const alloc = std.testing.allocator;

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 4, .rows = 2 });
    defer term.deinit(alloc);
    term.width_px = term.cols * font.cell_width;
    term.height_px = term.rows * font.cell_height;

    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b_Ga=T,t=d,f=24,i=1,s=1,v=1,c=1,r=1;////\x1b\\");
    try std.testing.expectEqual(@as(usize, 1), term.screens.active.kitty_images.placements.count());

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const width: u31 = font.cell_width * 4;
    const height: u31 = font.cell_height * 2;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);

    const items = try collectKittyPlacements(&font, alloc, &term, &state);
    defer alloc.free(items);
    try renderer.renderWithKittyItems(&state, items, pixels, width, height);

    var white_pixels: usize = 0;
    for (pixels) |px| {
        if (px == 0xffffffff) white_pixels += 1;
    }
    try std.testing.expect(white_pixels > 0);

    // File and shared-memory loads may expose placements before their bytes
    // arrive. They become renderable when the storage generation changes.
    const pending = term.screens.active.kitty_images.images.getPtr(1).?;
    pending.data.deinit(alloc);
    pending.data = .{ .pending = 3 };
    const pending_items = try collectKittyPlacements(&font, alloc, &term, &state);
    defer alloc.free(pending_items);
    try std.testing.expectEqual(@as(usize, 0), pending_items.len);
}

test "kitty placement collection uses the current animation frame" {
    const alloc = std.testing.allocator;

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 4, .rows = 2 });
    defer term.deinit(alloc);
    term.width_px = term.cols * font.cell_width;
    term.height_px = term.rows * font.cell_height;

    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b_Ga=T,t=d,f=24,i=1,s=1,v=1,c=1,r=1;/wAA\x1b\\");
    stream.nextSlice("\x1b_Ga=f,t=d,f=24,i=1,s=1,v=1,z=40;AAD/\x1b\\");
    stream.nextSlice("\x1b_Ga=a,i=1,r=1,z=40,s=3\x1b\\");

    const storage = &term.screens.active.kitty_images;
    try std.testing.expectEqual(@as(?u64, 40), storage.animationTick(std.testing.io, 0));
    try std.testing.expectEqual(@as(?u64, 40), storage.animationTick(std.testing.io, 40));

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);
    const items = try collectKittyPlacements(&font, alloc, &term, &state);
    defer alloc.free(items);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, items[0].image.data.bytes().?);
}

test "render kitty unicode placeholder placement" {
    const alloc = std.testing.allocator;

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 4, .rows = 2 });
    defer term.deinit(alloc);
    term.width_px = term.cols * font.cell_width;
    term.height_px = term.rows * font.cell_height;

    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b_Ga=T,t=d,f=24,i=1,s=1,v=1,U=1,c=1,r=1;////\x1b\\");
    stream.nextSlice("\x1b[38:2::0:0:1m\xf4\x8e\xbb\xae\x1b[0m");
    try std.testing.expectEqual(@as(usize, 1), term.screens.active.kitty_images.placements.count());

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const width: u31 = font.cell_width * 4;
    const height: u31 = font.cell_height * 2;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);

    const items = try collectKittyPlacements(&font, alloc, &term, &state);
    defer alloc.free(items);
    try renderer.renderWithKittyItems(&state, items, pixels, width, height);

    var white_pixels: usize = 0;
    for (pixels) |px| {
        if (px == 0xffffffff) white_pixels += 1;
    }
    try std.testing.expect(white_pixels > 0);
}

test "gpu kitty render skips images beyond the slot limit" {
    const alloc = std.testing.allocator;

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);

    const cols = 8;
    const rows = 5;
    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = cols, .rows = rows });
    defer term.deinit(alloc);
    term.width_px = term.cols * font.cell_width;
    term.height_px = term.rows * font.cell_height;

    var stream = term.vtStream();
    defer stream.deinit();
    const count = GpuDrawList.max_images + 1;
    for (0..count) |i| {
        var buf: [96]u8 = undefined;
        stream.nextSlice(try std.fmt.bufPrint(&buf, "\x1b[{d};{d}H\x1b_Ga=T,t=d,f=24,i={d},s=1,v=1,c=1,r=1,C=1,q=2;////\x1b\\", .{ i / cols + 1, i % cols + 1, i + 1 }));
    }

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);
    const items = try collectKittyPlacements(&font, alloc, &term, &state);
    defer alloc.free(items);
    try std.testing.expectEqual(@as(usize, count), items.len);

    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();
    var list: GpuDrawList = .init(alloc);
    defer list.deinit();
    try renderer.drawWithKittyItems(&state, items, .gpu(&list, font.cell_width * cols, font.cell_height * rows));
    try std.testing.expectEqual(@as(usize, GpuDrawList.max_images), list.image_uploads.items.len);
}

test "dirty row render matches full render" {
    const alloc = std.testing.allocator;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 8, .rows = 3 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?25l\x1b[3ma\u{0301}aaaaaaa\r\nb\u{0323}bbbbbbb\r\ncccccccc");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 25.25, .{ .cell_height = .{ .absolute = -8 } }, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const width: u31 = font.cell_width * 8;
    const height: u31 = font.cell_height * 3;
    const dirty_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(dirty_pixels);
    const full_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(full_pixels);

    try renderer.render(&state, dirty_pixels, width, height);
    state.dirty = .false;
    for (state.row_data.items(.dirty)) |*dirty| dirty.* = false;

    stream.nextSlice("\x1b[2;2HX");
    try state.update(alloc, &term);
    try std.testing.expectEqual(vt.RenderState.Dirty.partial, state.dirty);

    try renderer.renderDirty(&state, dirty_pixels, width, height);
    try renderer.render(&state, full_pixels, width, height);
    try std.testing.expectEqualSlices(u32, full_pixels, dirty_pixels);
}

test "extreme cell height shrinking falls back to full damage" {
    const alloc = std.testing.allocator;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 2, .rows = 2 });
    defer term.deinit(alloc);
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{ .cell_height = .{ .percent = -100 } }, null);
    defer font.deinit(alloc);
    try std.testing.expect(font.multi_row_overhang);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const width: u31 = font.cell_width * 2;
    const height: u31 = font.cell_height * 2;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    try renderer.renderDirty(&state, pixels, width, height);

    try std.testing.expectEqual(@as(usize, 1), renderer.rendered_rects.items.len);
    try std.testing.expectEqual(PixelRect{
        .x = 0,
        .y = 0,
        .width = width,
        .height = height,
    }, renderer.rendered_rects.items[0]);
}

test "dirty row render repaints chained overhang rows like a full render" {
    const alloc = std.testing.allocator;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 4, .rows = 4 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    // Breve and double-acute capitals exceed the ascender in common
    // monospace faces, so rows 1-3 each ink into the row above.
    stream.nextSlice("\x1b[?25labcd\r\n\u{102}\u{150}\u{102}\u{150}\r\n\u{150}\u{102}\u{150}\u{102}\r\n\u{102}\u{150}\u{102}\u{150}");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    try std.testing.expect(!font.neighbor_row_overhang);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();

    const width: u31 = font.cell_width * 4;
    const height: u31 = font.cell_height * 4;
    const dirty_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(dirty_pixels);
    const full_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(full_pixels);

    try renderer.render(&state, dirty_pixels, width, height);
    try std.testing.expect(renderer.row_overhang.isSet(2) and renderer.row_overhang.isSet(3));
    state.dirty = .false;
    for (state.row_data.items(.dirty)) |*dirty| dirty.* = false;

    // Repainting row 3 clears ink row 3 left in row 2, so row 2 is
    // repainted; row 2 in turn inks into row 1 and must not blend twice.
    stream.nextSlice("\x1b[4;1Hwxyz");
    try state.update(alloc, &term);

    try renderer.renderDirty(&state, dirty_pixels, width, height);
    try renderer.render(&state, full_pixels, width, height);
    try std.testing.expectEqualSlices(u32, full_pixels, dirty_pixels);
}

test "cell damage render matches full render for sparse row churn" {
    const alloc = std.testing.allocator;
    const cols = 48;
    const rows = 6;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = cols, .rows = rows });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var partial: Renderer = try .init(alloc, &font, .{
        .track_cell_damage = true,
        .partial_cell_raster = true,
    });
    defer partial.deinit();
    var reference: Renderer = try .init(alloc, &font, .{});
    defer reference.deinit();

    const width: u31 = font.cell_width * cols;
    const height: u31 = font.cell_height * rows;
    const partial_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(partial_pixels);
    const full_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(full_pixels);

    for (0..20) |frame| {
        var output: std.Io.Writer.Allocating = .init(alloc);
        defer output.deinit();
        try output.writer.writeAll("\x1b[H");
        for (0..rows) |y| {
            if (y > 0) try output.writer.writeAll("\r\n");
            try output.writer.print("{d:0>6} stable row {d:0>2}   ", .{ frame, y });
        }
        stream.nextSlice(output.writer.buffered());
        try state.update(alloc, &term);

        if (frame == 0) {
            try partial.render(&state, partial_pixels, width, height);
        } else {
            try partial.renderDirty(&state, partial_pixels, width, height);
        }
        try reference.render(&state, full_pixels, width, height);
        try std.testing.expectEqualSlices(u32, full_pixels, partial_pixels);

        for (state.row_data.items(.dirty)) |*dirty| dirty.* = false;
        state.dirty = .false;
    }
}

test "cell damage repairs rotating stale buffers" {
    const alloc = std.testing.allocator;
    const cols = 24;
    const rows = 3;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = cols, .rows = rows });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var partial: Renderer = try .init(alloc, &font, .{});
    defer partial.deinit();
    var reference: Renderer = try .init(alloc, &font, .{});
    defer reference.deinit();

    const width: u31 = font.cell_width * cols;
    const height: u31 = font.cell_height * rows;
    const frame_len = @as(usize, width) * height;
    const buffers = try alloc.alloc(u32, frame_len * 3);
    defer alloc.free(buffers);
    const full_pixels = try alloc.alloc(u32, frame_len);
    defer alloc.free(full_pixels);
    var history: [2]std.ArrayList(PixelRect) = .{ .empty, .empty };
    defer for (&history) |*rects| rects.deinit(alloc);

    stream.nextSlice("\x1b[?25l\x1b[H0000 stable row 0\r\n0000 stable row 1\r\n0000 stable row 2");
    try state.update(alloc, &term);
    try partial.render(&state, buffers[0..frame_len], width, height);
    @memcpy(buffers[frame_len .. frame_len * 2], buffers[0..frame_len]);
    @memcpy(buffers[frame_len * 2 .. frame_len * 3], buffers[0..frame_len]);
    for (state.row_data.items(.dirty)) |*dirty| dirty.* = false;
    state.dirty = .false;

    for (0..12) |frame| {
        var output: std.Io.Writer.Allocating = .init(alloc);
        defer output.deinit();
        try output.writer.print(
            "\x1b[H{d:0>4} stable row 0\r\n{d:0>4} stable row 1\r\n{d:0>4} stable row 2",
            .{ frame + 1, frame + 1, frame + 1 },
        );
        stream.nextSlice(output.writer.buffered());
        try state.update(alloc, &term);

        const target_index = (frame + 1) % 3;
        const newest_index = frame % 3;
        const target = buffers[target_index * frame_len ..][0..frame_len];
        const newest = buffers[newest_index * frame_len ..][0..frame_len];
        for (history[0..@min(frame, history.len)]) |rects| {
            for (rects.items) |rect| {
                for (rect.y..rect.y + rect.height) |y| {
                    const offset = @as(usize, y) * width + rect.x;
                    @memcpy(target[offset..][0..rect.width], newest[offset..][0..rect.width]);
                }
            }
        }

        try partial.renderDirty(&state, target, width, height);
        try reference.render(&state, full_pixels, width, height);
        try std.testing.expectEqualSlices(u32, full_pixels, target);

        history[1].clearRetainingCapacity();
        try history[1].appendSlice(alloc, history[0].items);
        history[0].clearRetainingCapacity();
        try history[0].appendSlice(alloc, partial.rendered_rects.items);
        for (state.row_data.items(.dirty)) |*dirty| dirty.* = false;
        state.dirty = .false;
    }
}

test "cell damage clips an adjacent text run to the cleared interval" {
    const alloc = std.testing.allocator;
    const cols = 12;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = cols, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?25l aaaaaaaaaaa");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var partial: Renderer = try .init(alloc, &font, .{
        .track_cell_damage = true,
        .partial_cell_raster = true,
    });
    defer partial.deinit();
    var reference: Renderer = try .init(alloc, &font, .{});
    defer reference.deinit();

    const width: u31 = font.cell_width * cols;
    const height: u31 = font.cell_height;
    const partial_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(partial_pixels);
    const full_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(full_pixels);

    try partial.render(&state, partial_pixels, width, height);
    for (state.row_data.items(.dirty)) |*dirty| dirty.* = false;
    state.dirty = .false;

    // Changing this non-text cell pads damage one cell into the adjacent
    // shaping run. The whole run must be shaped, but only the cleared two
    // cells may be blended into the existing framebuffer.
    stream.nextSlice("\x1b[H\x1b[41m \x1b[0m");
    try state.update(alloc, &term);
    try partial.renderDirty(&state, partial_pixels, width, height);
    try std.testing.expectEqual(CellRange{ .start = 0, .end = 2 }, partial.cell_damage_tracker.damageForRow(0).?);

    try reference.render(&state, full_pixels, width, height);
    try std.testing.expectEqualSlices(u32, full_pixels, partial_pixels);
}

test "cell damage redraws symbol ink spilling into the interval" {
    const alloc = std.testing.allocator;
    const cols = 10;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = cols, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?25l      x");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);
    try std.testing.expectEqual(
        @as(u2, 2),
        glyph_constraints.constraintWidth(state.row_data.get(0).cells.items(.raw), 5, cols),
    );

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var partial: Renderer = try .init(alloc, &font, .{});
    defer partial.deinit();
    var reference: Renderer = try .init(alloc, &font, .{});
    defer reference.deinit();

    const width: u31 = font.cell_width * cols;
    const height: u31 = font.cell_height;
    const partial_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(partial_pixels);
    const full_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(full_pixels);
    try partial.render(&state, partial_pixels, width, height);
    for (state.row_data.items(.dirty)) |*dirty| dirty.* = false;
    state.dirty = .false;

    // The symbol at cell 5 renders across the space at cell 6. Damage for
    // cell 7 clears cell 6 as bearing slack, so the adjacent symbol run
    // must be redrawn even though its cells do not overlap the interval.
    stream.nextSlice("\x1b[1;8Hy");
    try state.update(alloc, &term);
    try partial.renderDirty(&state, partial_pixels, width, height);
    try std.testing.expectEqual(CellRange{ .start = 6, .end = 9 }, partial.cell_damage_tracker.damageForRow(0).?);

    try reference.render(&state, full_pixels, width, height);
    try std.testing.expectEqualSlices(u32, full_pixels, partial_pixels);
}

test "scroll invalidates newly exposed cell fingerprints" {
    const alloc = std.testing.allocator;
    const cols = 4;
    const rows = 3;

    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = cols, .rows = rows });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?25l");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();
    var reference: Renderer = try .init(alloc, &font, .{});
    defer reference.deinit();

    const width: u31 = font.cell_width * cols;
    const height: u31 = font.cell_height * rows;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    const full_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(full_pixels);
    try renderer.render(&state, pixels, width, height);

    try renderer.shiftCellState(rows, cols, 1);
    try std.testing.expect(renderer.cell_damage_tracker.fingerprintIsValid(0));
    try std.testing.expect(renderer.cell_damage_tracker.fingerprintIsValid(1));
    try std.testing.expect(!renderer.cell_damage_tracker.fingerprintIsValid(2));

    const bottom_start = @as(usize, 2 * font.cell_height) * width;
    @memset(pixels[bottom_start..], 0xffabcdef);
    for (state.row_data.items(.dirty)) |*dirty| dirty.* = false;
    state.row_data.items(.dirty)[2] = true;
    state.dirty = .partial;
    try renderer.renderDirty(&state, pixels, width, height);
    try std.testing.expectEqual(CellRange{ .start = 0, .end = cols }, renderer.cell_damage_tracker.damageForRow(2).?);

    try reference.render(&state, full_pixels, width, height);
    try std.testing.expectEqualSlices(u32, full_pixels, pixels);
}

test "cell damage repaints dirty rows after terminal colors change" {
    const alloc = std.testing.allocator;
    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 4, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?25labcd");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);
    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();
    var reference: Renderer = try .init(alloc, &font, .{});
    defer reference.deinit();

    const width: u31 = font.cell_width * 4;
    const height: u31 = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    const full_pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(full_pixels);
    try renderer.render(&state, pixels, width, height);

    state.colors.background = .{ .r = 12, .g = 34, .b = 56 };
    state.row_data.items(.dirty)[0] = true;
    state.dirty = .partial;
    try renderer.renderDirty(&state, pixels, width, height);
    try std.testing.expectEqual(CellRange{ .start = 0, .end = 4 }, renderer.cell_damage_tracker.damageForRow(0).?);

    try reference.render(&state, full_pixels, width, height);
    try std.testing.expectEqualSlices(u32, full_pixels, pixels);
}

test "top-right overlay keeps the newest complete grapheme clusters" {
    const cps = [_]u21{ 'a', '界', 'b' };

    try std.testing.expectEqual(
        OverlayText{ .start = 0, .width = 3 },
        overlayText(&cps, 3, false),
    );
    try std.testing.expectEqual(
        OverlayText{ .start = 1, .width = 3 },
        overlayText(&cps, 3, true),
    );
    try std.testing.expectEqual(
        OverlayText{ .start = 2, .width = 1 },
        overlayText(&cps, 2, true),
    );
}

test "search match uses its own highlight background" {
    const alloc = std.testing.allocator;
    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 2, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("x");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();
    renderer.search_bg = .{ .r = 0xff, .g = 0xe6, .b = 0x29 };
    renderer.search_fg = .{ .r = 0x1c, .g = 0x20, .b = 0x24 };
    renderer.search_range = .{
        .start = .{ .x = 0, .y = 0 },
        .end = .{ .x = 0, .y = 0 },
    };
    renderer.search_matches = &.{ true, false };

    const width = font.cell_width * 2;
    const height = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    try renderer.render(&state, pixels, width, height);

    var highlighted: usize = 0;
    for (0..height) |y| {
        for (0..font.cell_width) |x| {
            if (pixels[y * width + x] == argb(renderer.search_bg)) highlighted += 1;
        }
    }
    try std.testing.expect(highlighted > 0);
}

test "unselected search match tints its existing background" {
    const alloc = std.testing.allocator;
    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 2, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("x");

    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);

    var font: Font = try .init(alloc, "monospace", 16, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();
    renderer.search_bg = .{ .r = 0xff, .g = 0xe6, .b = 0x29 };
    renderer.search_matches = &.{ true, false };

    const width = font.cell_width * 2;
    const height = font.cell_height;
    const pixels = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(pixels);
    try renderer.render(&state, pixels, width, height);

    const expected = renderer.backgroundPixel(blendRgb(
        renderer.search_bg,
        state.colors.background,
        search_match_alpha,
    ));
    var highlighted: usize = 0;
    for (0..height) |y| {
        for (0..font.cell_width) |x| {
            if (pixels[y * width + x] == expected) highlighted += 1;
        }
    }
    try std.testing.expect(highlighted > 0);
    try std.testing.expect(expected != argb(renderer.search_bg));
}

test "fractional pen accumulates within clusters and reanchors at grid cells" {
    const alloc = std.testing.allocator;
    var term: vt.Terminal = try .init(std.testing.io, alloc, .{ .cols = 3, .rows = 1 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?25laaa");
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &term);
    var font: Font = try .init(alloc, "monospace", 25.25, .{}, null);
    defer font.deinit(alloc);
    var renderer: Renderer = try .init(alloc, &font, .{});
    defer renderer.deinit();
    try renderer.text_shaper.beginKey(0, .regular);
    for (0..3) |i| try renderer.text_shaper.appendKeyCodepoints(@intCast(i), 'a', &.{});
    const shaped = try renderer.text_shaper.shapeRun(0, .regular);
    try std.testing.expectEqual(@as(usize, 3), shaped.len);
    // Synthetic HB output makes accidental pixel truncation, y-sign errors,
    // repeated fractional translation, and failure to reset the pen distinct.
    shaped[0].x_advance = 83;
    shaped[0].x_offset = -13;
    shaped[0].y_offset = 21;
    shaped[1].cluster = 0;
    shaped[1].x_advance = 109;
    shaped[1].x_offset = -18;
    shaped[1].y_offset = 0;
    shaped[2].x_offset = 3;
    shaped[2].y_offset = -7;
    const width = font.cell_width * 3;
    const height = font.cell_height;
    const actual = try alloc.alloc(u32, @as(usize, width) * height);
    defer alloc.free(actual);
    const expected = try alloc.alloc(u32, actual.len);
    defer alloc.free(expected);
    @memset(expected, argb(state.colors.background));
    const phases = [_]Font.Phase{ .{ .x = 51, .y = 43 }, .{ .x = 1 }, .{ .x = 3, .y = 7 } };
    const origins_x = [_]i32{ -1, 1, @as(i32, font.cell_width) * 2 };
    const origins_y = [_]i32{ -1, 0, 0 };
    for (shaped, phases, origins_x, origins_y) |sg, phase, x, y| {
        const g = try font.face(0).glyphPhase(alloc, sg.glyph, 1, false, phase, 0);
        blitGlyph(expected, width, width, height, g, x + g.bearing_x, @as(i32, font.baseline) + y - g.bearing_y, argb(state.colors.foreground), false, null);
    }
    try renderer.render(&state, actual, width, height);
    try std.testing.expectEqualSlices(u32, expected, actual);
}
