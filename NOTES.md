# Fix B: idiomatic stdlib UnixStream — implementation notes

Scope: `crates/libcgroups/src/systemd/dbus_native/dbus.rs` (primary), plus
a one-line addition to `crates/libcgroups/src/systemd/dbus_native/utils.rs`
to add `From<std::io::Error> for SystemdClientError` (justified below).

## 1. What changed semantically (callsite by callsite)

### Imports (dbus.rs top of file)
- Removed: `nix::errno::Errno`, `nix::sys::socket`, `std::io::{IoSlice, IoSliceMut}`, `std::os::fd::AsRawFd`.
- Added: `std::cell::RefCell`, `std::io::{Read, Write}`, `std::os::unix::net::UnixStream`.
- Net effect: dbus.rs no longer depends on `nix` for socket I/O. (Tests still use `nix::unistd::getuid` — unchanged.)

### Struct field
- Was: `socket: i32` (a `RawFd`), with the actual `OwnedFd` parked in `ManuallyDrop` inside `new()` and dropped when `new()` returned, leaking the fd.
- Now: `socket: RefCell<UnixStream>`. `UnixStream`'s `Drop` closes the fd. No `ManuallyDrop`, no `impl Drop for DbusConnection` needed.
- Why `RefCell`: the existing API surface (`send_message`, `receive_complete_response`, `is_system`, `Proxy::new`) takes `&self`. `Read::read` / `Write::write_all` require `&mut self` on the stream. Interior mutability preserves the public surface with zero ripple to `SystemdClient` trait methods or `Proxy` lifetimes. The struct's own doc comment ("meant for a single-threaded use") matches `RefCell`'s contract exactly.

### `DbusConnection::new`
- Was: `nix::sys::socket::socket(AF_UNIX, SOCK_STREAM, ...)` → `ManuallyDrop` wrap → `nix::sys::socket::connect`.
- Now: `UnixStream::connect(addr)?`. One call, one `OwnedFd` inside `UnixStream`, owned by the struct.
- Behavior preserved: blocking SOCK_STREAM unix socket connected to the path. `UnixStream::connect` on Linux uses `socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0)` followed by `connect()` — identical kernel call sequence to the nix version, plus `SOCK_CLOEXEC` (a small **improvement**: the old code did not set CLOEXEC, so an `exec` between connect and authenticate would have leaked the fd to the child).

### `authenticate`
- Was three `socket::send(self.socket, ...)` calls and one `socket::recv(self.socket, &mut buf, ...)`.
- Now: three `sock.write_all(...)` and one `sock.read(&mut buf)`, where `sock = self.socket.borrow_mut()`. The three pre-OK writes plus the read are grouped in a single `borrow_mut` scope to minimize churn. The post-OK `BEGIN\r\n` write is its own scoped `borrow_mut().write_all(...)` because the `send_message` call that follows it needs to re-borrow the cell.
- `socket::send` → `write_all`: `write_all` loops on partial writes and is strictly safer (the old `send` for these tiny payloads would never partial-write in practice, but `write_all` is the correct primitive). No behavior change for these short messages.
- `socket::recv(..., &mut buf, MsgFlags::empty())` → `sock.read(&mut buf)`: same single-call read into the 64-byte stack buffer, same partial-read tolerance (the trailing-zero filter and `starts_with("OK")` check don't care about partial reads). I deliberately used `read` (not `read_exact`) here to preserve "one syscall, accept whatever came back" semantics.

### `receive_complete_response`
- Was: a loop calling `socket::recvmsg::<()>(self.socket, &mut reply_buffer, None, MsgFlags::empty())` with `Err(Errno::EAGAIN) => continue` and termination when `bytes < REPLY_BUF_SIZE`.
- Now: a loop calling `sock.read(&mut reply)` with termination when `bytes < REPLY_BUF_SIZE`. `borrow_mut()` is hoisted out of the loop and held for the whole call.
- The `EAGAIN => continue` branch is **gone**. Justification: the socket is constructed with `SockFlag::empty()` (no `SOCK_NONBLOCK`), is never switched to non-blocking after construction, and `UnixStream` likewise defaults to blocking. A blocking `read()` does not return `WouldBlock`. The arm was already dead in the old code.
- Default-(a) per the task spec: removed rather than translated to `ErrorKind::WouldBlock`. If a future contributor toggles the socket to non-blocking they will need to revisit this anyway; preserving a dead branch under a different name would just be cargo-culted noise.
- `recvmsg::<()>` ancillary-data note: the old call used `recvmsg` with the unit type for the cmsg generic, i.e. no control-message slot. `UnixStream::read` likewise cannot receive ancillary data (SCM_RIGHTS / fd passing). I verified this is safe by grepping the crate: there is no `AGREE_UNIX_FD` send anywhere, no `HeaderKind::UnixFds`, and no `Header::Fd` deserialization. The only mention of `AGREE_UNIX_FD` in the tree is a comment in `authenticate` explicitly saying youki does not negotiate fd passing.

### `send_message`
- Was: `socket::sendmsg::<()>(self.socket, &[IoSlice::new(&serialized)], &[], MsgFlags::empty(), None)`.
- Now: `self.socket.borrow_mut().write_all(&serialized)`.
- `write_all` loops on partial writes; for SOCK_STREAM this is the correct primitive. The old `sendmsg` accepted no ancillary data (`&[]` cmsg slot, `None` address), so swapping to plain `write_all` is byte-for-byte equivalent on the wire.
- The `borrow_mut()` is a temporary that's released at the end of the statement, so `receive_complete_response` below can re-borrow. (Comment in source documents this.)

### Tests
- Added `test_dbus_connection_no_fd_leak` patterned after the one in `fix-a-minimal-ownedfd`. Warms up 4 connections, snapshots `/proc/self/fd` count, runs 64 more constructions, snapshots again, asserts `after <= baseline + 2` (the +2 slack absorbs any incidental fd churn from libc / dbus library state). Gated by `#[cfg(feature = "systemd")]` and reads `/proc/self/fd`, so it only meaningfully runs on Linux.

### utils.rs (cross-file justification)
- Added `impl From<std::io::Error> for SystemdClientError` that maps to `DbusError::ConnectionError(err.to_string())`, mirroring the existing `From<nix::Error>` impl one line above it.
- Why this and not in-call conversion: every `?` in `dbus.rs` would otherwise need a `.map_err(SystemdClientError::from)` boilerplate, which (a) noises up six callsites and (b) is exactly the role the existing `From<nix::Error>` pattern already plays for the rest of the module. One pattern, one impl, zero callsite noise.
- Total cross-file blast radius: 4 added lines, no behavior change to any other caller because no other caller of `SystemdClientError` currently constructs from `io::Error`.

## 2. Behavior preserved (non-mechanical choices)

- **Error-type approach**: added `From<io::Error>` to `SystemdClientError` (touches utils.rs). Reasoning above. Alternative considered and rejected: keep `From<io::Error>` out of utils.rs and `.map_err(|e| DbusError::ConnectionError(e.to_string()).into())` at every callsite. That would have kept the diff to a single file but at the cost of 6 lines of mechanical boilerplate per syscall site. The mirror to `From<nix::Error>` is cleaner and matches existing style.
- **EAGAIN handling**: removed (option a). Documented in code comment on `receive_complete_response`.
- **`read` vs `read_exact` in `authenticate`**: chose `read` to preserve "one syscall, take what came back" semantics, matching the old `socket::recv` call exactly. The downstream code filters zero bytes and only checks the `OK`/`ERROR` prefix, so partial reads are fine.
- **Borrow scoping**: explicit block in `authenticate` around the three pre-OK calls; `borrow_mut()` as a temporary expression in `BEGIN\r\n` and in `send_message`. This is the minimum required to avoid `BorrowMutError` panics when `send_message` calls `receive_complete_response` (both want the cell).

## 3. Behavior changes (new vs old)

- **`SOCK_CLOEXEC` is now set on the fd** (`UnixStream::connect` sets it on Linux; the old `nix::sys::socket::socket(..., SockFlag::empty(), ...)` did not). This is strictly safer. An `exec` between connect and authenticate would previously have leaked the unauthenticated dbus socket to the child. No user-visible behavior change for youki today.
- **Partial-write robustness**: `write_all` loops on partial writes. The old `socket::send` / `socket::sendmsg` did not. For the small payloads sent here this is theoretical; for the `serialized` message in `send_message` it's a small robustness improvement.
- **Error message text** for I/O failures shifts from `nix::Error`'s `Display` (e.g. `"ECONNREFUSED: Connection refused"`) to `std::io::Error`'s `Display` (e.g. `"Connection refused (os error 111)"`). Both expose the underlying errno; the wording differs.

## 4. Blocking vs non-blocking

Old: blocking (`SockFlag::empty()`), with a dead `EAGAIN` arm that pretended to handle non-blocking.
New: blocking (`UnixStream::connect` default), no `EAGAIN` arm.

Neither version is async-aware. Both block the calling thread on `read` / `write`.

## 5. Async runtime hostility

No new way to block an async executor. The old code blocked synchronously on `nix::sys::socket::send` / `recv` / `recvmsg` / `sendmsg`; the new code blocks synchronously on `UnixStream::read` / `write_all`. Same OS-level behavior. Neither is appropriate to call from inside an async task without `spawn_blocking`, and that was already true.

## 6. Unsafe escape

None. Zero `unsafe` blocks. Zero `from_raw_fd`. Zero `IntoRawFd`. `UnixStream::connect` returns a fully owned, safely-typed `UnixStream`; we hand it to a `RefCell` and never escape that abstraction.

## 7. Allocator / fd churn per iteration

- **fd churn**: was +1 fd leaked per `DbusConnection::new()` invocation; now 0. (This is the entire point of the fix.)
- **Allocations**: roughly identical. The old `receive_complete_response` allocated a `Vec::with_capacity(512)` plus a stack `[u8; 128]` per loop iteration. The new version does the same — `Vec::with_capacity(512)` plus a stack `[u8; 128]` per loop iteration. No new heap allocations. (`UnixStream` itself is just a newtype over an `OwnedFd`; no buffer pool.)
- **Syscalls per construction**: roughly identical. `UnixStream::connect` does `socket` + `connect` (same as old). Each auth step is one `write` and one `read` (same as old `send` / `recv`).

## 8. Error message fidelity

`io::Error::to_string()` on a Linux platform exposes the OS errno via `"... (os error N)"`. The downstream `DbusError::ConnectionError(String)` carries the formatted message verbatim, so operators still see the underlying errno. The format differs from `nix::Error`'s but the information content is equivalent. No errno information is dropped.

The one nuance: `io::Error` does not expose `Errno` as a discriminant the way `nix::Error` does. If callers ever wanted to `match` on a specific errno, the new code forces them to inspect `io_err.raw_os_error()` or `io_err.kind()`. No current caller does this — the only consumer is `tracing::debug` / `tracing::error` log lines via `Display`.

## 9. MSRV

Nothing new. `std::os::unix::net::UnixStream`, `std::io::Read`/`Write`, `std::cell::RefCell` are all stable since Rust 1.10 / 1.0 era. The crate's `rust-version = "1.85.0"` is comfortably satisfied.

## Confidence rating

7/10 on this branch landing cleanly:
- **Proven**: `cargo check --target x86_64-unknown-linux-gnu -p libcgroups --features systemd` clean. `cargo check --tests` clean. `cargo clippy --tests` clean. No `unsafe`. The fix-a sibling branch with the same regression test pattern is proven-clean on a real Linux dbus daemon at 400 iterations / 0 leak.
- **Residual**: this branch has not been runtime-tested against a real dbus daemon (no Linux host in this session, no Docker daemon). The structural rewrite is a wider change than fix-a (struct field type changed, borrow scoping introduced, dead arm removed). The riskiest thing to verify on a real daemon: that the `receive_complete_response` termination on `read() < REPLY_BUF_SIZE` actually fires the way it used to with `recvmsg`. Stream-socket `read()` is documented to return any number of bytes ≤ requested, so this should be equivalent, but a runtime test on Linux is the buddy check this branch is missing.

## Headline for Tom

The diff swaps `socket: i32` + `ManuallyDrop` + six `nix::sys::socket` callsites for `socket: RefCell<UnixStream>` + six stdlib I/O calls, deletes a dead `EAGAIN` arm, and adds one `From<io::Error>` impl in utils.rs to keep `?` clean — net result is the same blocking single-threaded behavior with the fd leak gone, zero `unsafe`, zero async hostility, and `SOCK_CLOEXEC` now correctly set as a bonus.
