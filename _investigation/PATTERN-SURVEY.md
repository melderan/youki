# Pattern survey — how production Rust libs hold long-lived socket-owning structs

Permalinks pinned to commit SHAs, 2026-05-14.

Patterns α/β/γ/δ/ε/C-FFI per the task prompt.

## Surveys

### zbus (async D-Bus)
- Struct: `zbus::connection::Connection` ([connection/mod.rs#L212-L215](https://github.com/dbus2/zbus/blob/56fac7296ddfa992d1d946ceb61dbc25eb5326fc/zbus/src/connection/mod.rs#L212-L215))
- Socket field: `socket_write: Mutex<Box<dyn socket::WriteHalf>>` inside `Arc<ConnectionInner>` ([L60](https://github.com/dbus2/zbus/blob/56fac7296ddfa992d1d946ceb61dbc25eb5326fc/zbus/src/connection/mod.rs#L60)); read half consumed by a background `SocketReader` task.
- `&self` IO example: `Connection::send` ([L298-L303](https://github.com/dbus2/zbus/blob/56fac7296ddfa992d1d946ceb61dbc25eb5326fc/zbus/src/connection/mod.rs#L298-L303)) — `self.inner.socket_write.lock().await; write.send_message(msg).await`.
- Pattern: **(γ)+(ε)** — Mutex on write half, background task owns read half.
- Notes: split-halves design for async dispatch; not what a sync request/reply client needs.

### dbus-rs (libdbus binding)
- Struct: `dbus::blocking::Connection` ([blocking.rs#L120-L124](https://github.com/diwic/dbus-rs/blob/eb330f7e4194dca8e1391e2b842861f204fc46ee/dbus/src/blocking.rs#L120-L124))
- Socket field: `channel: Channel` — `Channel` wraps libdbus's `DBusConnection*`.
- `&self` IO example: `BlockingSender::send_with_reply_and_block` ([L290-L294](https://github.com/diwic/dbus-rs/blob/eb330f7e4194dca8e1391e2b842861f204fc46ee/dbus/src/blocking.rs#L290-L294)).
- Pattern: **(C-FFI)**. libdbus owns the fd.

### rust-systemd (libsystemd binding)
- Struct: `systemd::bus::Bus` declared via `foreign_type!` macro wrapping `*mut ffi::bus::sd_bus` with `sd_bus_unref` as drop ([bus/mod.rs#L857-L862](https://github.com/jmesmon/rust-systemd/blob/834113a797e33078d51bb4803d673683ab35bf40/src/bus/mod.rs#L857-L862)).
- `&self` IO example: `Bus::default` and friends dispatch through FFI ([L864-L872](https://github.com/jmesmon/rust-systemd/blob/834113a797e33078d51bb4803d673683ab35bf40/src/bus/mod.rs#L864-L872)).
- Pattern: **(C-FFI)**. `sd_bus*` owns the fd; `BusRef::fd()` only exposes it.

### redis-rs (sync)
- Struct: `redis::Connection` ([connection.rs#L827-L843](https://github.com/redis-rs/redis-rs/blob/867b057b762d2102273f511c4d8452b3fc32b5fa/redis/src/connection.rs#L827-L843))
- Socket field: `con: ActualConnection`, where `ActualConnection::Unix(UnixConnection { sock: UnixStream, open: bool })` ([L684-L698](https://github.com/redis-rs/redis-rs/blob/867b057b762d2102273f511c4d8452b3fc32b5fa/redis/src/connection.rs#L684-L698)).
- `&mut self` IO example: `ActualConnection::send_bytes(&mut self, ...)` calls `connection.sock.write_all(bytes)` ([L1051-L1107](https://github.com/redis-rs/redis-rs/blob/867b057b762d2102273f511c4d8452b3fc32b5fa/redis/src/connection.rs#L1051-L1107)). Public trait: `ConnectionLike::req_packed_command(&mut self, ...)` ([L1602](https://github.com/redis-rs/redis-rs/blob/867b057b762d2102273f511c4d8452b3fc32b5fa/redis/src/connection.rs#L1602)).
- Pattern: **(δ)**.

### lapin (AMQP)
- Struct: `lapin::Connection` ([connection.rs#L39-L46](https://github.com/amqp-rs/lapin/blob/70611e8f4085da2f15acaa781fc2bf79bf36b484/src/connection.rs#L39-L46)) — fields: `configuration`, `status`, `internal_rpc`, `events`, `io_loop: ThreadHandle`, `closer`. No socket field.
- `&self` IO example: `create_channel(&self)` ([L143-L147](https://github.com/amqp-rs/lapin/blob/70611e8f4085da2f15acaa781fc2bf79bf36b484/src/connection.rs#L143-L147)) — `self.internal_rpc.create_channel(...).await`.
- Pattern: **(ε)** — socket lives in the io_loop thread.

### rust-postgres
- Sync `postgres::Client` ([postgres/src/client.rs#L13-L16](https://github.com/sfackler/rust-postgres/blob/2adc59b75dc988166e062ab06af91daa89e83550/postgres/src/client.rs#L13-L16)) — `query(&mut self, ...)` ([L153-L158](https://github.com/sfackler/rust-postgres/blob/2adc59b75dc988166e062ab06af91daa89e83550/postgres/src/client.rs#L153-L158)). Pattern: **(δ)**.
- Async `tokio_postgres::Client` ([tokio-postgres/src/client.rs#L181-L189](https://github.com/sfackler/rust-postgres/blob/2adc59b75dc988166e062ab06af91daa89e83550/tokio-postgres/src/client.rs#L181-L189)) — `inner: Arc<InnerClient>`; `InnerClient::send(&self, ...)` pushes onto an mpsc sender ([L87-L107](https://github.com/sfackler/rust-postgres/blob/2adc59b75dc988166e062ab06af91daa89e83550/tokio-postgres/src/client.rs#L87-L107)). Pattern: **(ε)**.

### rustls
- Struct: `rustls::Stream<'a, C, T>` ([rustls-util/src/stream.rs#L17-L23](https://github.com/rustls/rustls/blob/cb9a749ec8476cd0154468b247038451fb86f4a2/rustls-util/src/stream.rs#L17-L23)) and owning `StreamOwned<C, T>` ([L158-L164](https://github.com/rustls/rustls/blob/cb9a749ec8476cd0154468b247038451fb86f4a2/rustls-util/src/stream.rs#L158-L164)). Socket field: `pub sock: T` with `T: Read + Write`. TLS `Connection` is held `&mut`.
- IO is via `impl Read for Stream` / `impl Write for Stream`, both requiring `&mut self`.
- Pattern: **(δ)**.

## Authority

- **RFC 3128 — I/O Safety** ([text/3128-io-safety.md](https://github.com/rust-lang/rfcs/blob/master/text/3128-io-safety.md)): `OwnedFd`/`BorrowedFd` rules; owning types should combine `AsFd` + `Drop`-close.
- **Rust API Guidelines** ([api-guidelines](https://rust-lang.github.io/api-guidelines/)) has no dedicated `OwnedFd` section as of 2026-05-14; closest is C-RAII.

## Verdict

Of the 7 libraries surveyed, **3 use `&mut self` (δ)** — redis-rs, rust-postgres sync, rustls. **2 use a background task (ε)** — lapin, tokio-postgres async. **1 uses interior mutability (γ)** — zbus, and only because it has split read/write halves for async dispatch. **2 are C-FFI** — dbus-rs, rust-systemd. **Zero use the `impl Read for &UnixStream` pattern (β)** that youki's Fix B leans on, and **zero use `OwnedFd` + raw syscalls (α)** that Fix A uses. The pattern is clear: when a pure-Rust library owns the socket directly for sync request/reply, it takes `&mut self` and the field is a stdlib type (`UnixStream`/`TcpStream`).

**Recommendation: ship Fix B, but flip `send_message` and `receive_complete_response` to `&mut self`.** youki's `DbusConnection` is sync, single-request-at-a-time, and owns the socket directly — exactly the shape redis-rs, rust-postgres sync, and rustls model with **(δ)**. The `impl Read for &UnixStream` trick in current Fix B is real but stylistically lonely; no surveyed library uses it for a long-lived connection. Cost: one `&mut` per call site in `manager.rs`. If `&mut self` is a non-starter for API-compat reasons, Fix A (minimal `OwnedFd`) is the safer second choice — smallest diff, behavior-preserving — even though no surveyed lib uses it.

**Honest caveat**: no surveyed library matches youki's current "sync, raw syscalls, `&self`" shape. That unusualness is itself the signal — it's exactly what made the fd-leak easy to introduce.
