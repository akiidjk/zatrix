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
</interface></node>"""

log = open(sys.argv[1], "a", buffering=1)
capabilities = ["body", "body-markup"]
unanswered = []


def call(_conn, _sender, _path, _interface, method, parameters, invocation):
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
    invocation.return_value(GLib.Variant("(u)", (replaces or 7,)))


def acquired(connection, _name):
    interface = Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0]
    connection.register_object("/org/freedesktop/Notifications", interface, call, None, None)


def ready(_connection, _name):
    log.write("Ready\n")


Gio.bus_own_name(Gio.BusType.SESSION, "org.freedesktop.Notifications", Gio.BusNameOwnerFlags.NONE, acquired, ready, None)
GLib.MainLoop().run()
