//! QR codes on a desktop: draws one, and takes the one of another device as text or from a file,
//! as Zatrix uses no camera. What is in a code is a secret until its flow is over.
const std = @import("std");
const i18n = @import("../i18n.zig");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const QrView = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Code = Inbox.Crypto.QrCode;
const base64 = std.base64.standard;
/// Modules of light border, without which a camera does not find the code.
const quiet = 4;
const max_side = 264;
/// The largest code there is holds 2953 bytes. As text it is a third longer.
const max_text = 4096;

text: ui.TextBuffer = .{},
problem: ?Text = null,
/// Tests set the path that the file dialog would give.
dialog_path: ?Text = null,

pub fn wipe(bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    gpa.free(bytes);
}

pub fn clear(self: *QrView) void {
    std.crypto.secureZero(u8, self.text.buf.allocatedSlice());
    self.text.clear();
    self.problem = null;
}

pub fn deinit(self: *QrView) void {
    self.clear();
    self.text.deinit();
    self.* = .{};
}

/// Dark on white in every theme, as cameras need it, with its text to copy.
pub fn draw(c: *ui.Context, sys: design.System, code: *const Code) void {
    ui.key(c, "qr-code");
    const box = ui.div(c).column().wFull().gap(8).itemsCenter();
    defer box.end();
    const modules: f32 = @floatFromInt(code.width + 2 * quiet);
    // Whole pixels for each module. Otherwise light lines show between the rows.
    const module = @max(2, @floor(max_side / modules * c.scale) / c.scale);
    const side = module * modules;
    {
        const frame = ui.div(c).w(side).h(side);
        defer frame.end();
        ui.access.describe(c, frame.index, .{ .role = .image, .label = sys.t("QR code") });
        const at: ui.Rect = c.rects.get(c.peekId(null)) orelse .{ .x = 0, .y = 0, .w = side, .h = side };
        const dx = @round(at.x * c.scale) / c.scale - at.x;
        const dy = @round(at.y * c.scale) / c.scale - at.y;
        const cv = ui.canvas(c, .{ .width = .{ .px = side }, .height = .{ .px = side } });
        cv.rect(.{ .x = dx, .y = dy, .w = side, .h = side }, .white, 0);
        for (0..code.width) |y| {
            var x: usize = 0;
            while (x < code.width) {
                const from = x;
                while (x < code.width and code.isDark(x, y)) x += 1;
                if (x == from) {
                    x += 1;
                    continue;
                }
                cv.rect(.{
                    .x = dx + module * @as(f32, @floatFromInt(from + quiet)),
                    .y = dy + module * @as(f32, @floatFromInt(y + quiet)),
                    .w = module * @as(f32, @floatFromInt(x - from)),
                    .h = module,
                }, .black, 0);
            }
        }
    }
    if (ui.button(c, sys.t("Copy as text"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) {
        var buf: [max_text]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        if (base64.Encoder.calcSize(code.payload.len) <= buf.len) c.clipboard.write(c.clipboard.ctx, base64.Encoder.encode(&buf, code.payload));
    }
    ui.text(c, sys.t("For a device without a camera. Whoever has the text can use it like the code, so keep it between your devices."), .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant, .wrap = true });
}

/// What another device shows. The payload is owned by the caller: see `wipe`.
pub fn view(self: *QrView, c: *ui.Context, sys: design.System, io: std.Io, is_busy: bool) ?[]u8 {
    // Growing while the user types or pastes would leave copies in freed memory.
    self.text.buf.ensureTotalCapacityPrecise(gpa, max_text) catch return null;
    self.text.secret = true;
    ui.key(c, "qr-entry");
    const group = ui.div(c).column().wFull().gap(8);
    defer group.end();
    ui.text(c, sys.t("Zatrix has no camera. Take the text of the code from the other device itself, or a file with it. Never use a code that somebody sent you."), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
    const entered = sys.field(c, &self.text, sys.t("Code as text"), sys.t("Text from the other device"), true);
    if (self.problem) |words| ui.text(c, sys.tr(words), .{ .size = sys.size(.label), .color = sys.tokens.@"error", .wrap = true });
    const row = ui.div(c).row().gap(6).wrapRows(6);
    defer row.end();
    const has_text = self.text.text().len > 0;
    const clicked = ui.button(c, sys.t("Use code"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true, .disabled = is_busy or !has_text }).clicked;
    const picked = ui.button(c, sys.t("Choose file…"), .{ .variant = .secondary, .size = sys.size(.body), .focusable = true, .disabled = is_busy }).clicked;
    if (is_busy) return null;
    if ((clicked or entered) and has_text) {
        const payload = payloadOf(self.text.text());
        self.clear();
        if (payload == null) self.problem = i18n.mark("This is not the text of a QR code.");
        c.changed = true;
        return payload;
    }
    if (picked) {
        c.changed = true;
        return self.pick(sys, io);
    }
    return null;
}

fn pick(self: *QrView, sys: design.System, io: std.Io) ?[]u8 {
    self.problem = null;
    const path = if (self.dialog_path) |path| gpa.dupe(u8, path) catch return null else blk: {
        const paths = nanoui.dialog.open(gpa, .{ .title = sys.t("Open a code"), .files = true, .multiple = false }) catch {
            self.problem = i18n.mark("The dialog to open files is not available on this system.");
            return null;
        } orelse return null;
        defer nanoui.dialog.freePaths(gpa, paths);
        break :blk if (paths.len > 0) gpa.dupe(u8, paths[0]) catch return null else return null;
    };
    defer gpa.free(path);
    var buf: [max_text + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const bytes: Text = std.Io.Dir.cwd().readFile(io, path, &buf) catch "";
    const payload = if (bytes.len <= max_text) payloadOf(bytes) else null;
    if (payload == null) self.problem = i18n.mark("The file has no code. Zatrix cannot read pictures of codes.");
    return payload;
}

/// The raw bytes of a code, or those in Base64. Null if they are not of Matrix.
fn payloadOf(given: Text) ?[]u8 {
    const magic = "MATRIX";
    if (std.mem.startsWith(u8, given, magic)) return gpa.dupe(u8, given) catch null;
    const text = std.mem.trimEnd(u8, std.mem.trim(u8, given, " \t\r\n"), "=");
    const codec = std.base64.standard_no_pad.Decoder;
    const size = codec.calcSizeForSlice(text) catch return null;
    const out = gpa.alloc(u8, size) catch return null;
    if (codec.decode(out, text)) |_| {
        if (std.mem.startsWith(u8, out, magic)) return out;
    } else |_| {}
    wipe(out);
    return null;
}

test "a code is read as raw bytes or as Base64, and nothing else is one" {
    const payload = "MATRIX\x02\x00\xff synthetic";
    var buf: [64]u8 = undefined;
    for ([_]Text{ payload, base64.Encoder.encode(&buf, payload), "  TUFUUklYAgD/IHN5bnRoZXRpYw\n" }) |text| {
        const got = payloadOf(text).?;
        defer wipe(got);
        try std.testing.expectEqualStrings(payload, got);
    }
    for ([_]Text{ "", "hello", "aGVsbG8=", "TUFUUklY!", "https://matrix.to/#/@alice:matrix.test" }) |text| try std.testing.expectEqual(null, payloadOf(text));
}
