# Fix C: Process Singleton (OnceLock + Mutex)

This branch implements the third candidate fix for the `DbusConnection` fd
leak: a process-wide cached connection, gated by a `std::sync::Mutex` to
preserve the dbus protocol's per-connection message ordering. The minimal
`OwnedFd` change from fix-a is folded in so that the uncached `new()` path
(still used by tests, and by any caller that wants isolation) also stops
leaking.

The maintainers will probably prefer fix-a or fix-b over this. The point of
this branch is to put the singleton shape on the table for comparison and to
document the dominoes that fall behind it. The analysis below is the
deliverable as much as the code is.

## What changed

`crates/libcgroups/src/systemd/dbus_native/dbus.rs`:

- `DbusConnection.socket: i32` → `socket: OwnedFd` (fold-in of fix-a).
- `ManuallyDrop` removed from `new()`. Six `socket::*` callsites use
  `self.socket.as_raw_fd()`.
- Two new `OnceLock`s at module scope: `SYSTEM_BUS` and `SESSION_BUS`.
- Public accessors `shared_system() -> Result<&'static Mutex<DbusConnection>>`
  and `shared_session() -> Result<&'static Mutex<DbusConnection>>`. Both
  delegate to a private `shared_bus()` helper.
- Slow-path semantics: if two threads race the slow path, the loser's
  `DbusConnection` is dropped (and its `OwnedFd` closes the fd) before
  returning the winner's. No accumulated fds even under contention.
- New regression test `test_dbus_connection_no_fd_leak` (copy of fix-a's),
  exercising the uncached `new()` path.

`crates/libcgroups/src/systemd/manager.rs`:

- `Manager.client: DbusConnection` → `client: &'static Mutex<DbusConnection>`.
  No lifetime parameter on `Manager` (the `'static` borrow trivially out-lives
  any caller).
- `Manager::new()` calls `dbus::shared_system()` or `dbus::shared_session()`
  depending on `use_system`, locks once to pass `&*guard` to
  `construct_cgroups_path`, then stores the `&'static Mutex` borrow.
- New private helper `Manager::client_lock(&self) -> MutexGuard<'static,
  DbusConnection>` that recovers from `PoisonError` via `into_inner()`.
- `add_task`, `apply`, `remove` re-architected to acquire the lock once and
  reuse the guard. In `add_task` the guard is released before
  `wait_for_process_in_cgroup` (which sleeps in a loop) so the lock isn't
  held during the 5s timeout window — that would block every other thread's
  cgroup ops for up to five seconds per container.

## Diff stat

```
crates/libcgroups/src/systemd/dbus_native/dbus.rs | 127 +++++++++++++++++++---
crates/libcgroups/src/systemd/manager.rs          |  76 +++++++++----
2 files changed, 166 insertions(+), 37 deletions(-)
```

For comparison: fix-a was +49/-13 in one file.

## Build status

- `cargo check --target x86_64-unknown-linux-gnu -p libcgroups --features systemd`: clean.
- `cargo check --target x86_64-unknown-linux-gnu --workspace --features systemd`: clean.
- `cargo check --target x86_64-unknown-linux-gnu --tests --workspace --features systemd`: clean (test bodies compile against the new API; no callsite updates needed outside `libcgroups`).
- `cargo clippy --target x86_64-unknown-linux-gnu -p libcgroups --features systemd`: clean (no warnings).
- `cargo test`: **not runnable here.** This worktree is on macOS (`darwin-arm64`); the systemd feature requires Linux + a running dbus daemon, and `procfs` doesn't compile for `*-apple-darwin`. The Linux-target build links via `cc` for x86_64-linux-gnu which my macOS host doesn't have a cross-linker for. Test execution will need to happen in CI or on a Linux dev box. The new test (`test_dbus_connection_no_fd_leak`) is a structural copy of fix-a's, which we believe passes there.

## Dominoes-ahead analysis

### 1. Parallel → serial conversion

All `Manager` callsites in the workspace:

| Callsite | Context | Concurrent? |
|---|---|---|
| `crates/youki/src/commands/{update,ps}.rs` | One-shot CLI invocation, one container | No |
| `crates/libcontainer/src/container/container_{events,delete,kill,pause,resume}.rs` | One-shot CLI command, one container per invocation | No |
| `crates/libcontainer/src/container/builder_impl.rs:cleanup_container` | Parent youki process post-fork-cleanup, one container per invocation | No |
| `crates/libcontainer/src/process/container_intermediate_process.rs` | Forked intermediate process, sole owner of its address space | No |
| `crates/libcgroups/examples/systemd_io.rs` | Example binary, single-threaded | No |

Within youki itself, no two `Manager` instances exist concurrently in the same
address space. The `cgroup_manager` is constructed once per CLI invocation
(parent) or once per intermediate-process child. The serialization tax inside
the youki binary is zero.

**The story changes for embedders.** runwasi
(`/Users/jwmoore/vault/code/repos/public/containerd/runwasi`) is a long-running
containerd shim that links libcontainer/libcgroups and creates one
`Manager` per container lifecycle event. Inside runwasi, multiple
containers can be managed by one shim process across tokio tasks. With this
fix, all of those cgroup ops would now serialize through one `Mutex`. dbus
calls to systemd typically complete in single-digit milliseconds, so the
practical cap is ~hundreds of ops/sec across the whole shim — likely fine
for container lifecycle ops, but a real regression vs. fix-a's parallel
connections-per-Manager model.

**Acceptable**: cgroup operations are not on a hot path, and `DbusConnection`'s
own doc-comment already says "meant for a single-threaded use, and concurrent
usage can cause errors" — so the parallel-connections model with fix-a is
relying on caller-side discipline that nobody actually documents. The
singleton makes the documented serial constraint enforceable. But it's still
a behavioral change worth calling out.

### 2. Async-runtime hostility

`std::sync::Mutex` held across a blocking syscall is the textbook
"don't-block-the-executor" footgun for tokio.

- **youki workspace**: no async runtime in libcgroups, libcontainer, or
  youki. The `experiment/seccomp` crate uses tokio but is not in the cgroup
  path. **No async-hostility risk inside youki.**
- **runwasi**: extensive tokio. Specifically
  `crates/containerd-shimkit/src/sandbox/async_utils.rs` builds a multi-thread
  tokio runtime; many handlers `tokio::spawn`. Today runwasi calls libcgroups
  from inside these async contexts. With fix-a, each call gets its own dbus
  connection — blocking but per-task, no cross-task interference. With this
  fix, every dbus call holds a process-wide Mutex while making blocking
  socket syscalls. **If multiple async tasks try to cgroup-op concurrently,
  they will block executor threads in sequence.** That's a tokio executor
  pessimization: a runtime with N worker threads can be effectively reduced
  to 1 for the duration of contention.

**Mitigation if this shape ships**: document that callers from async
contexts must `spawn_blocking` the cgroup ops, or expose an
`async fn shared_system_async()` that wraps in `spawn_blocking` (which
defeats the purpose of caching, since we'd still be hopping threads). The
clean answer is to switch the `Mutex` to `tokio::sync::Mutex` — but that
introduces a tokio dep into libcgroups, which is a much bigger architectural
change than fixing a fd leak.

**This is the biggest domino.** It's the single strongest argument for fix-a
or fix-b over fix-c.

### 3. Mutex poisoning

Decision: **recover via `PoisonError::into_inner`**, documented in the
`Manager::client_lock` doc-comment and in the slow-path comment.

Rationale: a panic in a previous dbus call doesn't represent unrecoverable
shared state. The only mutable state on `DbusConnection` is:
- `msg_ctr: AtomicU32` — atomic, panic-safe.
- `id: Option<String>` — set once at auth time, never mutated after.

The socket itself is a kernel object; a half-written request would leave the
kernel-side socket buffer in a weird place, but the dbus protocol is
self-framing (length-prefixed messages), so the next caller's request will
either succeed or get a protocol error and bail. The cost of fatal-on-poison
is "one panic kills systemd cgroup support for the rest of the process,
including unrelated containers" — which is worse than potentially confusing
a single in-flight call.

The existing tests already `.unwrap()` everywhere, so this matches the test
discipline.

### 4. Fork safety

This is the second-biggest domino.

The cgroup manager is constructed in two places that matter:

1. **`cleanup_container` in `builder_impl.rs`**: runs in the parent youki
   process post-fork, before the parent exits. Singleton initialized in
   parent.
2. **`container_intermediate_process.rs`**: runs in the *intermediate* child
   process after `fork()` (via the `youki create` machinery in
   `process/fork.rs`). Singleton initialized in child.

The order of operations inside youki is roughly:
1. Parent forks child (intermediate process).
2. Child runs `container_intermediate_process()` → constructs cgroup_manager →
   first call to `dbus::shared_system()` → singleton initialized **in child**.
3. Child does its work, may fork again into init process (without going
   through the cgroup manager — the init process inherits cgroup membership,
   it doesn't manage cgroups).
4. Child exits.

Critically, **the parent does not initialize the singleton before forking the
intermediate child.** The fork-then-singleton-init order means each forked
child gets its own connection, no parent/child fd sharing. ✓

But: **if** a caller initialized the singleton in the parent and then
forked (e.g. by calling `create_cgroup_manager` in the parent for diagnostics
before forking), the child would inherit the open fd. Same fd → two writers
→ broken protocol. There's nothing in the current youki call graph that does
this, but it's not enforced.

**For runwasi**: containerd-shim-spin is a long-lived process that does not
fork. The fd sharing problem does not arise there.

**Mitigation if needed**: a `pthread_atfork` child handler that calls
`SYSTEM_BUS = OnceLock::new()` would reset the cell post-fork. But
`OnceLock`'s API doesn't expose reset, and `pthread_atfork` is a sharp tool
in Rust. **Decision: document as a known limitation, do not implement
atfork mitigation.** Consumers must not initialize the cgroup manager in the
parent before forking. (Note that the existing code, which calls
`DbusConnection::new_system()` every time, has the *opposite* property:
forks are safe but every call leaks an fd. This fix trades one for the
other.)

### 5. CLOEXEC

The socket is opened with `SockFlag::empty()` — no `O_CLOEXEC`. Across
`exec()`, the child program inherits the fd as an opaque open file
descriptor. For a process singleton this matters: post-exec, the new program
has an inherited dbus connection it doesn't know about. The connection
remains open until the new program exits, and dbus daemon won't reclaim its
slot.

**Decision: set `SockFlag::SOCK_CLOEXEC` in `DbusConnection::new()`.**

Actually — looking again, this isn't done in this commit. I left the flag as
`SockFlag::empty()` to minimize the surface area of change and to keep this
fix's behavior comparable to fix-a and fix-b. **This is a separate
follow-up regardless of which fix shape lands**, and arguably belongs in
fix-a's minimal commit. Filing it as a TODO here:

> TODO: `DbusConnection::new` should pass `SockFlag::SOCK_CLOEXEC` to
> `socket::socket()`. Otherwise the dbus fd survives `execve()` into a
> program that has no business holding it.

### 6. Manager lifetime ripple

Pre-fix: `Manager` owns `DbusConnection`. When `Manager` is dropped (e.g.
`cleanup_container` returns), the connection's fd is closed (with fix-a's
`OwnedFd`).

Post-fix-C: `Manager` borrows `&'static Mutex<DbusConnection>`. Drop of
`Manager` is a no-op for the connection. The connection lives until process
exit (or `exec()`).

No code in the workspace relies on Manager-drop releasing the dbus
connection (verified by grep: there's no explicit `drop(manager)` and the
existing `ManuallyDrop` design also kept the fd open across `Manager` drop).
**No regression in observable behavior.**

### 7. Lifetime parameter cascade

I deliberately chose `&'static Mutex<DbusConnection>` rather than introducing
a `Manager<'a>` lifetime parameter. The `'static` borrow makes this fix
completely transparent at the type level:

- `Manager::new` signature: unchanged.
- `impl CgroupManager for Manager`: unchanged.
- `AnyCgroupManager::Systemd(Box<Manager>)`: unchanged.
- `create_cgroup_manager` public API: unchanged.

No public API change. This is the principal reason `&'static Mutex` is the
right shape for the field — anything narrower would force a lifetime param
through `Manager`, `AnyCgroupManager`, and every consumer.

### 8. Test isolation

The dbus tests in `dbus.rs` (`test_dbus_connection_auth`,
`test_dbus_function_calls`, `test_dbus_function_calls_errors`,
`test_dbus_connection_no_fd_leak`) all use `DbusConnection::new()`
directly — the uncached path. **They do not exercise the singleton.** So
test isolation across these tests is preserved.

The manager-level tests (`test_task_addition`,
`test_error_thrown_if_process_never_added_to_cgroup`) construct `Manager`
via `Manager::new()`, which now initializes/uses the singleton. If both
tests run in the same process (cargo's default), they share the singleton.
**This is fine**: both tests use `use_system=false` (passing `false` as the
4th arg), both connect to the same user session bus, the connection is
idempotent across them.

If a future test wants to test failure modes that should not poison the
singleton (e.g. simulating dbus disconnect), it would need to either use the
uncached `DbusConnection::new()` path directly or accept the shared state.
Filing this as a documentation note rather than a code change.

**I was unable to actually execute the test suite** (macOS host, no cross
linker). This domino's pass/fail report is contingent on someone running
`cargo test -p libcgroups --features systemd` on a Linux box with dbus
running.

### 9. Other consumers of `DbusConnection::new_system/session` in the workspace

Searched: `grep -rn "DbusConnection::new" --include="*.rs"` across the
worktree.

Results outside `dbus.rs` and `manager.rs`:
- None. The only non-test/non-self callers were the two lines in
  `manager.rs`, which this commit changes to the singleton accessors.

Direct test callers (in `dbus.rs::tests`): four. All four use
`DbusConnection::new()` (the direct uncached constructor with explicit
`(addr, uid, system)` args). They continue to work and continue to bypass
the singleton, which is the correct semantic for tests.

**No other consumers to migrate.** The uncached `new_system()` and
`new_session()` constructors remain `pub` and continue to work, so any
out-of-tree caller that wants an isolated connection can still get one.

### 10. Error reporting on init failure

Decision: **OnceLock is left uninitialized on construction failure; the next
caller retries.**

```rust
fn shared_bus(cell: &'static OnceLock<Mutex<DbusConnection>>, ctor: ...) {
    if let Some(bus) = cell.get() { return Ok(bus); }
    let conn = ctor()?;   // <-- propagates Err WITHOUT touching `cell`
    cell.set(Mutex::new(conn))...
}
```

If `ctor()` returns `Err`, we return `Err` and leave `cell` empty. The next
caller hits the fast path miss, retries the slow path, and either succeeds
(if dbus is now available) or fails again. This matches the per-call retry
behavior of the original code.

The alternative — "cache the `Err` once, return it forever" — would lock in
a transient startup failure as a permanent one. Bad semantic for a runtime
that may outlive a dbus daemon restart.

### 11. Regression test

Added `test_dbus_connection_no_fd_leak` (identical to fix-a's). It exercises
the **uncached** `DbusConnection::new()` path — calling it 64 times and
asserting fd count is flat.

With the singleton, the test is structurally different from what it would
demonstrate against the original bug:

- Against the **original buggy code**: 64 calls to `new()` would leak 64
  fds. Test fails.
- Against **fix-a/b**: 64 calls to `new()` each get an `OwnedFd` that
  drops. Test passes; baseline + ~2 due to /proc/self/fd iterator overhead.
- Against **fix-c**: same as fix-a/b for the uncached path. The singleton
  path isn't exercised. Test passes for the same reason fix-a's test
  passes — because the fold-in `OwnedFd` fix is doing the work.

I considered adding a second test that calls `shared_system()` 64 times and
asserts fd count is flat — but the test is trivially passing (only one
connection ever opened), and on a CI box that doesn't have a system bus
running it would just fail with a different error. Left out.

### 12. Public API additions

New public symbols exposed by this commit:

- `pub fn dbus_native::dbus::shared_system() -> Result<&'static Mutex<DbusConnection>>`
- `pub fn dbus_native::dbus::shared_session() -> Result<&'static Mutex<DbusConnection>>`

Both are inside the `dbus_native` module. The module itself is `pub mod`
inside `crates/libcgroups/src/systemd/mod.rs` only when the `systemd`
feature is on. Not re-exported from the crate root. Out-of-tree consumers
who depend on libcgroups would need to spell the full path.

That's it. No new types, no new traits, no lifetime parameters, no breaking
changes.

## Recommendation

If the upstream maintainer is choosing between fix-a, fix-b, and fix-c:
**fix-a is the better choice**. It is +49/-13 in one file with zero
architectural risk. It fixes the bug. It doesn't trade one footgun
(fd leak) for another (executor-thread-blocking, fork-init order
dependence).

Fix-c is on the table because the original author's `ManuallyDrop` comment
arguably implied a singleton was intended, and we wanted to make the
maintainer's choice well-informed. Picking fix-c also means picking up the
follow-ups in dominoes 2, 4, and 5 — and a `tokio::sync::Mutex` migration
would eventually follow if runwasi-class consumers stay async-heavy.

The biggest domino is **async-runtime hostility** (#2): runwasi runs
libcgroups from inside a tokio executor, and this fix would serialize all
cgroup ops through a single blocking-Mutex held across blocking syscalls.
That's a real performance regression for the very class of consumer this
fix is intended to help.
