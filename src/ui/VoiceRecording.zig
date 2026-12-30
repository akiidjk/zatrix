//! Records a voice message in the composer, and keeps each one with the room it is meant for until it
//! is sent or removed. Nobody can say the same thing twice, so it survives a look at another room.
const std = @import("std");
const i18n = @import("../i18n.zig");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Recorder = @import("../Recorder.zig");
const ImageCache = @import("ImageCache.zig");
const VoiceRecording = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Kept = struct { room: []u8, attachment: ImageCache.StagedAttachment, is_sent: bool = false };

// No test may open a microphone.
input: Recorder.Input = if (builtin.is_test) .tone else .system,
recorder: ?*Recorder = null,
/// Where the recording was started.
room: []u8 = "",
finishing: bool = false,
/// The user sent it while it ran, so it goes out as soon as it is done.
is_sent: bool = false,
/// The last frame showed that the microphone is on.
is_shown: bool = false,
kept: std.ArrayList(Kept) = .empty,
/// A call has the microphone.
is_blocked: bool = false,

pub fn deinit(self: *VoiceRecording) void {
    self.cancel();
    for (self.kept.items) |*kept| free(kept);
    self.kept.deinit(gpa);
    self.* = .{ .input = self.input };
}

pub fn free(kept: *Kept) void {
    gpa.free(kept.room);
    kept.attachment.deinit(gpa);
}

/// Starts or finishes a recording. `microphone` is the device of the settings, empty for the default. False if it cannot start.
pub fn toggle(self: *VoiceRecording, room: Text, microphone: Text) bool {
    if (self.recorder != null) {
        self.finish();
        return true;
    }
    if (self.is_blocked) return false;
    const copy = gpa.dupe(u8, room) catch return false;
    self.recorder = Recorder.start(self.input, microphone) catch {
        gpa.free(copy);
        return false;
    };
    self.room = copy;
    self.is_shown = true;
    return true;
}

/// Whether it records for this room, or just did.
pub fn isIn(self: *const VoiceRecording, room: Text) bool {
    return self.recorder != null and std.mem.eql(u8, self.room, room);
}

pub fn finish(self: *VoiceRecording) void {
    const recorder = self.recorder orelse return;
    // There is nothing to keep, and nobody knows how long the opening takes.
    if (recorder.state.load(.acquire) == .opening) return self.cancel();
    recorder.finish();
    self.finishing = true;
}

/// Finishes it, and `takeSent` gives it out. False if there is nothing yet.
pub fn send(self: *VoiceRecording) bool {
    self.finish();
    self.is_sent = self.recorder != null;
    return self.is_sent;
}

pub fn cancel(self: *VoiceRecording) void {
    const recorder = self.recorder orelse return;
    recorder.leave();
    self.recorder = null;
    self.finishing = false;
    self.is_sent = false;
    gpa.free(self.room);
    self.room = "";
}

/// Puts away what is not sent yet, for when `room` is open again. Takes the attachment.
pub fn keep(self: *VoiceRecording, room: Text, attachment: ImageCache.StagedAttachment, sent: bool) void {
    var kept: Kept = .{ .room = "", .attachment = attachment, .is_sent = sent };
    kept.room = gpa.dupe(u8, room) catch return kept.attachment.deinit(gpa);
    self.kept.append(gpa, kept) catch free(&kept);
}

/// One that the user sent, of any room. The caller frees it.
pub fn takeSent(self: *VoiceRecording) ?Kept {
    for (self.kept.items, 0..) |kept, index| if (kept.is_sent) return self.kept.orderedRemove(index);
    return null;
}

/// The newest one of the room.
pub fn takeKept(self: *VoiceRecording, room: Text) ?ImageCache.StagedAttachment {
    var index = self.kept.items.len;
    while (index > 0) {
        index -= 1;
        if (!std.mem.eql(u8, self.kept.items[index].room, room)) continue;
        const kept = self.kept.orderedRemove(index);
        gpa.free(kept.room);
        return kept.attachment;
    }
    return null;
}

/// Once a frame. Keeps a recording that is done. Returns what to tell the user in its room.
pub fn poll(self: *VoiceRecording, c: *ui.Context, room: ?Text) ?Text {
    // It must not listen behind another page.
    if (!self.is_shown) self.finish();
    self.is_shown = false;
    const recorder = self.recorder orelse return null;
    const state = recorder.state.load(.acquire);
    if (state == .opening or state == .recording) {
        c.frameIn(0.05);
        return null;
    }
    c.changed = true;
    const is_here = self.isIn(room orelse "");
    defer self.cancel();
    const text: ?Text = switch (state) {
        .opening, .recording => unreachable,
        .done => done: {
            const voice = recorder.takeVoice();
            // One that ended by itself may lack what the user meant to say, so it is not sent.
            self.keep(self.room, staged(voice) catch break :done i18n.mark("Out of memory, so the recording is lost."), self.is_sent and !voice.is_cut);
            break :done if (!voice.is_cut)
                null
            else if (voice.duration_ms >= Recorder.max_minutes * 60 * 1000) limit: {
                comptime std.debug.assert(Recorder.max_minutes == 30);
                break :limit i18n.mark("A voice message can last 30 minutes. The recording stopped there.");
            } else i18n.mark("The microphone stopped. This is what was recorded until then.");
        },
        .no_microphone => i18n.mark("No microphone could be opened. Check that one is connected and that Zatrix may use it."),
        .silence => i18n.mark("The microphone gave only silence. Check that it is not muted and that Zatrix may use it."),
        .too_short => i18n.mark("The recording was too short."),
        .failed => i18n.mark("The recording failed."),
    };
    return if (is_here) text else null;
}

fn staged(voice: Recorder.Voice) !ImageCache.StagedAttachment {
    errdefer @import("../session.zig").zeroing_gpa.free(voice.bytes);
    // The name that clients show which do not know voice messages.
    const path = try gpa.dupe(u8, "Voice message.ogg");
    errdefer gpa.free(path);
    return .{
        .path = path,
        .filename = try gpa.dupe(u8, path),
        .bytes = voice.bytes,
        .size = voice.bytes.len,
        .msgtype = .audio,
        .content_type = "audio/ogg",
        .voice = .{ .duration_ms = voice.duration_ms, .waveform = voice.waveform },
    };
}

/// The button that starts and finishes. True if it was clicked.
pub fn button(self: *const VoiceRecording, c: *ui.Context, sys: design.System, room: Text) bool {
    const is_on = self.isIn(room);
    return design.iconButton(c, "cmp-voice", if (is_on) .stop else .microphone, is_on, sys, if (is_on) sys.t("Finish recording") else sys.t("Record a voice message"));
}

/// Shows the recording that runs in this room, if there is one.
pub fn bar(self: *VoiceRecording, c: *ui.Context, sys: design.System, room: Text) void {
    if (!self.isIn(room)) return;
    const recorder = self.recorder.?;
    self.is_shown = true;
    const tk = sys.tokens;
    ui.key(c, "voice-recording");
    const row = ui.div(c).row().wFull().px(10).py(6).itemsCenter().gap(8).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
    defer row.end();
    const is_open = recorder.state.load(.acquire) != .opening;
    ui.div(c).size(8, 8).rounded(4).bg(if (is_open) tk.@"error" else tk.outline_variant).end();
    if (!is_open) {
        ui.text(c, sys.t("Opening the microphone…"), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.spacer(c);
    } else {
        const seconds = recorder.elapsedMs() / 1000;
        ui.text(c, if (self.finishing) sys.t("Finishing…") else sys.t("Recording"), .{ .size = sys.size(.label), .weight = .semibold });
        ui.text(c, c.print("{d:0>2}:{d:0>2}", .{ seconds / 60, seconds % 60 }), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        // Takes all that is left, so that the button stays where it is.
        const slot = ui.div(c).row().wFull().minW(16).itemsCenter();
        const track = ui.div(c).row().wFull().maxW(96).h(6).rounded(3).bg(tk.surface_high).clip();
        const width = if (c.rects.get(track.id())) |rect| rect.w else 0;
        // Speech is far from the loudest sound there is.
        ui.div(c).absolute().size(width * @sqrt(recorder.level.load(.acquire)), 6).rounded(3).bg(sys.theme.accent).end();
        track.end();
        slot.end();
    }
    if (ui.button(c, sys.t("Cancel recording"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
        self.cancel();
        c.changed = true;
    }
}
