# Connecting the call rooms

The call rooms (`src/**/Rtc*.zig`) are complete with their tests, but the app does not open them yet. This is the list to connect them, once the SDK has `matrix.rtc` and the direct calls are merged. Delete this file afterwards.

All hooks are in `src/calls/RtcIntegration.zig`, below `Rtc`. `now` is the wall clock in milliseconds.

## 1. The contracts

In `src/calls/RtcContracts.zig`, replace the bodies of these declarations. Nothing else in `Rtc*.zig` changes.

```zig
pub const openid = matrix.openid;
pub const rtc = matrix.rtc;
pub const delayed_events = matrix.delayed_events;
pub const FrameSlot = @import("FrameMailbox.zig").Slot;
pub const FrameLease = MediaEngine.FrameLease;
pub const MediaEngine = @import("MediaEngine.zig");
```

Keep `RtcSummary`, `Wiping`, `freeSecret`, `names`, `sticky`, `VideoTile.draw` and `FakeSfuEngine`. `sticky` stays because `matrix.send.sendEvent` needs a `SyncClient`. Then run `zig build test-rtc`.

## 2. Hooks

| File | Where | Hook |
|---|---|---|
| `Create.zig` | `Kind` | Add `call`. Every `kind == .room` for the access, the parent and `link_child` holds for it too. Without `link_child` the Space does not list the room. |
| `Create.zig` | request | `.create_room = .{ .options = try Rtc.createRequest(a, .{ .name = name, .topic = topic, .access = self.access, .space_id = if (space) \|s\| s.id else null, .user_id = me }), .encrypted = false }` |
| `Create.zig` | form | No switch for encryption. Say that the call is not end-to-end encrypted. |
| `Inbox.zig` | `Room` | `rtc: ?Rtc.RtcSummary = null,`, null for any other room |
| `Inbox.zig` | room type | `Rtc.isCallRoom(string(content, "type"))`, next to `isSpace` |
| `Inbox.zig` | state, timeline and active sticky events | `_ = try Rtc.ingestEvent(&roster, event, now);`, then `roster.known = true;` once the state is read |
| `Inbox.zig` | summary | `room.rtc = roster.summary();`, and again after `roster.expire(now)` at `roster.nextExpiry()` |
| `Inbox.zig` | worker | `const result = try Rtc.perform(io, http, gpa, session, .public, &task);` |
| `Rooms.zig` | both directories | `.is_call = Rtc.isCallRoom(room.room_type),`, a new field of `Action.DirectoryRoom` |
| `Home.zig` | after `design.roomRow` of the rooms with news | `if (room.rtc) \|summary\| Rtc.RtcRoomBadge.view(c, sys, summary);` |
| `SpaceOverview.zig` | `viewMark` | `if (is_call) Rtc.RtcRoomBadge.mark(c, sys, 14) else design.lockOr(…);` |
| `SpaceOverview.zig` | row | `Rtc.RtcRoomBadge.view(c, sys, joined_room.rtc orelse Rtc.directorySummary());` It draws nothing for a room that the user is not in: servers do not tell. |
| `Workspace.zig` | field | `rtc: ?Rtc.Host = null,`, set at sign-in with `Rtc.Host.init(gpa, io, engine, user_id, device_id)` |
| `Workspace.zig` | start of `view` | `host.update(now);` |
| `Workspace.zig` | after `update` | `while (try host.session.takeTask(now)) \|task\| …` hands each task to the worker. The worker calls `task.deinit()`. |
| `Workspace.zig` | completed task | `host.complete(id, result, now);` It takes the result. |
| `Workspace.zig` | instead of `viewTimeline` | `if (host.viewRoom(c, sys, room, &self.avatars, now)) self.show_messages = true;` for a call room, unless `show_messages`. Clear that when the room changes. |
| `Workspace.zig` | another room or page | `host.leaveRoom(now);` |
| `Workspace.zig` | before the dialogs | `if (host.viewBar(c, sys, shown_room_id, top, now)) \|id\| self.goToRoom(id);` |
| `Workspace.zig` | sync | `try host.session.roomChanged(room, now);` and the events of that room into `host.session.roster` |
| `Workspace.zig` | sign-out | `host.signOut(now);`, then `host.deinit()` |
| `Controller.zig` | `isBusy` | Also true while `host.session.isActive()`. |
| `Controller.zig` | timer | The earlier of its own deadline and `host.session.nextDeadline()`. |

`RtcSession.Room` comes from the room: `encryption` is `.unknown` until the state is known, `in_room` is false after a kick or ban, `can_take_part` is `Rtc.canTakePart(power_levels, own_level)` and `slot` is `rtc.parseSlot` of `m.rtc.slot` with the state key `m.call#ROOM`.

## 3. Rules that the types do not enforce

- One engine, one call. Do not open a room call during a direct call, nor accept a direct call during a room call. Only one of the two may `drain` the engine at a time.
- Release the pictures before the engine stops, since that unmaps their memory: `host.deinit()` or `host.signOut()` first, `engine.shutdown` second.
- Call `signOut` outside of a painted frame. To leave the call properly, call `host.session.leave(now)` and let its tasks finish first, as `Controller.leave` does. Otherwise the delayed leave or the expiry of the membership ends it.
- `perform` gets `.public`. `.allow_loopback` is only for tests: it lets a room name a server on this device.
- Never log a `Task` or a `Result`: they hold tokens.

## 4. The media helper

`native/rtc/livekit/` builds `zatrix-rtc-sfu`, not part of `zig build`. Its first lines have the command.

- `NativeEngine.zig` refuses `connect_sfu`, `disconnect_sfu` and `set_subscription`. It has to start this helper for them, in place of `zatrix-rtc-peer`.
- It uses protocol version 1. Compare its tags when `MediaEngine.Command` or `Event` changes.
- It captures neither camera nor screen yet, and reports both as refused.
- There are pictures for 8 tracks (`track_slots`), and the grid shows up to 16 people. The rest keep their avatar.

## 5. Text for `italian.zig`

Every text is a literal in `RtcLobby`, `RtcGrid`, `RtcMiniBar`, `RtcRoomBadge`, `RtcSession.Notice`, `RtcRoom` and `RtcKeys`. List them with:

```sh
grep -hoE '"[A-Z][^"]{2,}"' src/ui/Rtc*.zig src/calls/Rtc{Session,Integration,Keys,Room}.zig | sort -u
```

| English | Italian |
|---|---|
| Voice and video room | Stanza voce e video |
| Join | Entra |
| Joining… | Accesso in corso… |
| Leave the call | Esci dalla chiamata |
| {d} in the call | {d} in chiamata |
| Nobody is in the call | Nessuno è in chiamata |
| Mute the microphone | Disattiva il microfono |
| Turn the microphone on | Attiva il microfono |
| Turn the camera on | Attiva la videocamera |
| Turn the camera off | Disattiva la videocamera |
| Share the screen | Condividi lo schermo |
| Stop sharing the screen | Interrompi la condivisione dello schermo |
| Reconnecting… | Riconnessione… |
| Return to the call in {s}, {s} | Torna alla chiamata in {s}, {s} |
| Not end-to-end encrypted. The connection to the call server is encrypted, but that server can hear and see the call. | Senza crittografia end-to-end. La connessione al server delle chiamate è cifrata, ma quel server può ascoltare e vedere la chiamata. |
| Calls in encrypted rooms are not available yet. Zatrix does not join them without end-to-end encryption. | Le chiamate nelle stanze cifrate non sono ancora disponibili. Zatrix non vi partecipa senza crittografia end-to-end. |

## 6. Known limits

- Rooms with encryption are refused until the frames of the call can be encrypted.
- Zatrix connects to one call server. People on others are counted in a warning, but not heard.
- The address of a call server is checked before each connection, but the connection resolves it again. A hostile DNS server could answer differently the second time.
- Without delayed events, a crash leaves the user in the list until the membership expires, at most 10 minutes later.

Before the release, test against a real Synapse with `lk-jwt-service` and LiveKit, together with Element Call. No test here does.
