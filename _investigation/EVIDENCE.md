# Evidence: what shipping Rust does for this pattern

Two parallel research passes. All citations pinned to commit SHAs, verified 2026-05-14.

## The in-tree finding that matters most

**`youki` itself, in the same crate (`crates/libcontainer`), stores its long-lived unix sockets as bare `UnixStream`/`UnixListener` fields with no `Mutex`, no `RefCell`, no singleton.**

```rust
// crates/libcontainer/src/notify_socket.rs
pub struct NotifyListener { socket: UnixListener }
pub struct NotifySocket   { /* ... */ socket: UnixStream }
```

[notify_socket.rs @ b44fe0a3](https://github.com/containers/youki/blob/b44fe0a3886868b9feebaa5d08efe6ac6c55bb1c/crates/libcontainer/src/notify_socket.rs)

For bare file descriptors (stdio, ttys, devices), they use `OwnedFd`:
```rust
// crates/libcontainer/src/container/builder.rs
stdin:  Option<OwnedFd>,
stdout: Option<OwnedFd>,
stderr: Option<OwnedFd>,
```

[builder.rs @ b44fe0a3](https://github.com/containers/youki/blob/b44fe0a3886868b9feebaa5d08efe6ac6c55bb1c/crates/libcontainer/src/container/builder.rs#L31-L35)

There's an open umbrella issue [#2417 "Fully support OwnedFd"](https://github.com/containers/youki/issues/2417) tracking the post-nix-0.27 migration since 2023. **Whatever fix we land is finishing work the maintainers already started.**

## Library survey (production Rust precedent)

| Library | Long-lived socket field | Notes |
|---|---|---|
| **zbus** ([@56fac729](https://github.com/dbus2/zbus/blob/56fac7296ddfa992d1d946ceb61dbc25eb5326fc/zbus/src/connection/socket/unix.rs)) | `Arc<Async<UnixStream>>` | No Mutex on the socket itself — `Arc` for cheap clones, kernel-side sync. |
| **redis-rs** ([@867b057b](https://github.com/redis-rs/redis-rs/blob/867b057b762d2102273f511c4d8452b3fc32b5fa/redis/src/connection.rs)) | `UnixStream` bare field | `&mut self` for IO methods; **`&self` for `set_write_timeout` via std's `&UnixStream` impls** — direct precedent for our Fix B trick. |
| **dbus-rs** ([@eb330f7e](https://github.com/diwic/dbus-rs/blob/eb330f7e4194dca8e1391e2b842861f204fc46ee/dbus/src/channel/ffichannel.rs)) | C-FFI handle (`*mut DBusConnection`) | Not directly comparable — FFI wrapping libdbus. README signals "stdfd feature → default in next major release", confirming the ecosystem drift toward `OwnedFd`. |
| **rust-systemd** ([@834113a7](https://github.com/jmesmon/rust-systemd/blob/834113a797e33078d51bb4803d673683ab35bf40/src/journal.rs)) | C-FFI handle (`*mut sd_journal`) | FFI to libsystemd. Mutating methods take `&mut self`. No Mutex/RefCell. |
| **lapin** ([@70611e8f](https://github.com/amqp-rs/lapin/blob/70611e8f4085da2f15acaa781fc2bf79bf36b484/src/connection.rs)) | Actor model (socket on background thread) | Public `Connection` holds an mpsc handle, not the socket. |
| **tokio-postgres** ([@2adc59b7](https://github.com/sfackler/rust-postgres/blob/2adc59b75dc988166e062ab06af91daa89e83550/tokio-postgres/src/client.rs)) | Actor model (socket on spawned task) | Same shape as lapin. |
| **bollard** ([@f536c94c](https://github.com/fussybeaver/bollard/blob/f536c94c040c904baafb7b8376c0ed17c20bdd89/src/docker.rs)) | hyper Client over UnixConnector | hyper manages the connection pool. |
| **rustls** | `StreamOwned { sock: T }` where `T: Read+Write` | `Read`/`Write` methods take `&mut self`. |

## What was NOT found

- **Zero libraries** in the survey use `RefCell<UnixStream>` or `Mutex<UnixStream>` for a sync long-lived connection.
- **Zero libraries** use `OnceLock<Mutex<T>>` for a process-wide singleton connection.
- **Zero CVEs** for fd leaks in dbus-rs/zbus/rust-systemd that were fixed by switching to `OwnedFd`/`UnixStream` (this is original-finding territory).

## Consumer signals

| Consumer | Status | Open issue this fix touches |
|---|---|---|
| **runwasi** | Alive (commits 2026-05-14), pins `libcontainer = "0.5"` | [#207](https://github.com/containerd/runwasi/issues/207) expanding `Task` trait → more libcgroups work, not less. [#821](https://github.com/containerd/runwasi/issues/821) systemd cgroups. |
| **containerd-shim-spin** | Alive (v0.24.0 2026-04-11), pins `libcontainer 0.5.3` | [#89 "Spin application keep restarting in AKS"](https://github.com/spinframework/containerd-shim-spin/issues/89) — exact wild scenario. |
| **youki itself** | Alive, `v1.0.0` milestone open | [#2417 OwnedFd migration](https://github.com/containers/youki/issues/2417), [#3524 systemd private socket](https://github.com/youki-dev/youki/issues/3524), [#3286 JobRemoved wait](https://github.com/youki-dev/youki/issues/3286) — all touch the same file. |
| **DeisLabs containerd-wasm-shims** | **Archived** (2024-06-21) | n/a — Spin is the only material non-runwasi consumer. |
| **kata-containers** | Alive | Does not consume youki/libcontainer (uses its own `rustjail`). |
| **cri-o** | Alive | Zero youki references. |

## What the evidence says about our three branches

- **Fix C (`OnceLock<Mutex<DbusConnection>>` singleton)**: zero precedent in 8 surveyed libraries, plus the runwasi-async-hostility finding from the original NOTES.md. Dead.
- **Fix A (`OwnedFd`, keep nix syscalls)**: matches youki's house style for *bare fd* fields (`stdin/stdout/stderr`, devices, ttys). Smallest diff. Directly progresses [#2417](https://github.com/containers/youki/issues/2417).
- **Fix B (`UnixStream` + `&UnixStream` Read/Write impls)**: matches youki's **own** `notify_socket.rs` style for *unix sockets specifically*. Matches redis-rs's `set_write_timeout(&self, ...)` pattern. Drops the dead `EAGAIN` arm. Bonus: sets `SOCK_CLOEXEC`.

## Verdict

The evidence narrowly favors **Fix B** because it matches the in-tree precedent for the specific shape of the resource being owned (a unix-domain socket, not a bare fd). It's what `notify_socket.rs` already does in the same crate. The reviewer can read our diff and the `notify_socket.rs` source side by side and see they use the same pattern.

**Fix A is the safer second choice** if the maintainer wants the minimal review surface. It directly progresses [#2417](https://github.com/containers/youki/issues/2417) and changes nothing about the I/O surface — purely a lifetime/ownership fix.

Either A or B is defensible. **Fix C is not defensible** and should not be submitted.

## Bonus signals (worth flagging to maintainers)

- Cross-repo search for the exact error string `"expected Hello call to have reply"`, plus `"max_connections dbus wasm"`, plus `"fd leak spin/runwasi"` returned **zero hits**. The wild symptom is being reported as "restart loops" and "stuck Terminating", not as the underlying dbus error. Worth a one-liner in the PR so future searchers connect the dots.
- nix 0.27's `OwnedFd` migration: [nix-rust/nix PR #1906](https://github.com/nix-rust/nix/pull/1906) (the bulk migration), [#594](https://github.com/nix-rust/nix/issues/594) ("Taking RawFd by value is not sound") as the origin issue. Authoritative reference for the lifetime story: [RFC 3128 (I/O safety)](https://github.com/rust-lang/rfcs/blob/master/text/3128-io-safety.md).
- Rust API Guidelines as of 2026-05-14 do **not** have a dedicated `OwnedFd` section; closest is C-RAII.
