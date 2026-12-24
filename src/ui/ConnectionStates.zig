const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");

pub const Status = struct {
    offline: bool = false,
    storage_failed: bool = false,
    syncing: bool = false,
    ready: bool = false,
    reader_failed: bool = false,
    loading_older: bool = false,
    room_count: usize = 0,
    is_preview: bool = false,
    messages: []const Inbox.Message = &.{},
    room_title: ?[]const u8 = null,
    crypto_status: Inbox.Crypto.Status = .disabled,
    outbox_failure: ?Inbox.Action.Failure = null,
};

pub const Action = enum { none, retry, back_to_timeline };

/// Full Stitch Loading & Connection Diagnostics screen.
pub fn view(c: *ui.Context, sys: design.System, st: Status) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    // Header
    {
        const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (compact and design.iconButton(c, "diag-back", .chevron_left, false, sys, "Back")) {
            action = .back_to_timeline;
        }
        design.icon(c, if (st.offline or st.storage_failed) .cloud_off else .check_circle, 16, if (st.offline or st.storage_failed) tk.@"error" else tk.success);
        ui.text(c, "Sync & connection diagnostics", .{ .size = sys.scaleFont(14), .weight = .semibold, .truncate = .ellipsis });
        ui.spacer(c);
        const chip_label = if (st.storage_failed) "STORAGE ERROR" else if (st.offline) "DISCONNECTED" else if (st.is_preview) "PREVIEW" else if (st.syncing) "SYNCING" else "CONNECTED";
        const chip_tone: design.Tone = if (st.storage_failed or st.offline) .danger else if (st.syncing) .info else .success;
        design.statusChip(c, sys, chip_label, chip_tone);
        if (!compact and ui.button(c, "Back", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            action = .back_to_timeline;
        }
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    if (st.offline) {
        if (design.statusBanner(c, sys, .wifi_off, "Offline: Unable to reach homeserver. Cached rooms remain readable.", "Reconnect now", .danger)) {
            action = .retry;
        }
    } else if (st.storage_failed) {
        if (design.statusBanner(c, sys, .warning, "Local SQLite cache unavailable. Outgoing sends are paused.", "Retry now", .danger)) {
            action = .retry;
        }
    }

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 14 else 24).gap(16);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(720).gap(16);
    defer inner.end();

    // Sync progress card
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        ui.text(c, "Updating conversations", .{ .size = sys.scaleFont(14), .weight = .semibold });
        const progress_text = if (st.is_preview)
            c.print("Preview · {d} sample rooms", .{st.room_count})
        else if (st.ready and !st.syncing and !st.offline)
            c.print("100% · {d} rooms", .{st.room_count})
        else if (st.offline)
            c.print("Cache-only · {d} rooms", .{st.room_count})
        else
            c.print("Syncing · {d} rooms", .{st.room_count});
        ui.text(c, progress_text, .{ .size = 12, .color = tk.on_surface_variant });
        top.end();
        const prog: f32 = if (st.offline or st.storage_failed) 0.25 else if (st.syncing and !st.ready) 0.6 else 1.0;
        ui.progress(c, prog, .fill);
        ui.text(c, if (st.offline) "Previously synced rooms remain readable offline until connectivity returns." else "Catching up on recent messages and room updates from your homeserver.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    }

    // E2EE status card (live sessions)
    if (!st.is_preview) {
        const card = design.sectionCard(c, sys);
        defer card.end();
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        ui.text(c, "End-to-end encryption store", .{ .size = sys.scaleFont(14), .weight = .semibold });
        const crypto_chip: struct { []const u8, design.Tone } = switch (st.crypto_status) {
            .ready => .{ "READY", .success },
            .closed => .{ "INITIALIZING", .info },
            .locked => .{ "KEYRING LOCKED", .warning },
            .failed => .{ "STORE ERROR", .danger },
            .disabled => .{ "DISABLED", .neutral },
        };
        design.statusChip(c, sys, crypto_chip[0], crypto_chip[1]);
        top.end();
        const crypto_desc = switch (st.crypto_status) {
            .ready => "Per-device encryption keys are unlocked and syncing with your homeserver.",
            .closed => "Opening local encryption store on the next sync step.",
            .locked => "Unlock your OS keyring and retry to decrypt and send messages in encrypted rooms.",
            .failed => "Could not open the local crypto store. Existing keys remain untouched on disk.",
            .disabled => "Built without -Dcrypto=true. Encrypted rooms stay read-only.",
        };
        ui.text(c, crypto_desc, .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
        if (st.crypto_status == .locked or st.crypto_status == .failed) {
            if (ui.button(c, "Retry unlock", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                action = .retry;
            }
        }
    }

    // Earlier messages / reader failure warning
    if (st.reader_failed or st.loading_older) {
        const tc = design.toneColors(sys, .warning);
        const card = ui.div(c).row().wFull().p(14).gap(12).itemsCenter().rounded(sys.radius).bg(tc.bg).border(tc.border).borderW(1);
        design.icon(c, .warning, 16, tc.fg);
        const col = ui.div(c).column().grow().gap(2);
        ui.text(c, if (st.loading_older) "Loading earlier messages" else "Could not refresh timeline cache", .{ .size = 13, .weight = .semibold, .color = tc.fg });
        ui.text(c, if (st.loading_older) "Reading older events from local SQLite storage." else "Cached messages remain visible. Retry to reload.", .{ .size = 12, .color = tc.fg, .wrap = true });
        col.end();
        if (st.reader_failed and ui.button(c, "Retry now", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            action = .retry;
        }
        card.end();
    }

    // Queued outgoing messages summary
    {
        var queued_count: usize = 0;
        for (st.messages) |m| {
            if (m.delivery == .pending or m.delivery == .queued_offline or m.delivery == .failed) queued_count += 1;
        }
        const card = design.sectionCard(c, sys);
        defer card.end();
        const hdr = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        ui.text(c, c.print("Queued outgoing messages ({d})", .{queued_count}), .{ .size = sys.scaleFont(14), .weight = .semibold });
        if (queued_count > 0 and ui.button(c, "Retry all", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            action = .retry;
        }
        hdr.end();
        if (st.outbox_failure) |fail| {
            const detail = if (fail.retry_after_ms) |ms|
                c.print("Delivery paused ({s}) · server asked to wait {d}s", .{ @tagName(fail.kind), (ms + 999) / 1000 })
            else
                c.print("Delivery waiting ({s})", .{@tagName(fail.kind)});
            ui.text(c, detail, .{ .size = 12, .color = tk.warning, .wrap = true });
        }
        if (queued_count == 0) {
            ui.text(c, "No pending outgoing messages in the active room outbox.", .{ .size = 12, .color = tk.on_surface_variant });
        } else {
            for (st.messages) |m| {
                if (m.delivery != .pending and m.delivery != .queued_offline and m.delivery != .failed) continue;
                const item = ui.div(c).row().wFull().p(10).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                const col = ui.div(c).column().grow().gap(2);
                const room_lbl = st.room_title orelse "Active room";
                ui.text(c, c.print("{s} · {s}", .{ room_lbl, if (m.time.len > 0) sys.chat.clock.time(c, m) else "Outbox" }), .{ .size = 11, .color = tk.on_surface_variant });
                ui.text(c, m.body, .{ .size = 12, .truncate = .ellipsis });
                col.end();
                const tone: design.Tone = switch (m.delivery) {
                    .failed => .danger,
                    .queued_offline => .warning,
                    else => .info,
                };
                const badge_lbl = switch (m.delivery) {
                    .failed => "FAILED",
                    .queued_offline => "QUEUED",
                    else => "SENDING",
                };
                design.statusChip(c, sys, badge_lbl, tone);
                item.end();
            }
        }
    }

    return action;
}
