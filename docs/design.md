# Desktop design

Zatrix opens in Mono, a dark grayscale theme. Black frames the line artwork, charcoal separates fields from the page, and white marks the primary action. Below 780 points the artwork drops out to keep the form usable.

## Presets and components

Run `zig build run -- --components` to open the component catalog. Choose Mono, Paper or Cobalt to preview the whole app. Back returns to the previous screen. Theme choices are kept in `settings.json`. The catalog uses local examples and never sends Matrix requests.

Add a preset to `presets` in [design.zig](../src/design.zig). Each entry supplies a NanoUI palette, spacing, heading and control sizes, and a swatch radius. NanoUI owns the shape of its standard controls. Give a text the size of its role with `sys.size(.label)`, never a number, so that it follows the text size of the user. The roles are in `design.TextRole`. Only signs in a box of a fixed size, like the initial of an avatar or an emoji to choose, have a size of their own. Keep shared components in the same module and demo data in [Gallery.zig](../src/Gallery.zig). Use text or shape as a second cue for status. Keep focus, hover and disabled states legible in every preset. [Palette.zig](../src/Palette.zig) has the seven colors that users can change and the text form in which themes are saved and shared. `System.paint` derives the other colors from them.

## Workspace

Use a Spaces rail, resizable conversation list with a compact bottom-left user dock, and left-aligned timeline. Open details, members, media and threads in an optional side panel. It is beside the conversation while that keeps `space.conversation_min`, else over a part of it below the header of the room, and below 780 px a page of its own with **Back**. A picture is never wider than its column. Keep Home useful without Spaces. Group favorites, direct messages, rooms and the sections that the user makes; filter direct messages from the rail, and the whole list with the pills above it, which a button folds away. A second click on a pill shows all rooms again. A bar at the start of its row marks the open room, and goes while another page is open beside the list. Distinguish unread activity from mentions without relying on color alone.

The bell of the rail opens the notifications view: rooms with mentions, other unread rooms, then invites. It shows names and counts, never message text. The rail holds places to go to, not diagnostics: the connection is a tab of the settings, which the command palette and, while something is wrong, the foot of the room list open directly.

A Space on the rail opens the room that was last open in it. If there is none, the open room stays if it is in the Space, and otherwise the page of the Space opens. A Space at Home does the same. **Details** in its right-click menu and its name above the room list open that page too. Its banner has the buttons for invites and settings beside the numbers. A Space that the user is invited to is on the rail with a red `!`, and opens a page that says who invites and what it is, with **Decline** and **Accept**.

Use a page of its own for what the user reads or works in: the timeline, search, notifications, media, a Space. Use a [dialog](../src/ui/Dialog.zig) for what the user does and leaves again: the settings, the settings of a room or Space with its members and invites, a new message, a new room or Space, joining by address, adding rooms to a Space. A dialog keeps the page behind it as it is. It has a title, a close button, content that scrolls, and buttons at the bottom right with the main one last. `compact` is for short forms, `medium` for lists, `wide` for both kinds of settings. Below 780 px it takes nearly the whole width. Escape, the close button and a click beside it close it; while a request runs, the click does not. Show what is wrong with a field under it, and why a request failed above the form, whose text stays. If that comes after the dialog was closed, it opens again.

Escape closes the innermost thing first: a menu, a form inside a dialog, the dialog, a card or panel of the room, then the page. Tab stays inside a dialog, and closing it returns the focus.

Each **+** has one purpose. The one on the rail creates a Space. The one beside **Rooms** opens a menu about rooms: a new one, joining by address and the public rooms, or in a Space what its power levels allow there. Where the rail or the room list is not in view, as on Home and below 780 px, one menu also has direct messages and Spaces. Offer only what works. A joined room or Space opens with a click anywhere on its row, so it has no button for that, and what else can be done with it is in its right-click menu. Rows of the room list also have a bell and three dots while they are pointed at, focused or open, for the same menu; **Join** and **Request to join** are for the others.

A room with a picture shows it instead of its letter or its `#`, never instead of the lock. Mark encrypted rooms with a yellow lock (`design.lock`, token `lock`) and no word, and leave out the mark where there is no encryption (individual media items inside a room do not repeat the lock). The lock carries the label "Encrypted" for screen readers. In a row that is one button, use `design.describeEncrypted` on the row instead. Keep text that explains or warns.

A notice about an action belongs to the room or screen of that action and shows nowhere else. Success goes by itself after five seconds. A failure stays until it was shown and its place is left, or another notice replaces it. An unread failure holds back notices of its own place only. Room notices show above the composer. Raise none for an error that shows beside what failed.

Name people by their display name in the conversation. Add the Matrix ID where two members share a name or a name looks like an ID (`design.personName`), and use the ID alone where a wrong person would matter, as in the question before a deletion. A message that mentions the user has a bar beside it and a tint. Dates read as people say them, with today and yesterday by name.

Group adjacent messages by author. Preserve the reading anchor when history or media arrives. Show unread boundaries, pending sends, retry and jump to latest. A message that was not sent says so under its text, with what can be done. Offer compact density and optional bubbles later. Keep drafts per room. Start with reliable multiline text, then add mentions, commands, Markdown, code, emoji, stickers, replies, editing, paste, drop and upload progress.

## Input and accessibility

Use Ctrl+K for quick switching, Ctrl+Shift+P for commands, Ctrl+F to find in the open conversation or search elsewhere, and Ctrl+, for preferences. Adapt to Command on macOS. Escape dismisses the active layer and restores focus. Arrow Up edits the previous message only in an empty composer outside IME composition. Keep send shortcuts configurable.

What can be clicked is at least `space.target_min` (24 px) high, except links within a text. Ask before a button changes many settings at once, and say which.

Support system, light, dark and high contrast themes, adjustable type, HiDPI, reduced motion, keyboard navigation, screen readers and RTL. Use English source strings and Italian as the first translation. Default notifications to a generic alert. Offer sender and room or full content only by choice.
