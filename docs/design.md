# Desktop design

Zatrix opens in Mono, a dark grayscale theme. Black frames the line artwork, charcoal separates fields from the page, and white marks the primary action. Below 780 points the artwork drops out to keep the form usable.

## Presets and components

Open **UI components** in the window header or run `zig build run -- --components`. Choose Mono, Paper or Cobalt to preview the whole app. Back returns to the previous screen. Theme choices are kept in `settings.json`. The catalog uses local examples and never sends Matrix requests.

Add a preset to `presets` in [design.zig](../src/design.zig). Each entry supplies a NanoUI palette, spacing, heading and control sizes, and a swatch radius. NanoUI owns the shape of its standard controls. Keep shared components in the same module and demo data in [Gallery.zig](../src/Gallery.zig). Use text or shape as a second cue for status. Keep focus, hover and disabled states legible in every preset. [Palette.zig](../src/Palette.zig) has the seven colors that users can change and the text form in which themes are saved and shared. `System.paint` derives the other colors from them.

## Workspace

Use a Spaces rail, resizable conversation list and left-aligned timeline. Open details, members, media and threads in an optional side panel. Collapse secondary panels on narrow windows. Keep Home useful without Spaces. Filter by favorites, direct messages, unread, mentions, invites and muted rooms. Distinguish unread activity from mentions without relying on color alone.

Group adjacent messages by author. Preserve the reading anchor when history or media arrives. Show unread boundaries, pending sends, retry and jump to latest. Offer compact density and optional bubbles later. Keep drafts per room. Start with reliable multiline text, then add mentions, commands, Markdown, code, emoji, stickers, replies, editing, paste, drop and upload progress.

## Input and accessibility

Use Ctrl+K for quick switching, Ctrl+Shift+P for commands, Ctrl+F for search and Ctrl+, for preferences. Adapt to Command on macOS. Escape dismisses the active layer and restores focus. Arrow Up edits the previous message only in an empty composer outside IME composition. Keep send shortcuts configurable.

Support system, light, dark and high contrast themes, adjustable type, HiDPI, reduced motion, keyboard navigation, screen readers and RTL. Use English source strings and Italian as the first translation. Default notifications to a generic alert. Offer sender and room or full content only by choice.
