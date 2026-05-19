// Calls libcgroups::systemd::manager::Manager::new in a loop.
// Each call internally invokes DbusConnection::new_system which leaks one fd.
use std::fs;
use std::path::PathBuf;

fn fd_count() -> usize {
    fs::read_dir("/proc/self/fd").map(|d| d.count()).unwrap_or(0)
}

fn main() {
    let baseline = fd_count();
    println!("baseline fds: {baseline}");

    for i in 0..400 {
        let _ = libcgroups::systemd::manager::Manager::new(
            PathBuf::from("/sys/fs/cgroup"),
            PathBuf::from("system.slice:repro:test"),
            "repro-test".to_string(),
            true,
        );

        if i % 16 == 0 || i == 399 {
            println!("iter={i:4}  fds={:4}  delta={:+}",
                fd_count(), fd_count() as i64 - baseline as i64);
        }
    }
    println!("final fds: {} (delta {})",
        fd_count(), fd_count() - baseline);
}
