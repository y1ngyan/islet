#!/bin/bash
# Stop Islet, remove its Login Item, and delete the app.
set -uo pipefail

echo "==> stopping process"
pkill -x Islet 2>/dev/null || true

echo "==> removing LaunchAgent"
launchctl bootout "gui/$(id -u)/com.y1ngyan.islet" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.y1ngyan.islet.plist"

echo "==> removing app"
rm -rf "$HOME/Islet.app"
rm -rf "$HOME/Islet/Islet" "$HOME/Islet/probe" "$HOME/Islet/probe.swift"

echo "==> removing state"
rm -f "$HOME/Library/Logs/Islet.state.json"

echo "done. (source stays in ~/Islet/)"
