#!/bin/sh
# The session xrdp starts for the user: Xfce, with its own D-Bus session bus. Claude Code lives in the home
# (~/.local/bin, put first on PATH here so terminals in the session find it) and updates itself there; VS Code, Firefox
# and Claude Code keep their settings in the home, on the volume.
unset DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR
export LANG=en_US.UTF-8
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac
exec dbus-launch --exit-with-session startxfce4
