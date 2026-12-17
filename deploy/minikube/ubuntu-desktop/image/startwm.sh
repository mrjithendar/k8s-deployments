#!/bin/sh
# The session xrdp starts for the user: Xfce, with its own D-Bus session bus.
unset DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR
export LANG=en_US.UTF-8
exec dbus-launch --exit-with-session startxfce4
