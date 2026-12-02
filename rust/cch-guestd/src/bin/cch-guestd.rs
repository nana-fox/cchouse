#[cfg(target_os = "linux")]
fn main() -> std::io::Result<()> {
    cch_guestd::run()
}

#[cfg(not(target_os = "linux"))]
fn main() {
    eprintln!("cch-guestd requires Linux with AF_VSOCK");
    std::process::exit(1);
}
