"""Fake org.freedesktop.Notifications of notify_test.sh. Writes one line per call to the log."""

import sys

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

XML = """<node><interface name="org.freedesktop.Notifications">
<method name="GetCapabilities"><arg type="as" direction="out"/></method>
<method name="Notify">
<arg type="s" direction="in"/><arg type="u" direction="in"/><arg type="s" direction="in"/>
<arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="as" direction="in"/>
<arg type="a{sv}" direction="in"/><arg type="i" direction="in"/><arg type="u" direction="out"/>
</method>
<method name="CloseNotification"><arg type="u" direction="in"/></method>
<signal name="NotificationClosed"><arg type="u"/><arg type="u"/></signal>
<signal name="ActionInvoked"><arg type="u"/><arg type="s"/></signal>
</interface></node>"""

log = open(sys.argv[1], "a", buffering=1)
capabilities = ["body", "body-markup", "actions"]
unanswered = []


def call(conn, _sender, path, interface, method, parameters, invocation):
    args = parameters.unpack()
    if method == "GetCapabilities":
        invocation.return_value(GLib.Variant("(as)", (capabilities,)))
        return
    if method == "CloseNotification":
        log.write(f"Close {args[0]}\n")
        invocation.return_value(None)
        return
    app, replaces, _icon, summary, body, actions, hints, expire = args
    if summary == "hang":
        unanswered.append(invocation)
        return
    hints = " ".join(f"{key}={value}" for key, value in sorted(hints.items()))
    log.write(f"Notify {app} {replaces} [{summary}] [{body}] {actions} {expire} {hints}\n")
    capabilities[:] = ["body"]
    shown = replaces or 7
    invocation.return_value(GLib.Variant("(u)", (shown,)))
    if actions:
        for name, value in (
            ("ActionInvoked", GLib.Variant("(us)", (99, "default"))),
            ("ActionInvoked", GLib.Variant("(us)", (shown, "other"))),
            ("ActionInvoked", GLib.Variant("(s)", ("default",))),
            ("ActionInvoked", GLib.Variant("(us)", (shown, "default"))),
            ("NotificationClosed", GLib.Variant("(uu)", (shown, 2))),
        ):
            conn.emit_signal(None, path, interface, name, value)
    if summary == "quit":
        conn.flush_sync(None)
        loop.quit()


def acquired(connection, _name):
    interface = Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0]
    connection.register_object("/org/freedesktop/Notifications", interface, call, None, None)


def ready(_connection, _name):
    log.write("Ready\n")


Gio.bus_own_name(Gio.BusType.SESSION, "org.freedesktop.Notifications", Gio.BusNameOwnerFlags.NONE, acquired, ready, None)
loop = GLib.MainLoop()
loop.run()
