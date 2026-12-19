mod cli;
mod contract;
mod files;
mod protocol;
mod raster;
mod replies;
mod transport;

#[cfg(test)]
mod shared_tests;
#[cfg(test)] mod contract_tests;

use std::io::{self, IsTerminal, Write};
use std::path::Path;
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<_> = std::env::args_os()
        .skip(1)
        .map(|arg| arg.to_string_lossy().into_owned())
        .collect();
    let env_device = std::env::var("NELKO_P21_DEVICE").ok();
    let reply = cli::run(
        &args,
        env_device.as_deref(),
        Path::new("/dev"),
        io::stdout().is_terminal(),
        io::stderr().is_terminal(),
    );
    let _ = io::stdout().lock().write_all(reply.stdout.as_bytes());
    let _ = io::stderr().lock().write_all(reply.stderr.as_bytes());
    ExitCode::from(reply.exit)
}
