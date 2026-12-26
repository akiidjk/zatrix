# Desktop design

Zatrix opens in Mono, a dark grayscale theme. Black frames the line artwork, charcoal separates fields from the page, and white marks the primary action. Below 780 points the artwork drops out to keep the form usable.

## Presets and components

Open **UI components** in the window header or run `zig build run -- --components`. Choose Mono, Paper or Cobalt to preview the whole app. Back returns to the previous screen. Theme choices are kept in `settings.json`. The catalog uses local examples and never sends Matrix requests.

Add a preset to `presets` in [design.zig](../src/design.zig). Each entry supplies a NanoUI palette, spacing, heading and control sizes, and a swatch radius. NanoUI owns the shape of its standard controls. Keep shared components in the same module and demo data in [Gallery.zig](../src/Gallery.zig). Use text or shape as a second cue for status. Keep focus, hover and disabled states legible in every preset. [Palette.zig](../src/Palette.zig) has the seven colors that users can change and the text form in which themes are saved and shared. `System.paint` derives the other colors from them.

## Workspace

Use a Spaces rail, resizable conversation list with a compact bottom-left user dock, and left-aligned timeline. Open details, members, media and threads in an optional side panel. Collapse secondary panels on narrow windows. Keep Home useful without Spaces. Group favorites, direct messages and rooms; filter direct messages from the rail. Distinguish unread activity from mentions without relying on color alone.

The bell of the rail opens the notifications view: rooms with mentions, other unread rooms, then invites. It shows names and counts, never message text. The rail holds places to go to, not diagnostics: the connection page is reached from the settings, the command palette and, while something is wrong, the foot of the room list.

Mark encrypted rooms with a yellow lock (`design.lock`, token `lock`) and no word, and leave out the mark where there is no encryption (individual media items inside a room do not repeat the lock). The lock carries the label "Encrypted" for screen readers. In a row that is one button, use `design.describeEncrypted` on the row instead. Keep text that explains or warns.

A notice about an action belongs to the room or screen of that action and shows nowhere else. Success goes by itself after five seconds. A failure stays until it was shown and its place is left, or another notice replaces it. An unread failure holds back notices of its own place only. Room notices show above the composer. Raise none for an error that shows beside what failed.

Group adjacent messages by author. Preserve the reading anchor when history or media arrives. Show unread boundaries, pending sends, retry and jump to latest. Offer compact density and optional bubbles later. Keep drafts per room. Start with reliable multiline text, then add mentions, commands, Markdown, code, emoji, stickers, replies, editing, paste, drop and upload progress.

## Input and accessibility

Use Ctrl+K for quick switching, Ctrl+Shift+P for commands, Ctrl+F for search and Ctrl+, for preferences. Adapt to Command on macOS. Escape dismisses the active layer and restores focus. Arrow Up edits the previous message only in an empty composer outside IME composition. Keep send shortcuts configurable.

Support system, light, dark and high contrast themes, adjustable type, HiDPI, reduced motion, keyboard navigation, screen readers and RTL. Use English source strings and Italian as the first translation. Default notifications to a generic alert. Offer sender and room or full content only by choice.
