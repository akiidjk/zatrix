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

/// The screen about the connection, the encryption keys and what waits to be sent.
pub fn view(c: *ui.Context, sys: design.System, st: Status) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    {
        const hdr = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (compact and design.iconButton(c, "diag-back", .chevron_left, false, sys, "Back")) {
            action = .back_to_timeline;
        }
        design.icon(c, if (st.offline or st.storage_failed) .cloud_off else .check_circle, 16, if (st.offline or st.storage_failed) tk.@"error" else tk.success);
        ui.text(c, "Connection", .{ .size = sys.scaleFont(14), .weight = .semibold, .truncate = .ellipsis });
        ui.spacer(c);
        const chip_label = if (st.storage_failed) "Storage error" else if (st.offline) "Offline" else if (st.is_preview) "Preview" else if (st.syncing) "Syncing" else "Connected";
        const chip_tone: design.Tone = if (st.storage_failed or st.offline) .danger else if (st.syncing) .info else .success;
        design.statusChip(c, sys, chip_label, chip_tone);
        if (!compact and ui.button(c, "Back", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            action = .back_to_timeline;
        }
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    if (st.offline) {
        if (design.statusBanner(c, sys, .wifi_off, "The homeserver cannot be reached. You can still read what is stored on this device.", "Reconnect now", .danger)) {
            action = .retry;
        }
    } else if (st.storage_failed) {
        if (design.statusBanner(c, sys, .warning, "The local storage cannot be opened, so nothing is sent.", "Retry now", .danger)) {
            action = .retry;
        }
    }

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 14 else 24).gap(16);
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(720).gap(16);
    defer inner.end();
    ui.text(c, "Whether this device reaches your homeserver, can open its encryption keys and has sent your messages.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });

    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        ui.text(c, "Updating conversations", .{ .size = sys.scaleFont(14), .weight = .semibold });
        const progress_text = if (st.is_preview)
            c.print("Preview with {d} sample rooms", .{st.room_count})
        else if (st.ready and !st.syncing and !st.offline)
            c.print("100% · {d} rooms", .{st.room_count})
        else if (st.offline)
            c.print("Offline, {d} rooms stored", .{st.room_count})
        else
            c.print("Syncing {d} rooms", .{st.room_count});
        ui.text(c, progress_text, .{ .size = 12, .color = tk.on_surface_variant });
        top.end();
        const prog: f32 = if (st.offline or st.storage_failed) 0.25 else if (st.syncing and !st.ready) 0.6 else 1.0;
        ui.progress(c, prog, .fill);
        ui.text(c, if (st.offline) "You can read what is stored on this device until the connection is back." else "Loading recent messages and changes from your homeserver.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    }

    if (!st.is_preview) {
        const card = design.sectionCard(c, sys);
        defer card.end();
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        ui.text(c, "Encryption keys", .{ .size = sys.scaleFont(14), .weight = .semibold });
        const crypto_chip: struct { []const u8, design.Tone } = switch (st.crypto_status) {
            .ready => .{ "Ready", .success },
            .closed => .{ "Opening", .info },
            .locked => .{ "Keyring locked", .warning },
            .failed => .{ "Cannot be opened", .danger },
            .disabled => .{ "Not in this build", .neutral },
        };
        design.statusChip(c, sys, crypto_chip[0], crypto_chip[1]);
        top.end();
        const crypto_desc = switch (st.crypto_status) {
            .ready => "The keys of this device are open.",
            .closed => "The keys of this device are being opened.",
            .locked => "Unlock the system keyring and try again to read and write in encrypted rooms.",
            .failed => "The keys could not be opened. They are still on the disk, unchanged.",
            .disabled => "This build has no encryption, so encrypted rooms are read only.",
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
        ui.text(c, if (st.loading_older) "Loading earlier messages" else "Could not refresh the messages", .{ .size = 13, .weight = .semibold, .color = tc.fg });
        ui.text(c, if (st.loading_older) "Reading older messages from this device." else "The messages already loaded stay visible.", .{ .size = 12, .color = tc.fg, .wrap = true });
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
        ui.text(c, c.print("Messages waiting to be sent ({d})", .{queued_count}), .{ .size = sys.scaleFont(14), .weight = .semibold });
        if (queued_count > 0 and ui.button(c, "Retry all", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
            action = .retry;
        }
        hdr.end();
        if (st.outbox_failure) |fail| {
            const detail = if (fail.retry_after_ms) |ms|
                c.print("Paused: {s}. The server asked to wait {d} s.", .{ fail.kind.text(), (ms + 999) / 1000 })
            else
                c.print("Waiting: {s}.", .{fail.kind.text()});
            ui.text(c, detail, .{ .size = 12, .color = tk.warning, .wrap = true });
        }
        if (queued_count == 0) {
            ui.text(c, "Everything in this room is sent.", .{ .size = 12, .color = tk.on_surface_variant });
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
                    .failed => "Failed",
                    .queued_offline => "Waiting",
                    else => "Sending",
                };
                design.statusChip(c, sys, badge_lbl, tone);
                item.end();
            }
        }
    }

    return action;
}
