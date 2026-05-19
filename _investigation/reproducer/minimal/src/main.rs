// Mimics youki/crates/libcgroups/src/systemd/dbus_native/dbus.rs:133-134
// at commit b44fe0a3 (latest main, 2026-05-14).
use std::fs;
use std::mem::ManuallyDrop;
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;

fn fd_count() -> usize {
    fs::read_dir("/proc/self/fd").map(|d| d.count()).unwrap_or(0)
}

fn main() {
    let baseline = fd_count();
    println!("baseline fds: {baseline}");

    for i in 0..400 {
        let socket = ManuallyDrop::new(
            UnixStream::connect("/run/dbus/system_bus_socket").unwrap(),
        );
        let _raw: i32 = socket.as_raw_fd();
        // socket drops here. ManuallyDrop suppresses close. fd leaks.

        if i % 32 == 0 || i == 399 {
            println!("iter={i:4}  fds={:4}  delta={:+}",
                fd_count(), fd_count() as i64 - baseline as i64);
        }
    }
    println!("final fds: {} (delta {})",
        fd_count(), fd_count() - baseline);
}
