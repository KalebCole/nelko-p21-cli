use crate::contract::{sha256, terminal_safe, Failure, Result};
use crate::replies::Response;
use serde_json::{json, Value};
use std::collections::{hash_map::Entry, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::mem::MaybeUninit;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::{FileTypeExt, OpenOptionsExt};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const POLL_INTERVAL: Duration = Duration::from_millis(250);
const TRAILING_GRACE: Duration = Duration::from_millis(300);
const REPLY_LIMIT: usize = 256;
// Linux RFCOMM is a stream, and the kernel segments writes for the negotiated MTU.
const WRITE_CHUNK: usize = 127;

pub struct Device {
    name: String,
    id: String,
    original_name: String,
    address: String,
}

impl Device {
    fn discovered(name: &str, address: String) -> Self {
        let mut safe_name = name.to_owned();
        for (start, _) in name.to_ascii_lowercase().rmatch_indices(address.as_str()) {
            safe_name.replace_range(start..start + address.len(), "[redacted]");
        }
        Self {
            name: terminal_safe(&safe_name),
            id: sha256(address.as_bytes())[..8].to_owned(),
            original_name: name.to_owned(),
            address,
        }
    }

    fn serial(path: &str) -> Self {
        Self {
            name: "RFCOMM serial".into(),
            id: sha256(path.as_bytes())[..8].to_owned(),
            original_name: String::new(),
            address: String::new(),
        }
    }

    pub fn fields(&self) -> Value {
        json!({"name": self.name, "id": self.id})
    }

    pub fn description(&self) -> String {
        format!("{} ({})", self.name, self.id)
    }

    fn is_p21(&self) -> bool {
        let name = self.name.to_lowercase();
        name.starts_with("p21") || name.contains("nelko")
    }

    fn matches(&self, selector: &str) -> bool {
        self.original_name.to_lowercase() == selector.to_lowercase()
            || self.id.eq_ignore_ascii_case(selector)
            || normalized(selector).is_some_and(|s| s == self.address)
    }
}

fn normalized(address: &str) -> Option<String> {
    let compact = address.replace([':', '-'], "").to_ascii_lowercase();
    (compact.len() == 12 && compact.bytes().all(|b| b.is_ascii_hexdigit())).then_some(compact)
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

fn parse_devices(output: &str) -> impl Iterator<Item = Device> + '_ {
    output.lines().filter_map(|line| {
        let (address, name) = line.strip_prefix("Device ")?.split_once(' ')?;
        Some(Device::discovered(name.trim(), normalized(address)?))
    })
}

fn known_devices() -> Vec<Device> {
    if !adapter_available() {
        return Vec::new();
    }
    discover(|args| {
        let output = Command::new("bluetoothctl")
            .args(["--timeout", "2"])
            .args(args)
            .env("LC_ALL", "C")
            .env("NO_COLOR", "1")
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
            .ok()?;
        output
            .status
            .success()
            .then(|| String::from_utf8_lossy(&output.stdout).into_owned())
    })
}

fn discover(mut list: impl FnMut(&[&str]) -> Option<String>) -> Vec<Device> {
    // The unfiltered list includes unbonded devices still known to BlueZ.
    let known = list(&["devices"])
        .or_else(|| list(&["devices", "Paired"]))
        .or_else(|| list(&["paired-devices"]));
    let connected = list(&["devices", "Connected"]);
    let mut by_address: HashMap<_, Device> = HashMap::new();
    for output in [&known, &connected].into_iter().flatten() {
        for device in parse_devices(output) {
            match by_address.entry(device.address.clone()) {
                Entry::Vacant(entry) => {
                    entry.insert(device);
                }
                // Prefer a printer name if only one listing has resolved it.
                Entry::Occupied(mut entry) if !entry.get().is_p21() && device.is_p21() => {
                    entry.insert(device);
                }
                Entry::Occupied(_) => {}
            }
        }
    }
    let mut devices: Vec<_> = by_address.into_values().collect();
    devices.sort_by_cached_key(|d| (d.name.to_lowercase(), d.id.clone()));
    devices
}

pub fn candidates() -> Vec<Device> {
    known_devices().into_iter().filter(Device::is_p21).collect()
}

fn select(all: Vec<Device>, selector: Option<&str>) -> Result<Device> {
    let selected: Vec<_> = all
        .iter()
        .filter(|d| selector.is_none_or(|s| d.matches(s)))
        .collect();
    let matches: Vec<_> = selected.iter().copied().filter(|d| d.is_p21()).collect();
    let Some(target) = matches.first() else {
        return Err(if selector.is_some() && !selected.is_empty() {
            Failure::new(
                "unsupported_target",
                "The selected Bluetooth device is not named P21 or Nelko.",
            )
        } else {
            Failure::new("device_not_found", "No matching known P21 was found.").retryable()
        });
    };
    if matches.len() != 1 || all.iter().filter(|d| d.id == target.id).count() != 1 {
        return Err(Failure::new(
            "device_ambiguous",
            "More than one known device matches the selection.",
        )
        .with_details(
            json!({"candidates": matches.iter().map(|d| d.fields()).collect::<Vec<_>>()}),
        ));
    }
    let id = target.id.clone();
    all.into_iter()
        .find(|d| d.id == id)
        .ok_or_else(|| Failure::new("internal", "Device selection failed."))
}

pub fn connect(
    selector: Option<&str>,
    confirmed: bool,
    timeout: Duration,
) -> Result<(Device, Stream)> {
    if !confirmed {
        return Err(Failure::new(
            "confirmation_required",
            "Opening Bluetooth requires --yes.",
        ));
    }
    let path = selector.filter(|s| Path::new(s).is_absolute());
    let device = if let Some(path) = path {
        Device::serial(path)
    } else {
        if !adapter_available() {
            return Err(Failure::new(
                "unsupported_target",
                "No Bluetooth transport is available on this platform.",
            ));
        }
        select(known_devices(), selector)?
    };
    let deadline = Instant::now() + timeout;
    for attempt in 1..=3 {
        let opened = match path {
            Some(path) => Stream::tty(path),
            None => rfcomm::open(&device.address, deadline),
        };
        match opened {
            Ok(session) => return Ok((device, session)),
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
    original_tty: Option<libc::termios>,
}

impl Stream {
    fn tty(path: &str) -> io::Result<Self> {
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
            original_tty: Some(original),
        })
    }
}

impl Drop for Stream {
    fn drop(&mut self) {
        if let Some(original) = &self.original_tty {
            // SAFETY: The file is still open while restoring its termios.
            unsafe { libc::tcsetattr(self.file.as_raw_fd(), libc::TCSANOW, original) };
        }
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
            Ok(_) => return Ok(()), // Let the caller read, write, or check SO_ERROR on hangup/error.
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
}

#[cfg(target_os = "linux")]
mod rfcomm {
    use super::*;
    use std::mem::size_of;
    use std::os::fd::FromRawFd;

    const BTPROTO_RFCOMM: libc::c_int = 3;

    #[repr(C)]
    struct SockaddrRc {
        family: libc::sa_family_t,
        address: [u8; 6],
        channel: u8,
        padding: u8,
    }

    pub(super) fn open(address: &str, deadline: Instant) -> io::Result<Stream> {
        let mut target = SockaddrRc {
            family: libc::AF_BLUETOOTH as libc::sa_family_t,
            address: [0; 6],
            channel: 1,
            padding: 0,
        };
        for (index, octet) in target.address.iter_mut().rev().enumerate() {
            *octet = u8::from_str_radix(&address[2 * index..2 * index + 2], 16)
                .map_err(|_| io::ErrorKind::InvalidInput)?;
        }
        // SAFETY: socket returns a new descriptor on success; File takes sole ownership.
        let file = unsafe {
            let fd = cvt(libc::socket(
                libc::AF_BLUETOOTH,
                libc::SOCK_STREAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
                BTPROTO_RFCOMM,
            ))?;
            File::from_raw_fd(fd)
        };
        let fd = file.as_raw_fd();
        // SAFETY: target has the Linux sockaddr_rc layout and lives for the call.
        let connected = cvt(unsafe {
            libc::connect(
                fd,
                std::ptr::from_ref(&target).cast(),
                size_of::<SockaddrRc>() as libc::socklen_t,
            )
        });
        if let Err(e) = connected {
            if !matches!(e.raw_os_error(), Some(libc::EINPROGRESS | libc::EINTR)) {
                return Err(e);
            }
            wait(fd, libc::POLLOUT, deadline)?;
            let mut error: libc::c_int = 0;
            let mut length = size_of::<libc::c_int>() as libc::socklen_t;
            // SAFETY: Both out pointers are valid and length covers the error integer.
            cvt(unsafe {
                libc::getsockopt(
                    fd,
                    libc::SOL_SOCKET,
                    libc::SO_ERROR,
                    std::ptr::from_mut(&mut error).cast(),
                    &mut length,
                )
            })?;
            if error != 0 {
                return Err(io::Error::from_raw_os_error(error));
            }
        }
        Ok(Stream {
            file,
            original_tty: None,
        })
    }
}

// Offline commands and pseudo-terminal tests can also run on macOS.
#[cfg(not(target_os = "linux"))]
mod rfcomm {
    use super::*;
    pub(super) fn open(_address: &str, _deadline: Instant) -> io::Result<Stream> {
        Err(io::ErrorKind::Unsupported.into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::contract::{hex, sanitize_json};

    fn bluetoothctl_fixture(template: &str) -> String {
        // Assemble reserved test addresses at runtime so the privacy guard stays strict.
        (1..=4).fold(template.to_owned(), |output, last| {
            let address = [0, 0, 0, 0, 0, last].map(|b| format!("{b:02X}")).join(":");
            output.replace(&format!("@{last}@"), &address)
        })
    }

    #[test]
    fn discovers_bonded_known_and_connected_printers_once() {
        let devices = discover(|args| {
            let template = match args {
                ["devices", "Paired"] => include_str!("../fixtures/bluetoothctl/paired.txt"),
                ["devices"] => include_str!("../fixtures/bluetoothctl/known.txt"),
                ["devices", "Connected"] => include_str!("../fixtures/bluetoothctl/connected.txt"),
                _ => return None,
            };
            Some(bluetoothctl_fixture(template))
        });
        assert_eq!(
            devices
                .iter()
                .filter(|device| device.is_p21())
                .map(|device| device.name.as_str())
                .collect::<Vec<_>>(),
            ["Nelko Connected", "P21 Bonded", "P21 Unbonded"]
        );
        let printer = select(devices, Some("p21 unbonded")).unwrap();
        assert_eq!(printer.name, "P21 Unbonded");
    }

    #[test]
    fn falls_back_to_legacy_paired_listing_if_unfiltered_listing_fails() {
        let devices = discover(|args| match args {
            ["paired-devices"] => Some(bluetoothctl_fixture(include_str!(
                "../fixtures/bluetoothctl/paired.txt"
            ))),
            _ => None,
        });
        assert_eq!(select(devices, None).unwrap().name, "P21 Bonded");
    }

    #[test]
    fn discovery_redacts_names_and_matches_address_or_opaque_id() {
        let octets = [2, 34, 79, 143, 180, 218];
        let address = octets
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<Vec<_>>()
            .join(":");
        let text = format!("Device {address} P21 {address} f{}f\n", hex(&octets));
        let target = select(parse_devices(&text).collect(), Some(&address)).unwrap();
        assert_eq!(target.name, "P21 [redacted] f[redacted]f");
        let id = target.id;
        assert_eq!(
            select(parse_devices(&text).collect(), Some(&id))
                .unwrap()
                .id,
            id
        );
        let mut reply = json!({"result":[hex(&octets)]});
        sanitize_json(&mut reply);
        assert_eq!(reply, json!({"result":["[redacted]"]}));
    }

    #[test]
    fn rejects_non_printer_or_ambiguous_selection() {
        let address = hex(&[2, 34, 79, 143, 180, 218]);
        let other = hex(&[2, 34, 79, 143, 180, 219]);
        let paired = format!("Device {address} P21\nDevice {other} Keyboard\n");
        assert_eq!(
            select(parse_devices(&paired).collect(), Some("Keyboard"))
                .err()
                .unwrap()
                .code,
            "unsupported_target"
        );
        let doubled = format!("{paired}Device {other} Nelko\n");
        assert_eq!(
            select(parse_devices(&doubled).collect(), None)
                .err()
                .unwrap()
                .code,
            "device_ambiguous"
        );
    }
}
