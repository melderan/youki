# Fix A — minimal `OwnedFd`: dominoes-ahead analysis

## What changed semantically

- Import added: `std::os::fd::OwnedFd` (alongside existing `AsRawFd`).
- Struct field: `socket: i32` → `socket: OwnedFd`. Same size on disk (`OwnedFd` is `repr(transparent)` over `RawFd`).
- `DbusConnection::new()`: removed `std::mem::ManuallyDrop` wrapper around the socket. The owned fd is stored directly on the struct.
- Six callsites that previously passed `self.socket` to `nix::sys::socket::send/recv/recvmsg/sendmsg` now pass `self.socket.as_raw_fd()`. Behavior identical at the syscall level — `.as_raw_fd()` is a zero-cost accessor.
- Added regression test `test_dbus_connection_no_fd_leak` (gated on `feature = "systemd"`) that constructs 64 `DbusConnection`s and asserts `/proc/self/fd` does not grow.

## Behavior preserved

- Same nix syscalls in the same order.
- Same error types (`Errno`, `SystemdClientError`).
- Same threading model: struct still doc-commented as "single-threaded use".
- Same per-`Manager::new()` connection lifecycle. Each `Manager` still owns its own `DbusConnection`.
- Same `Err(Errno::EAGAIN) => continue` path in `receive_complete_response`. Untouched. (Probably dead code since the socket is blocking, but not this fix's concern.)

## Behavior changes

- The unix socket fd is now closed when `DbusConnection` is dropped. Previously it leaked.
- One extra `close(2)` syscall per `DbusConnection` drop. Sub-microsecond.

## Blocking vs non-blocking

No change. Socket is blocking in both versions (`SockFlag::empty()` at construction).

## Async-runtime hostility

No new hostility. The dbus syscalls were always blocking and the type was always non-`Send` if held across `.await` in async contexts. Identical posture before and after.

## Unsafe escape

None. No `unsafe`, no `FromRawFd`, no `IntoRawFd`. `OwnedFd` is constructed via the safe `nix::sys::socket::socket()` API.

## Allocator / fd churn

Allocations: zero new heap allocations introduced. `OwnedFd` is a zero-allocation wrapper.

Fd churn per `DbusConnection::new()`: before — open + leak (1 fd grows). After — open + close on drop (0 fd grows).

## Error message fidelity

Unchanged. Same `Errno` errors flow through the same `SystemdClientError` enum.

## MSRV

`OwnedFd` has been in `std::os::fd` since Rust 1.63 (2022-08). Crate's `rust-version = "1.85.0"`. No issue.

## Fork safety

Unchanged. Same `O_CLOEXEC` posture (none). `fork()` duplicates the fd into both processes; each side's `Drop` closes its own copy. No cross-process interference.

## Manager lifetime ripple

None. `Manager.client: DbusConnection` is unchanged; only the internal layout of `DbusConnection.socket` differs.

## Public API additions

None.

## Verification status

- `cargo test -p libcgroups --features systemd test_dbus_connection_no_fd_leak -- --nocapture` — passes inside a Linux container with dbus running.
- Standalone reproducer using `libcgroups = { path = "..." }` — fd count flat at baseline across 256+ iterations of `Manager::new()`. Unpatched 0.5.4 from crates.io wedges at iter 96 with the same code.
- Cargo check on the workspace — clean.

## Headline for Tom

Minimal Rust-correctness fix. No behavior changes other than "fds actually close". Tom-style verdict expected: "yes, that's the obvious fix; what took so long?"
