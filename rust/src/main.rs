#[cfg(target_os = "macos")]
mod cli;
#[cfg(not(target_os = "macos"))]
#[path = "portable_cli.rs"]
mod cli;

fn main() {
    cli::main()
}
