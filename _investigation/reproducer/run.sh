#!/usr/bin/env bash
# Self-contained reproducer for the youki libcgroups ManuallyDrop fd leak.
# Designed to run inside a fresh Debian-based container with rust + dbus.
set -euo pipefail

apt-get update -qq
apt-get install -qq -y dbus pkg-config libdbus-1-dev procps > /dev/null

# Start a system dbus daemon. The container will not have a fully-populated
# /etc/dbus-1 service tree, but the broker itself starts and accepts
# connections, which is all we need.
mkdir -p /run/dbus
dbus-daemon --system --fork --nopidfile

# Confirm dbus is listening and report the per-UID cap.
echo "=== dbus daemon process ==="
ps -ef | grep -E "[d]bus-daemon" || true
echo
echo "=== max_connections_per_user (default 256) ==="
grep -E "max_connections_per_user|max_completed_connections" /usr/share/dbus-1/system.conf || true
echo

cd /repro/minimal
echo "===================================================================="
echo "REPRO 1: minimal stdlib pattern (mimics dbus.rs:134 with no libcgroups)"
echo "===================================================================="
cargo build --release --quiet 2>&1 | tail -20 || true
./target/release/repro-minimal
echo

# Reset for repro 2 — the minimal repro leaks fds into _this_ shell's
# child process tree, but each `cargo run` is a fresh process so it
# does not matter.

cd /repro/libcgroups
echo "===================================================================="
echo "REPRO 2: libcgroups public API (Manager::new in a loop)"
echo "===================================================================="
cargo build --release 2>&1 | tail -10
./target/release/repro-libcgroups
echo

echo "==== /proc/net/unix system_bus_socket connection count ===="
wc -l < <(grep system_bus_socket /proc/net/unix) || true
