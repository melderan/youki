# Investigation artifact — youki libcgroups DbusConnection fd leak

This branch (`investigation-artifact`) lives only on the `melderan/youki` fork. It's not intended for upstream; it's the preserved working state of an investigation into an fd leak in `crates/libcgroups/src/systemd/dbus_native/dbus.rs`.

## Contents

- **`EVIDENCE.md`** — synthesized recommendation grounded in in-tree precedent + 8-library Rust pattern survey + downstream consumer signals.
- **`PATTERN-SURVEY.md`** — detailed code-citation survey of how `zbus`, `dbus-rs`, `rust-systemd`, `redis-rs`, `lapin`, `tokio-postgres`, `bollard`, `rustls`, and `youki` itself handle long-lived sockets.
- **`fix-a-NOTES.md`**, **`fix-b-NOTES.md`**, **`fix-c-NOTES.md`** — dominoes-ahead analysis for each candidate fix shape.
- **`verify-all-output.log`** — runtime test transcript: all three fix branches pass `test_dbus_connection_no_fd_leak` against a real dbus daemon in a Linux container.
- **`reproducer/`** — standalone container-based reproducer that demonstrates the leak against published `libcgroups = "=0.5.4"` and the absence of the leak against any of the fix branches.

## The three fix branches

| Branch | Shape | Recommended |
|---|---|---|
| [`fix-a-minimal-ownedfd`](https://github.com/melderan/youki/tree/fix-a-minimal-ownedfd) | `socket: OwnedFd`, keep nix syscalls, `+49/-13` in one file | safer second choice |
| [`fix-b-idiomatic-unixstream`](https://github.com/melderan/youki/tree/fix-b-idiomatic-unixstream) | `socket: UnixStream`, stdlib I/O via `&UnixStream` Read/Write impls | **recommended** — matches `crates/libcontainer/src/notify_socket.rs` in-tree precedent |
| [`fix-c-singleton-oncelock`](https://github.com/melderan/youki/tree/fix-c-singleton-oncelock) | `static OnceLock<Mutex<DbusConnection>>` | **not recommended** — async hostility against runwasi |

## Reproducing the leak

```bash
docker run --rm -v $PWD/_investigation/reproducer:/repro -w /repro \
    rust:1.83-slim-bookworm /repro/run.sh
```

`reproducer/minimal/` shows the language-level `ManuallyDrop` leak in 30 lines, no libcgroups dep. `reproducer/libcgroups/` shows the same leak through the actual `libcgroups::systemd::manager::Manager::new()` public API on crates.io 0.5.4.

## Verifying any fix branch

```bash
git checkout fix-b-idiomatic-unixstream   # or fix-a or fix-c
docker run --rm -v $PWD:/youki -w /youki \
    rust:1.86-slim-bookworm bash -c '
        apt-get update -qq && apt-get install -qq -y dbus pkg-config libdbus-1-dev procps &&
        mkdir -p /run/dbus && dbus-daemon --system --fork --nopidfile &&
        mkdir -p /run/user/0 && dbus-daemon --session --address=unix:path=/run/user/0/bus --fork --nopidfile &&
        cargo test --release -p libcgroups --features systemd test_dbus_connection_no_fd_leak -- --nocapture
    '
```

Expected for any fix branch:

```
running 1 test
test systemd::dbus_native::dbus::tests::test_dbus_connection_no_fd_leak ... ok
test result: ok. 1 passed; 0 failed
```

`reproducer/run-verify-all.sh` runs the same test against all three branches in one container session, producing the transcript at `verify-all-output.log`.

## Key links

- Bug location: [`crates/libcgroups/src/systemd/dbus_native/dbus.rs:132-151`](https://github.com/containers/youki/blob/b44fe0a3886868b9feebaa5d08efe6ac6c55bb1c/crates/libcgroups/src/systemd/dbus_native/dbus.rs#L132-L151) at commit `b44fe0a3`.
- Bug introduced: commit [`59937cf49`](https://github.com/youki-dev/youki/commit/59937cf49) (2023-10-09, nix 0.27 migration).
- Open umbrella issue this would progress: [`youki-dev/youki#2417`](https://github.com/containers/youki/issues/2417) ("Fully support OwnedFd").
- Closest prior symptom report (closed without root-cause): [`youki-dev/youki#2826`](https://github.com/youki-dev/youki/issues/2826).
- In-tree precedent matching Fix B: [`crates/libcontainer/src/notify_socket.rs`](https://github.com/containers/youki/blob/b44fe0a3886868b9feebaa5d08efe6ac6c55bb1c/crates/libcontainer/src/notify_socket.rs).
- Wild consumer report matching our wedge: [`spinframework/containerd-shim-spin#89`](https://github.com/spinframework/containerd-shim-spin/issues/89) ("Spin application keep restarting in AKS").

## Status

Paused 2026-05-18 pending Tom's Rust-style review and JMO's go-ahead to file upstream. Nothing public has been done at `youki-dev/youki` — no issue, no PR. Resume by deciding which of the three branches to file against upstream, then `gh pr create` from that branch.
