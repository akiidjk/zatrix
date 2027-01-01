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

/// A tab of the settings about the connection, the encryption keys and what waits to be sent. True to
/// try again.
pub fn view(c: *ui.Context, sys: design.System, st: Status) bool {
    const tk = sys.tokens;
    var retry = false;

    {
        const top = ui.div(c).row().wFull().itemsCenter().gap(12);
        defer top.end();
        const about = ui.div(c).column().grow().minW(0);
        ui.text(c, sys.t("Whether this device reaches your homeserver, can open its encryption keys and has sent your messages."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
        about.end();
        const chip_label = if (st.storage_failed) sys.t("Storage error") else if (st.offline) sys.t("Offline") else if (st.is_preview) sys.t("Preview") else if (st.syncing) sys.t("Syncing") else sys.t("Connected");
        const chip_tone: design.Tone = if (st.storage_failed or st.offline) .danger else if (st.syncing) .info else .success;
        design.statusChip(c, sys, chip_label, chip_tone);
    }

    if (st.offline) {
        if (design.statusBanner(c, sys, .wifi_off, sys.t("The homeserver cannot be reached. You can still read what is stored on this device."), sys.t("Reconnect now"), .danger)) retry = true;
    } else if (st.storage_failed) {
        if (design.statusBanner(c, sys, .warning, sys.t("The local storage cannot be opened, so nothing is sent."), sys.t("Retry now"), .danger)) retry = true;
    }

    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween().wrapRows(2);
        _ = sys.anchor(c, "Updating conversations");
        ui.text(c, sys.t("Updating conversations"), .{ .size = sys.size(.message), .weight = .semibold, .wrap = true });
        const progress_text = if (st.is_preview)
            sys.fmt(c, "Preview with {d} sample rooms", .{st.room_count})
        else if (st.ready and !st.syncing and !st.offline)
            sys.fmt(c, "100% · {d} rooms", .{st.room_count})
        else if (st.offline)
            sys.fmt(c, "Offline, {d} rooms stored", .{st.room_count})
        else
            sys.fmt(c, "Syncing {d} rooms", .{st.room_count});
        ui.text(c, progress_text, .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        top.end();
        const prog: f32 = if (st.offline or st.storage_failed) 0.25 else if (st.syncing and !st.ready) 0.6 else 1.0;
        ui.progress(c, prog, .fill);
        ui.text(c, if (st.offline) sys.t("You can read what is stored on this device until the connection is back.") else sys.t("Loading recent messages and changes from your homeserver."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    }

    if (!st.is_preview) {
        const card = design.sectionCard(c, sys);
        defer card.end();
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        _ = sys.anchor(c, "Encryption keys");
        ui.text(c, sys.t("Encryption keys"), .{ .size = sys.size(.message), .weight = .semibold });
        const crypto_chip: struct { []const u8, design.Tone } = switch (st.crypto_status) {
            .ready => .{ sys.t("Ready"), .success },
            .closed => .{ sys.t("Opening"), .info },
            .locked => .{ sys.t("Keyring locked"), .warning },
            .failed => .{ sys.t("Cannot be opened"), .danger },
            .disabled => .{ sys.t("Not in this build"), .neutral },
        };
        design.statusChip(c, sys, crypto_chip[0], crypto_chip[1]);
        top.end();
        const crypto_desc = switch (st.crypto_status) {
            .ready => sys.t("The keys of this device are open."),
            .closed => sys.t("The keys of this device are being opened."),
            .locked => sys.t("Unlock the system keyring and try again to read and write in encrypted rooms."),
            .failed => sys.t("The keys could not be opened. They are still on the disk, unchanged."),
            .disabled => sys.t("This build has no encryption, so encrypted rooms are read only."),
        };
        ui.text(c, crypto_desc, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
        if (st.crypto_status == .locked or st.crypto_status == .failed) {
            if (ui.button(c, sys.t("Retry unlock"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) {
                retry = true;
            }
        }
    }

    // Earlier messages / reader failure warning
    if (st.reader_failed or st.loading_older) {
        const tc = design.toneColors(sys, .warning);
        const card = ui.div(c).row().wFull().p(14).gap(12).itemsCenter().rounded(sys.radius).bg(tc.bg).border(tc.border).borderW(1);
        design.icon(c, .warning, 16, tc.fg);
        const col = ui.div(c).column().grow().gap(2);
        ui.text(c, if (st.loading_older) sys.t("Loading earlier messages") else sys.t("Could not refresh the messages"), .{ .size = sys.size(.body), .weight = .semibold, .color = tc.fg });
        ui.text(c, if (st.loading_older) sys.t("Reading older messages from this device.") else sys.t("The messages already loaded stay visible."), .{ .size = sys.size(.label), .color = tc.fg, .wrap = true });
        col.end();
        if (st.reader_failed and ui.button(c, sys.t("Retry now"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) {
            retry = true;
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
        _ = sys.anchor(c, "Messages waiting to be sent");
        ui.text(c, sys.fmt(c, "Messages waiting to be sent ({d})", .{queued_count}), .{ .size = sys.size(.message), .weight = .semibold });
        if (queued_count > 0 and ui.button(c, sys.t("Retry all"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) {
            retry = true;
        }
        hdr.end();
        if (st.outbox_failure) |fail| {
            const detail = if (fail.retry_after_ms) |ms|
                sys.fmt(c, "Paused: {s}. The server asked to wait {d} s.", .{ sys.tr(fail.kind.text()), (ms + 999) / 1000 })
            else
                sys.fmt(c, "Waiting: {s}.", .{sys.tr(fail.kind.text())});
            ui.text(c, detail, .{ .size = sys.size(.label), .color = tk.warning, .wrap = true });
        }
        if (queued_count == 0) {
            ui.text(c, sys.t("Everything in this room is sent."), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        } else {
            for (st.messages) |m| {
                if (m.delivery != .pending and m.delivery != .queued_offline and m.delivery != .failed) continue;
                const item = ui.div(c).row().wFull().p(10).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                const col = ui.div(c).column().grow().gap(2);
                const room_lbl = st.room_title orelse sys.t("Active room");
                ui.text(c, c.print("{s} · {s}", .{ room_lbl, if (m.time.len > 0) sys.chat.clock.time(c, m) else sys.t("Outbox") }), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
                ui.text(c, m.body, .{ .size = sys.size(.label), .truncate = .ellipsis });
                col.end();
                const tone: design.Tone = switch (m.delivery) {
                    .failed => .danger,
                    .queued_offline => .warning,
                    else => .info,
                };
                const badge_lbl = switch (m.delivery) {
                    .failed => sys.t("Failed"),
                    .queued_offline => sys.t("Waiting"),
                    else => sys.t("Sending"),
                };
                design.statusChip(c, sys, badge_lbl, tone);
                item.end();
            }
        }
    }

    return retry;
}
