//! Runs bounded, balanced key and pointer plans on the owning terminal's readiness loop.
const std = @import("std");
const vt = @import("howl_vt").Terminal;
const Socket = @import("Socket.zig");
const Terminal = @import("Terminal.zig");
const P = @import("Protocol.zig").InputPlan;
const Input = @This();

active: ?Active = null,
last: ?P.Progress = null,
next_id: u64 = 0,

const Active = struct {
    steps: []P.Step,
    progress: P.Progress,
    deadline: Socket.Deadline,
    wake: ?Socket.Deadline = null,
    pending_step: bool = false,
    failed: bool = false,
    cleanup_uncertain: bool = false,
    button_release_expected: bool = false,
    clear_button_on_drain: bool = false,
};

/// Refuse an invalid suffix or an unbalanced hold before admitting any input.
pub fn start(self: *Input, allocator: std.mem.Allocator, steps: []const P.Step, rows: u16, cols: u16) !void {
    if (self.active != null) return error.PlanBusy;
    if (steps.len == 0 or steps.len > P.max_steps) return error.InvalidPlan;
    var held: [P.max_held]?P.Key = @splat(null);
    var button: ?P.Button = null;
    var pointer: ?P.PointerCell = null;
    var duration: u32 = 0;
    for (steps) |step| switch (step.op) {
        .key_down, .key_up => {
            if (step.button != null or step.row != null or step.col != null or step.ms != null) return error.InvalidPlan;
            try edge(&held, step.key orelse return error.InvalidPlan, step.op == .key_down);
        },
        .move, .button_down, .button_up => {
            if (step.key != null or step.ms != null) return error.InvalidPlan;
            const point = try resolveCell(step, pointer);
            if (point.row >= rows or point.col >= cols) return error.InvalidPlan;
            pointer = point;
            switch (step.op) {
                .move => if (step.button != null or step.row == null) return error.InvalidPlan,
                .button_down => {
                    if (button != null) return error.InvalidPlan;
                    button = step.button orelse return error.InvalidPlan;
                },
                .button_up => {
                    if (button == null or button != step.button) return error.InvalidPlan;
                    button = null;
                },
                else => return error.InvalidPlan,
            }
        },
        .wait => {
            if (step.key != null or step.button != null or step.row != null or step.col != null) return error.InvalidPlan;
            const delay = step.ms orelse return error.InvalidPlan;
            duration += delay;
            if (delay == 0 or duration > P.max_wait_ms) return error.InvalidPlan;
        },
    };
    if (held[0] != null or button != null) return error.InvalidPlan;
    const id = std.math.add(u64, self.next_id, 1) catch return error.InvalidPlan;
    const deadline = try Socket.Deadline.start(P.max_wait_ms + 3000);
    self.active = .{ .steps = try allocator.dupe(P.Step, steps), .progress = .{ .id = id }, .deadline = deadline };
    self.next_id = id;
}

/// Targets one exact active plan; a late cancel cannot release another plan's keys.
pub fn cancel(self: *Input, id: u64) !void {
    const active = if (self.active) |*value| value else return error.StalePlan;
    if (active.progress.id != id) return error.StalePlan;
    active.progress.outcome = .cancelling;
    active.wake = null;
}

/// Frees an execution when its terminal is retired.
pub fn deinit(self: *Input, allocator: std.mem.Allocator) void {
    if (self.active) |active| allocator.free(active.steps);
}

fn finish(self: *Input, allocator: std.mem.Allocator, outcome: @FieldType(P.Progress, "outcome")) void {
    const active = self.active orelse return;
    allocator.free(active.steps);
    self.last = active.progress;
    self.last.?.outcome = outcome;
    self.active = null;
}

fn edge(held: *[P.max_held]?P.Key, key: P.Key, down: bool) !void {
    const existing = std.mem.indexOfScalar(?P.Key, held, key);
    if (down) {
        if (existing != null) return error.InvalidPlan;
        const free = std.mem.indexOfScalar(?P.Key, held, null) orelse return error.InvalidPlan;
        held[free] = key;
    } else {
        const found = existing orelse return error.InvalidPlan;
        std.mem.copyForwards(?P.Key, held[found .. held.len - 1], held[found + 1 ..]);
        held[held.len - 1] = null;
    }
}

fn resolveCell(step: P.Step, previous: ?P.PointerCell) !P.PointerCell {
    if (step.row) |row| return .{ .row = row, .col = step.col orelse return error.InvalidPlan };
    if (step.col != null) return error.InvalidPlan;
    return previous orelse error.InvalidPlan;
}

fn emitPointer(terminal: *Terminal, allocator: std.mem.Allocator, progress: *const P.Progress, point: P.PointerCell, kind: vt.MouseEventKind, button: ?P.Button) !bool {
    const view = terminal.observation().semanticView(0);
    if (point.row >= view.rows or point.col >= view.cols) return error.InvalidPlan;
    const tracking = terminal.observation().interactionState();
    if (tracking.mouse_protocol == .sgr_pixel) return error.PixelMouseUnsupported;
    return terminal.queueEvent(allocator, .{ .mouse = .{
        .kind = kind,
        .button = if (button) |value| switch (value) {
            .left => .left,
            .middle => .middle,
            .right => .right,
        } else .none,
        .row = point.row,
        .col = point.col,
        .mod = modifiers(&progress.held),
        .buttons_down = if (progress.held_button) |value| switch (value) {
            .left => 1,
            .middle => 2,
            .right => 4,
        } else 0,
    } });
}

fn releaseButton(active: *Active, terminal: *Terminal, allocator: std.mem.Allocator, point: P.PointerCell) !void {
    const progress = &active.progress;
    progress.pending = try emitPointer(terminal, allocator, progress, point, .release, progress.held_button);
    if (progress.pending) {
        active.clear_button_on_drain = true;
    } else {
        progress.held_button = null;
        if (active.button_release_expected) active.cleanup_uncertain = true;
    }
    active.button_release_expected = false;
}

fn emitKey(terminal: *Terminal, allocator: std.mem.Allocator, held: [P.max_held]?P.Key, key: P.Key, down: bool) !bool {
    const identity: vt.Key = switch (key) {
        .ctrl => .{ .named = .left_control },
        .shift => .{ .named = .left_shift },
        .alt => .{ .named = .left_alt },
        .esc => .{ .named = .escape },
        .enter => .{ .named = .enter },
        .tab => .{ .named = .tab },
        .backspace => .{ .named = .backspace },
        .up => .{ .named = .up },
        .down => .{ .named = .down },
        .left => .{ .named = .left },
        .right => .{ .named = .right },
        else => try vt.Key.initUnicode(@tagName(key)[0]),
    };
    return terminal.queueEvent(allocator, .{ .key = .{ .key = identity, .mods = modifiers(&held), .action = if (down) .press else .release } });
}

fn modifiers(held: *const [P.max_held]?P.Key) vt.InputModifier {
    return .{
        .control = std.mem.indexOfScalar(?P.Key, held, .ctrl) != null,
        .shift = std.mem.indexOfScalar(?P.Key, held, .shift) != null,
        .alt = std.mem.indexOfScalar(?P.Key, held, .alt) != null,
    };
}

/// Advances at most one edge. A pending PTY write is the wakeup, not polling.
pub fn turn(self: *Input, terminal: *Terminal, allocator: std.mem.Allocator) !?i32 {
    const active = if (self.active) |*value| value else return null;
    if (terminal.child_exit != null or terminal.write_closed) {
        self.finish(allocator, .unknown);
        return null;
    }
    const limit = try active.deadline.remaining();
    if (limit == 0) {
        terminal.discardInput();
        self.finish(allocator, .unknown);
        return null;
    }
    if (terminal.inputPending()) return limit;
    const progress = &active.progress;
    if (progress.pending) {
        progress.pending = false;
        if (active.pending_step) {
            progress.processed += 1;
            progress.written += 1;
            active.pending_step = false;
        } else {
            progress.cleanup_written += 1;
        }
        if (active.clear_button_on_drain) {
            progress.held_button = null;
            active.clear_button_on_drain = false;
        }
    }
    if (progress.outcome == .cancelling) {
        if (progress.held_button != null) {
            releaseButton(active, terminal, allocator, progress.pointer.?) catch {
                // If the child changed geometry or mode, do not move the
                // release to a different cell and pretend it was delivered.
                progress.held_button = null;
                active.cleanup_uncertain = true;
            };
            return if (progress.pending) limit else 0;
        }
        var index: usize = progress.held.len;
        while (index > 0) {
            index -= 1;
            const key = progress.held[index] orelse continue;
            progress.held[index] = null;
            progress.pending = emitKey(terminal, allocator, progress.held, key, false) catch {
                self.finish(allocator, .unknown);
                return null;
            };
            return if (progress.pending) limit else 0;
        }
        self.finish(allocator, if (active.cleanup_uncertain) .unknown else if (active.failed) .failed else .cancelled);
        return null;
    }
    if (active.wake) |wake| {
        const remaining = try wake.remaining();
        if (remaining != 0) return @min(remaining, limit);
        active.wake = null;
        progress.processed += 1;
    }
    if (progress.processed == active.steps.len) {
        self.finish(allocator, .completed);
        return null;
    }
    const step = active.steps[progress.processed];
    if (step.op == .wait) {
        active.wake = try Socket.Deadline.start(step.ms.?);
        return @min(@as(i32, step.ms.?), limit);
    }

    applyStep(active, terminal, allocator, step) catch {
        active.failed = true;
        progress.outcome = .cancelling;
        return 0;
    };
    if (active.cleanup_uncertain) progress.outcome = .cancelling;
    active.pending_step = progress.pending;
    if (!progress.pending) progress.processed += 1;
    return if (progress.pending) limit else 0;
}

fn applyStep(active: *Active, terminal: *Terminal, allocator: std.mem.Allocator, step: P.Step) !void {
    const progress = &active.progress;
    switch (step.op) {
        .move, .button_down, .button_up => {
            const point = try resolveCell(step, progress.pointer);
            switch (step.op) {
                .move => progress.pending = try emitPointer(terminal, allocator, progress, point, .move, null),
                .button_down => {
                    const mode = terminal.observation().interactionState();
                    progress.pending = try emitPointer(terminal, allocator, progress, point, .press, step.button);
                    progress.held_button = step.button;
                    active.button_release_expected = progress.pending and mode.mouse_tracking != .x10;
                },
                .button_up => try releaseButton(active, terminal, allocator, point),
                else => return error.InvalidPlan,
            }
            progress.pointer = point;
        },
        .key_down, .key_up => {
            var held = progress.held;
            const key = step.key.?;
            const down = step.op == .key_down;
            try edge(&held, key, down);
            progress.pending = try emitKey(terminal, allocator, held, key, down);
            progress.held = held;
        },
        .wait => return error.InvalidPlan,
    }
}

test "plans reject unmatched holds and actions outside the terminal" {
    var input: Input = .{};
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidPlan, input.start(allocator, &.{.{ .op = .key_down, .key = .ctrl }}, 24, 80));
    try std.testing.expectError(error.InvalidPlan, input.start(allocator, &.{.{ .op = .move, .row = 24, .col = 0 }}, 24, 80));
    try std.testing.expectError(error.InvalidPlan, input.start(allocator, &.{
        .{ .op = .button_down, .button = .left, .row = 1, .col = 2 },
        .{ .op = .button_up, .button = .right },
    }, 24, 80));
    try std.testing.expectError(error.InvalidPlan, input.start(allocator, &.{
        .{ .op = .button_down, .button = .left, .row = 1, .col = 2 },
    }, 24, 80));
    try std.testing.expect(input.active == null);
}
