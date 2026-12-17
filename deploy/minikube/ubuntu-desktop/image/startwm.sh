#!/bin/sh
# The session xrdp starts for the user: Xfce, with its own D-Bus session bus. Claude Code does not update itself (the
# image does); VS Code, Firefox and Claude Code keep their settings in the home, on the volume.
unset DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR
export LANG=en_US.UTF-8 DISABLE_AUTOUPDATER=1
exec dbus-launch --exit-with-session startxfce4
