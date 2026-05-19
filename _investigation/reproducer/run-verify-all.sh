#!/usr/bin/env bash
# Runtime verification for all three fix branches against a real dbus daemon.
# Runs the in-tree regression test `test_dbus_connection_no_fd_leak` for each.
set -u

apt-get update -qq
apt-get install -qq -y dbus pkg-config libdbus-1-dev procps > /dev/null

mkdir -p /run/dbus
dbus-daemon --system --fork --nopidfile

# Each user-session dbus needs DBUS_SESSION_BUS_ADDRESS or /run/user/$UID/bus.
# The libcgroups tests use `new_session`, which reads /run/user/$UID/bus.
# We give it a user-session dbus too.
mkdir -p /run/user/0
dbus-daemon --session --fork --print-address > /tmp/dbus-session-addr || true
# The session bus daemon writes its socket path; create the symlink expected
# by libcgroups (it computes /run/user/<uid>/bus via XDG_RUNTIME_DIR or default).
export XDG_RUNTIME_DIR=/run/user/0
# Actually start a session bus listening on /run/user/0/bus explicitly
pkill -f "dbus-daemon --session" 2>/dev/null
cat > /etc/dbus-1/session-local.conf <<'EOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <listen>unix:path=/run/user/0/bus</listen>
</busconfig>
EOF
dbus-daemon --session --address=unix:path=/run/user/0/bus --fork --nopidfile 2>&1 | head -5

echo "=== dbus daemons running ==="
ps -ef | grep -E "[d]bus-daemon"
ls -la /run/dbus/system_bus_socket /run/user/0/bus 2>&1 | head -5

run_branch() {
    local branch=$1
    local dir=$2
    echo
    echo "========================================================"
    echo "  $branch"
    echo "========================================================"
    cd "$dir"
    cargo test --release -p libcgroups --features systemd \
        test_dbus_connection_no_fd_leak -- --nocapture 2>&1 \
        | tail -40
    echo "(exit code: $?)"
}

run_branch "fix-a-minimal-ownedfd" /repro/fix-a
run_branch "fix-b-idiomatic-unixstream" /repro/fix-b
run_branch "fix-c-singleton-oncelock" /repro/fix-c

echo
echo "========================================================"
echo "  ALL DONE"
echo "========================================================"
