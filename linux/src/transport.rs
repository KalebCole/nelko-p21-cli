use crate::contract::{sha256, Failure, Result};
use crate::replies::Response;
use serde_json::{json, Value};
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::mem::MaybeUninit;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::{FileTypeExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const POLL_INTERVAL: Duration = Duration::from_millis(250);
const TRAILING_GRACE: Duration = Duration::from_millis(300);
const REPLY_LIMIT: usize = 256;
// Linux RFCOMM is a stream, and the kernel segments writes for the negotiated MTU.
const WRITE_CHUNK: usize = 127;

pub const DEFAULT_NODE: &str = "rfcomm0";

pub struct Device {
    id: String,
}

impl Device {
    fn serial(path: &Path) -> Self {
        Self {
            id: sha256(path.as_os_str().as_encoded_bytes())[..8].to_owned(),
        }
    }

    pub fn fields(&self) -> Value {
        json!({"name": "RFCOMM serial", "id": self.id})
    }

    pub fn description(&self) -> String {
        format!("RFCOMM serial ({})", self.id)
    }
}

pub struct SerialNode {
    path: PathBuf,
    pub usable: bool,
}

impl SerialNode {
    pub fn fields(&self) -> Value {
        let device = Device::serial(&self.path);
        json!({
            "name": "RFCOMM serial", "id": device.id,
            "path": self.path, "usable": self.usable,
        })
    }

    pub fn description(&self) -> String {
        let state = if self.usable { "usable" } else { "unusable" };
        format!("{} ({state})", self.path.display())
    }
}

pub fn adapter_available() -> bool {
    fs::read_dir("/sys/class/bluetooth")
        .ok()
        .is_some_and(|entries| {
            entries.flatten().any(|e| {
                e.file_name()
                    .to_str()
                    .and_then(|n| n.strip_prefix("hci"))
                    .is_some_and(|index| {
                        !index.is_empty() && index.bytes().all(|b| b.is_ascii_digit())
                    })
            })
        })
}

pub fn serial_nodes(root: &Path) -> Vec<SerialNode> {
    let mut nodes: Vec<_> = fs::read_dir(root)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|entry| {
            entry.file_name().to_str().is_some_and(|name| {
                name.strip_prefix("rfcomm").is_some_and(|index| {
                    !index.is_empty() && index.bytes().all(|b| b.is_ascii_digit())
                })
            })
        })
        .filter_map(|entry| {
            let path = entry.path();
            let metadata = fs::metadata(&path).ok()?;
            let usable = metadata.file_type().is_char_device() && has_serial_access(&path);
            Some(SerialNode { path, usable })
        })
        .collect();
    nodes.sort_unstable_by(|a, b| a.path.cmp(&b.path));
    nodes
}

fn has_serial_access(path: &Path) -> bool {
    // Opening a bound tty can initiate a Bluetooth connection. Check permissions without opening it.
    let Ok(path) = CString::new(path.as_os_str().as_encoded_bytes()) else {
        return false;
    };
    // SAFETY: path is a live, NUL-terminated path.
    unsafe { libc::access(path.as_ptr(), libc::R_OK | libc::W_OK) == 0 }
}

pub fn connect(
    root: &Path,
    explicit_path: Option<&Path>,
    confirmed: bool,
    timeout: Duration,
) -> Result<(Device, Stream)> {
    if !confirmed {
        return Err(Failure::new(
            "confirmation_required",
            "Opening Bluetooth requires --yes.",
        ));
    }
    let default_path;
    let path = match explicit_path {
        Some(path) => path,
        None => {
            default_path = root.join(DEFAULT_NODE);
            if matches!(default_path.try_exists(), Ok(false)) {
                return Err(Failure::new(
                    "device_not_found",
                    "The default RFCOMM device /dev/rfcomm0 is missing.",
                ));
            }
            &default_path
        }
    };
    let deadline = Instant::now() + timeout;
    for attempt in 1..=3 {
        match Stream::tty(path) {
            Ok(session) => return Ok((Device::serial(path), session)),
            Err(e)
                if matches!(
                    e.raw_os_error(),
                    Some(libc::EBUSY | libc::EAGAIN | libc::EALREADY)
                ) =>
            {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if attempt == 3 || remaining <= POLL_INTERVAL {
                    return Err(
                        Failure::new("transport_busy", "The Bluetooth transport is busy.")
                            .retryable(),
                    );
                }
                std::thread::sleep(POLL_INTERVAL);
            }
            Err(_) => {
                return Err(Failure::new(
                    "transport_open_failed",
                    "Could not open a Bluetooth session.",
                )
                .retryable())
            }
        }
    }
    Err(Failure::new("internal", "Open loop exited unexpectedly."))
}

pub trait Session {
    fn mtu(&self) -> usize;
    fn write(&mut self, bytes: &[u8]) -> io::Result<()>;
    fn response(&mut self, deadline: Instant) -> Response;
}

pub struct Stream {
    file: File,
    original_tty: libc::termios,
}

impl Stream {
    fn tty(path: &Path) -> io::Result<Self> {
        if !fs::metadata(path)?.file_type().is_char_device() {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        // A blocking open lets a bound RFCOMM tty wait for its link to connect.
        // Switch to nonblocking IO before sending any bytes.
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_NOCTTY | libc::O_CLOEXEC)
            .open(path)?;
        let fd = file.as_raw_fd();
        // SAFETY: fd is owned by file; tcgetattr initializes original on success.
        let original = unsafe {
            let mut original = MaybeUninit::uninit();
            cvt(libc::tcgetattr(fd, original.as_mut_ptr()))?;
            cvt(libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB))?;
            let flags = cvt(libc::fcntl(fd, libc::F_GETFL))?;
            cvt(libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK))?;
            let original = original.assume_init();
            let mut raw = original;
            libc::cfmakeraw(&mut raw);
            raw.c_iflag &= !(libc::IXOFF | libc::IXANY);
            raw.c_cflag = (raw.c_cflag | libc::CLOCAL | libc::CREAD) & !libc::CRTSCTS;
            cvt(libc::tcsetattr(fd, libc::TCSANOW, &raw))?;
            original
        };
        Ok(Self {
            file,
            original_tty: original,
        })
    }
}

impl Drop for Stream {
    fn drop(&mut self) {
        // SAFETY: The file is still open while restoring its termios.
        unsafe { libc::tcsetattr(self.file.as_raw_fd(), libc::TCSANOW, &self.original_tty) };
    }
}

impl Session for Stream {
    fn mtu(&self) -> usize {
        WRITE_CHUNK
    }

    fn write(&mut self, mut bytes: &[u8]) -> io::Result<()> {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !bytes.is_empty() {
            wait(self.file.as_raw_fd(), libc::POLLOUT, deadline)?;
            match self.file.write(bytes) {
                Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(n) => bytes = &bytes[n..],
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                    ) => {}
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    fn response(&mut self, deadline: Instant) -> Response {
        let mut reply = Response::default();
        let mut end = deadline;
        let mut buffer = [0; REPLY_LIMIT + 1];
        while wait(self.file.as_raw_fd(), libc::POLLIN, end).is_ok() {
            let remaining = buffer.len() - reply.bytes.len();
            match self.file.read(&mut buffer[..remaining]) {
                Ok(0) => break,
                Ok(n) => {
                    if reply.bytes.is_empty() {
                        end = deadline.min(Instant::now()) + TRAILING_GRACE;
                    }
                    reply.bytes.extend_from_slice(&buffer[..n]);
                    if reply.bytes.len() > REPLY_LIMIT {
                        reply.bytes.truncate(REPLY_LIMIT);
                        reply.truncated = true;
                        break;
                    }
                }
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                    ) => {}
                Err(_) => break,
            }
        }
        reply
    }
}

fn cvt(value: libc::c_int) -> io::Result<libc::c_int> {
    if value < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(value)
    }
}

fn wait(fd: RawFd, event: libc::c_short, deadline: Instant) -> io::Result<()> {
    let mut descriptor = libc::pollfd {
        fd,
        events: event,
        revents: 0,
    };
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(io::ErrorKind::TimedOut.into());
        }
        let millis = remaining.as_millis().max(1).min(i32::MAX as u128) as i32;
        // SAFETY: descriptor points to one initialized pollfd.
        match cvt(unsafe { libc::poll(&mut descriptor, 1, millis) }) {
            Ok(0) => continue,
            Ok(_) => return Ok(()), // Let the caller read or write on hangup/error.
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn serial_nodes_filters_sorts_and_marks_regular_files_unusable() {
        let dir = tempfile::tempdir().unwrap();
        for name in ["rfcomm2", "rfcomm0", "rfcomm", "rfcommX", "rfcomm1a", "other"] {
            fs::write(dir.path().join(name), b"").unwrap();
        }
        let nodes = serial_nodes(dir.path());
        assert_eq!(nodes.len(), 2);
        assert!(nodes[0].path.ends_with("rfcomm0"));
        assert!(nodes[1].path.ends_with("rfcomm2"));
        assert!(nodes.iter().all(|node| !node.usable));
        assert!(serial_nodes(&dir.path().join("missing")).is_empty());
    }

    #[test]
    fn connect_reports_confirmation_missing_and_open_errors() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("rfcomm0");
        let err = connect(dir.path(), Some(&path), false, Duration::ZERO).err().expect("expected error");
        assert_eq!(err.code, "confirmation_required");
        let err = connect(dir.path(), None, true, Duration::ZERO).err().expect("expected error");
        assert_eq!(err.code, "device_not_found");
        fs::write(&path, b"").unwrap();
        let err = connect(dir.path(), Some(&path), true, Duration::ZERO).err().expect("expected error");
        assert_eq!(err.code, "transport_open_failed");
        assert!(err.retryable);
    }

    #[test]
    fn cvt_maps_negative_to_error_and_nonnegative_to_success() {
        assert!(cvt(-1).is_err());
        assert_eq!(cvt(7).unwrap(), 7);
    }
}
