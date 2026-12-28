//! The dictionaries of Windows 8 and later, through the COM interfaces of `spellcheck.h`. Only for the
//! UI thread, where NanoUI has started COM. The words that the user adds are those of the system.
const std = @import("std");
const spellcheck = @import("spellcheck.zig");
const SpellChecker = spellcheck.SpellChecker;
const Text = []const u8;

const Result = i32;
const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const Wide = [*:0]const u16;
const Object = extern struct { methods: [*]const *const anyopaque };

extern "ole32" fn CoCreateInstance(class: *const Guid, outer: ?*Object, context: u32, interface: *const Guid, out: *?*Object) callconv(.winapi) Result;
extern "ole32" fn CoTaskMemFree(memory: ?*anyopaque) callconv(.winapi) void;

const factory_class: Guid = .{ .a = 0x7ab36653, .b = 0x1796, .c = 0x484b, .d = .{ 0xbd, 0xfa, 0xe7, 0x4f, 0x1d, 0xb7, 0xc1, 0xdc } };
const factory_interface: Guid = .{ .a = 0x8e018a9d, .b = 0x2415, .c = 0x4677, .d = .{ 0xbf, 0x08, 0x79, 0x4e, 0xa6, 0x1f, 0x94, 0xbb } };

/// The places of the methods in the tables of their interfaces.
const place = struct {
    const release = 2;
    // ISpellCheckerFactory
    const is_supported = 4;
    const create_spell_checker = 5;
    // ISpellChecker
    const check = 4;
    const suggest = 5;
    const add = 6;
    const ignore = 7;
    // ISpellingError
    const corrective_action = 5;
    // IEnumSpellingError and IEnumString
    const next = 3;
};

fn call(object: *Object, comptime index: usize, args: anytype) Result {
    const types = @typeInfo(@TypeOf(args)).@"struct".field_types;
    const Method = switch (types.len) {
        1 => fn (*Object, types[0]) callconv(.winapi) Result,
        2 => fn (*Object, types[0], types[1]) callconv(.winapi) Result,
        3 => fn (*Object, types[0], types[1], types[2]) callconv(.winapi) Result,
        else => comptime unreachable,
    };
    const method: *const Method = @ptrCast(@alignCast(object.methods[index]));
    return @call(.auto, method, .{object} ++ args);
}

fn release(object: *Object) void {
    const method: *const fn (*Object) callconv(.winapi) u32 = @ptrCast(@alignCast(object.methods[place.release]));
    _ = method(object);
}

const vtable: SpellChecker.VTable = .{ .check = check, .suggest = suggest, .add = add, .ignore = ignore, .deinit = close };

pub fn open(language: spellcheck.Language) SpellChecker {
    var made: ?*Object = null;
    const in_process = 1;
    if (CoCreateInstance(&factory_class, null, in_process, &factory_interface, &made) < 0) return .unavailable;
    const factory = made orelse return .unavailable;
    defer release(factory);
    var buffer: spellcheck.Language.Buffer = undefined;
    for (language.candidates(&buffer, '-')) |tag| {
        var name: Word = undefined;
        const wide = widen(tag, &name) orelse continue;
        var is_supported: i32 = 0;
        if (call(factory, place.is_supported, .{ wide, @as(*i32, &is_supported) }) < 0 or is_supported == 0) continue;
        var checker: ?*Object = null;
        if (call(factory, place.create_spell_checker, .{ wide, @as(*?*Object, &checker) }) < 0) continue;
        return .{ .ctx = checker orelse continue, .vtable = &vtable };
    }
    return .unavailable;
}

const Word = [spellcheck.max_word + 1]u16;

/// With a zero at the end. Null if it is too long or no UTF-8.
fn widen(text: Text, out: *Word) ?Wide {
    // UTF-16 has at most as many units as UTF-8 has bytes.
    if (text.len >= out.len) return null;
    const len = std.unicode.utf8ToUtf16Le(out, text) catch return null;
    out[len] = 0;
    return out[0..len :0];
}

fn of(ctx: *anyopaque) *Object {
    return @ptrCast(@alignCast(ctx));
}

fn check(ctx: *anyopaque, word: Text) bool {
    var buffer: Word = undefined;
    const wide = widen(word, &buffer) orelse return true;
    var errors: ?*Object = null;
    if (call(of(ctx), place.check, .{ wide, @as(*?*Object, &errors) }) < 0) return true;
    const list = errors orelse return true;
    defer release(list);
    var wrong: ?*Object = null;
    // Not an error and no object after the last one.
    if (call(list, place.next, .{@as(*?*Object, &wrong)}) < 0) return true;
    const found = wrong orelse return true;
    defer release(found);
    // Zero if there is nothing to correct.
    var action: u32 = 1;
    return call(found, place.corrective_action, .{@as(*u32, &action)}) >= 0 and action == 0;
}

fn suggest(ctx: *anyopaque, a: std.mem.Allocator, word: Text, max: usize) error{OutOfMemory}![]const Text {
    var buffer: Word = undefined;
    const wide = widen(word, &buffer) orelse return &.{};
    var guesses: ?*Object = null;
    if (call(of(ctx), place.suggest, .{ wide, @as(*?*Object, &guesses) }) < 0) return &.{};
    const list = guesses orelse return &.{};
    defer release(list);
    var out: std.ArrayList(Text) = .empty;
    while (out.items.len < max) {
        var guess: ?[*:0]u16 = null;
        const fetched: ?*u32 = null;
        if (call(list, place.next, .{ @as(u32, 1), @as(*?[*:0]u16, &guess), fetched }) != 0) break;
        const text = guess orelse break;
        defer CoTaskMemFree(text);
        try out.append(a, std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(text)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        });
    }
    return out.items;
}

fn add(ctx: *anyopaque, word: Text) error{Failed}!void {
    var buffer: Word = undefined;
    const wide = widen(word, &buffer) orelse return error.Failed;
    if (call(of(ctx), place.add, .{wide}) < 0) return error.Failed;
}

fn ignore(ctx: *anyopaque, word: Text) void {
    var buffer: Word = undefined;
    _ = call(of(ctx), place.ignore, .{widen(word, &buffer) orelse return});
}

fn close(ctx: *anyopaque) void {
    release(of(ctx));
}
