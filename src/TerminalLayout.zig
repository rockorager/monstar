//! Physical terminal-grid geometry inside a window surface.

const TerminalLayout = @This();

const std = @import("std");

pub const Padding = struct {
    top: u31 = 0,
    right: u31 = 0,
    bottom: u31 = 0,
    left: u31 = 0,
};

surface_width: u31,
surface_height: u31,
grid_x: u31,
grid_y: u31,
grid_width: u31,
grid_height: u31,
columns: u16,
rows: u16,
padding: Padding,

/// Where the pixels left over after fitting whole cells go. The values and
/// their meanings match Ghostty's `window-padding-balance`.
pub const Balance = enum {
    /// Leave them on the right and bottom.
    false,
    /// Split them across opposing edges, but cap the top so it does not
    /// grow far beyond the horizontal padding.
    true,
    /// Split them evenly across opposing edges.
    equal,
};

pub fn init(
    surface_width: u31,
    surface_height: u31,
    cell_width: u31,
    cell_height: u31,
    requested: Padding,
    balance: Balance,
) TerminalLayout {
    std.debug.assert(cell_width > 0 and cell_height > 0);

    const horizontal = fitPadding(surface_width, cell_width, requested.left, requested.right);
    const vertical = fitPadding(surface_height, cell_height, requested.top, requested.bottom);
    const available_width = surface_width - horizontal.before - horizontal.after;
    const available_height = surface_height - vertical.before - vertical.after;
    const columns: u16 = @intCast(@min(
        std.math.maxInt(u16),
        @max(1, available_width / cell_width),
    ));
    const rows: u16 = @intCast(@min(
        std.math.maxInt(u16),
        @max(1, available_height / cell_height),
    ));
    const grid_width = @min(surface_width - horizontal.before, @as(u31, columns) * cell_width);
    const grid_height = @min(surface_height - vertical.before, @as(u31, rows) * cell_height);
    const balanced = balance != .false;
    const left = horizontal.before + if (balanced) (available_width -| grid_width) / 2 else 0;
    const balanced_top = vertical.before + if (balanced) (available_height -| grid_height) / 2 else 0;
    // Like Ghostty, cap the top at the mean horizontal padding plus half a
    // cell and move the excess to the bottom, but never below the request.
    const max_top = (horizontal.before +| horizontal.after +| cell_width) / 2;
    const top = if (balance == .true)
        @max(vertical.before, @min(balanced_top, max_top))
    else
        balanced_top;

    return .{
        .surface_width = surface_width,
        .surface_height = surface_height,
        .grid_x = left,
        .grid_y = top,
        .grid_width = grid_width,
        .grid_height = grid_height,
        .columns = columns,
        .rows = rows,
        .padding = .{
            .top = top,
            .right = surface_width - left - grid_width,
            .bottom = surface_height - top - grid_height,
            .left = left,
        },
    };
}

/// Fit requested padding while retaining one full cell whenever the surface
/// itself can contain one. If both sides must shrink, preserve their ratio.
fn fitPadding(surface: u31, cell: u31, before: u31, after: u31) struct { before: u31, after: u31 } {
    const capacity = surface -| @min(surface, cell);
    const total = @as(u64, before) + after;
    if (total <= capacity) return .{ .before = before, .after = after };
    if (total == 0) return .{ .before = 0, .after = 0 };

    const fitted_before: u31 = @intCast((@as(u64, capacity) * before) / total);
    return .{
        .before = fitted_before,
        .after = capacity - fitted_before,
    };
}

test "layout keeps requested padding and puts cell remainder at the end" {
    const layout = init(105, 86, 10, 20, .{ .left = 4, .right = 6, .top = 2, .bottom = 3 }, .false);
    try std.testing.expectEqual(@as(u16, 9), layout.columns);
    try std.testing.expectEqual(@as(u16, 4), layout.rows);
    try std.testing.expectEqual(@as(u31, 4), layout.grid_x);
    try std.testing.expectEqual(@as(u31, 2), layout.grid_y);
    try std.testing.expectEqual(@as(u31, 90), layout.grid_width);
    try std.testing.expectEqual(@as(u31, 80), layout.grid_height);
    try std.testing.expectEqual(Padding{ .left = 4, .right = 11, .top = 2, .bottom = 4 }, layout.padding);
}

test "layout balances cell remainder equally across opposing edges" {
    const even = init(1068, 1870, 11, 26, .{ .left = 14, .right = 14, .top = 14, .bottom = 14 }, .equal);
    try std.testing.expectEqual(@as(u16, 94), even.columns);
    try std.testing.expectEqual(@as(u16, 70), even.rows);
    try std.testing.expectEqual(@as(u31, 17), even.grid_x);
    try std.testing.expectEqual(@as(u31, 25), even.grid_y);
    try std.testing.expectEqual(Padding{ .left = 17, .right = 17, .top = 25, .bottom = 25 }, even.padding);

    const odd = init(105, 86, 10, 20, .{ .left = 4, .right = 6, .top = 2, .bottom = 3 }, .equal);
    try std.testing.expectEqual(@as(u16, 9), odd.columns);
    try std.testing.expectEqual(@as(u16, 4), odd.rows);
    try std.testing.expectEqual(@as(u31, 6), odd.grid_x);
    try std.testing.expectEqual(@as(u31, 2), odd.grid_y);
    try std.testing.expectEqual(Padding{ .left = 6, .right = 9, .top = 2, .bottom = 4 }, odd.padding);
}

test "layout caps balanced top padding and keeps requested padding" {
    // Ghostty's own case: 15 px of balanced top exceeds the 10 px cap, so
    // 5 px move to the bottom.
    const capped = init(1090, 1070, 20, 40, .{}, .true);
    try std.testing.expectEqual(Padding{ .left = 5, .right = 5, .top = 10, .bottom = 20 }, capped.padding);

    // A requested top above the cap stays; Ghostty would shrink it to 10.
    const requested = init(1090, 1070, 20, 40, .{ .top = 30, .bottom = 30 }, .true);
    try std.testing.expectEqual(@as(u16, 25), requested.rows);
    try std.testing.expectEqual(Padding{ .left = 5, .right = 5, .top = 30, .bottom = 40 }, requested.padding);
}

test "layout reduces excessive padding to retain a cell" {
    const layout = init(20, 20, 10, 10, .{ .left = 30, .right = 10, .top = 50, .bottom = 50 }, .false);
    try std.testing.expectEqual(@as(u16, 1), layout.columns);
    try std.testing.expectEqual(@as(u16, 1), layout.rows);
    try std.testing.expectEqual(@as(u31, 7), layout.padding.left);
    try std.testing.expectEqual(@as(u31, 3), layout.padding.right);
    try std.testing.expectEqual(@as(u31, 5), layout.padding.top);
    try std.testing.expectEqual(@as(u31, 5), layout.padding.bottom);
}

test "layout clips one cell when the surface is smaller than a cell" {
    const layout = init(4, 7, 10, 20, .{ .left = 2, .right = 2, .top = 2, .bottom = 2 }, .true);
    try std.testing.expectEqual(@as(u16, 1), layout.columns);
    try std.testing.expectEqual(@as(u16, 1), layout.rows);
    try std.testing.expectEqual(@as(u31, 4), layout.grid_width);
    try std.testing.expectEqual(@as(u31, 7), layout.grid_height);
    try std.testing.expectEqual(Padding{}, layout.padding);
}
