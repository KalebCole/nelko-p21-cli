use crate::contract::{Failure, Result};
use crate::raster::{Bitmap, Job, PNG_LIMIT};
use serde_json::Value;
use std::fs::OpenOptions;
use std::io::{self, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Component, Path, PathBuf};

pub enum Label {
    Png(PathBuf),
    Text(Vec<String>),
}

impl Label {
    pub fn render(&self) -> Result<Bitmap> {
        match self {
            Self::Text(lines) => Bitmap::from_text(lines),
            Self::Png(path) => {
                Bitmap::from_png(&read_bounded(path, PNG_LIMIT, "png_invalid", "PNG")?)
            }
        }
    }
}

pub fn valid_path(path: &str) -> bool {
    !path.is_empty() && !path.contains('\0')
}

pub fn absolute(path: &Path) -> Result<PathBuf> {
    let full = std::path::absolute(path)
        .map_err(|_| Failure::invalid("Could not resolve the input or output path."))?;
    let mut normalized = PathBuf::new();
    for component in full.components() {
        match component {
            Component::ParentDir => {
                normalized.pop();
            }
            other => normalized.push(other),
        }
    }
    Ok(normalized)
}

fn read_bounded(path: &Path, limit: usize, code: &'static str, kind: &str) -> Result<Vec<u8>> {
    let open_error = || Failure::new(code, format!("Could not open the {kind} file."));
    let not_regular = || Failure::new(code, format!("The {kind} input must be a regular file."));
    // Reject devices before opening: merely opening a bound tty can connect.
    if !std::fs::metadata(path).map_err(|_| open_error())?.is_file() {
        return Err(not_regular());
    }
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_CLOEXEC | libc::O_NOCTTY)
        .open(path)
        .map_err(|_| open_error())?;
    let info = file.metadata().map_err(|_| not_regular())?;
    if !info.is_file() {
        return Err(not_regular());
    }
    let too_large = || Failure::new(code, format!("The {kind} file exceeds its byte limit."));
    if info.len() > limit as u64 {
        return Err(too_large());
    }
    let mut bytes = Vec::new();
    file.take(limit as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| Failure::new(code, format!("Could not read the {kind} file.")))?;
    if bytes.len() > limit {
        return Err(too_large());
    }
    Ok(bytes)
}

pub fn write_new(path: &Path, bytes: &[u8], code: &'static str) -> Result<()> {
    let failed = || Failure::new(code, "Could not write a new output file.");
    let dir = path.parent().ok_or_else(failed)?;
    let mut stage = tempfile::Builder::new()
        .prefix(".nelko-p21-")
        .tempfile_in(dir)
        .map_err(|_| failed())?;
    stage.write_all(bytes).map_err(|_| failed())?;
    stage.persist_noclobber(path).map_err(|e| {
        if e.error.kind() == io::ErrorKind::AlreadyExists {
            Failure::new("output_conflict", "The output path already exists.")
        } else {
            failed()
        }
    })?;
    Ok(())
}

pub fn prepare_batch(path: &Path, maximum: usize, index: &mut usize) -> Result<Vec<Job>> {
    let data = read_bounded(path, 1_048_576, "invalid_request", "batch")?;
    let input = std::str::from_utf8(&data)
        .ok()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| Failure::invalid("Expected a nonempty UTF-8 NDJSON batch file."))?;
    let mut jobs = Vec::new();
    for record in input.split_terminator('\n') {
        *index = jobs.len() + 1;
        if *index > maximum {
            return Err(Failure::invalid(
                "Batch exceeds the configured job count limit.",
            ));
        }
        let wrong_object = || {
            Failure::invalid(
                "Each NDJSON line must be an object with exactly one png or text field.",
            )
        };
        if record.len() > 16_384 {
            return Err(wrong_object());
        }
        let value: Value = serde_json::from_str(record).map_err(|_| wrong_object())?;
        let object = value
            .as_object()
            .filter(|o| o.len() == 1)
            .ok_or_else(wrong_object)?;
        let wrong_fields =
            || Failure::invalid("Each NDJSON line needs a png path or an array of text lines.");
        let label = if let Some(png) = object
            .get("png")
            .and_then(Value::as_str)
            .filter(|s| valid_path(s))
        {
            Label::Png(path.with_file_name(png))
        } else if let Some(lines) = object.get("text").and_then(Value::as_array) {
            Label::Text(
                lines
                    .iter()
                    .map(|line| line.as_str().map(str::to_owned).ok_or_else(wrong_fields))
                    .collect::<Result<Vec<_>>>()?,
            )
        } else {
            return Err(wrong_fields());
        };
        jobs.push(Job::new(label.render()?));
    }
    if jobs.is_empty() {
        return Err(Failure::invalid("The batch has no requests."));
    }
    Ok(jobs)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::sync::atomic::{AtomicUsize, Ordering};

    static NEXT: AtomicUsize = AtomicUsize::new(0);

    struct Dir(PathBuf);
    impl Dir {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!("nelko-files-test-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
            fs::create_dir(&path).unwrap();
            Self(path)
        }
        fn path(&self) -> &Path { &self.0 }
    }
    impl Drop for Dir { fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); } }

    #[test] fn valid_path_rules() { assert!(!valid_path("")); assert!(!valid_path("a\0b")); assert!(valid_path("a/b")); }
    #[test] fn absolute_resolves_and_normalizes() {
        let p = absolute(Path::new("a/../b")).unwrap();
        assert!(p.is_absolute());
        assert!(p.ends_with("b"));
    }
    #[test] fn write_new_creates_bytes() {
        let d=Dir::new(); let p=d.path().join("out");
        write_new(&p,b"synthetic","write_failed").unwrap();
        assert_eq!(fs::read(p).unwrap(), b"synthetic");
    }
    #[test] fn write_new_conflict_preserves_file_and_cleans_stage() {
        let d=Dir::new(); let p=d.path().join("out"); fs::write(&p,b"prior").unwrap();
        assert_eq!(write_new(&p,b"new","write_failed").unwrap_err().code,"output_conflict");
        assert_eq!(fs::read(&p).unwrap(), b"prior");
        assert_eq!(fs::read_dir(d.path()).unwrap().count(),1);
    }
    fn batch(data:&[u8], max:usize)->Result<Vec<Job>> { let d=Dir::new(); let p=d.path().join("batch.ndjson"); fs::write(&p,data).unwrap(); prepare_batch(&p,max,&mut 0) }
    #[test] fn batch_text_png_crlf_and_relative_png() {
        let d=Dir::new();
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("../contract/fixtures/label.png");
        fs::copy(fixture, d.path().join("img.png")).unwrap();
        let p=d.path().join("batch"); fs::write(&p,b"{\"text\":[\"hi\"]}\r\n{\"png\":\"img.png\"}\r\n").unwrap();
        assert_eq!(prepare_batch(&p,2,&mut 0).unwrap().len(), 2);
    }
    #[test] fn batch_empty_rejected() {
        let err = batch(b"",2).err().expect("expected an error");
        assert_eq!(err.code,"invalid_request");
        assert!(err.message.contains("nonempty UTF-8 NDJSON"));
    }
    #[test] fn batch_non_utf8_rejected() {
        let err = batch(b"\xff",2).err().expect("expected an error");
        assert!(err.message.contains("nonempty UTF-8 NDJSON"));
    }
    #[test] fn batch_blank_line_rejected() {
        let err = batch(b"{\"text\":[\"hi\"]}\n\n{\"text\":[\"hi\"]}\n",3).err().expect("expected an error");
        assert!(err.message.contains("NDJSON line must be an object"));
    }
    #[test] fn batch_non_object_rejected() {
        let err = batch(b"[]\n",2).err().expect("expected an error");
        assert!(err.message.contains("NDJSON line must be an object"));
    }
    #[test] fn batch_two_fields_rejected() {
        let err = batch(b"{\"text\":[\"hi\"],\"png\":\"x\"}\n",2).err().expect("expected an error");
        assert!(err.message.contains("exactly one png or text field"));
    }
    #[test] fn batch_bad_text_rejected() {
        let err = batch(b"{\"text\":[1]}\n",2).err().expect("expected an error");
        assert!(err.message.contains("array of text lines"));
    }
    #[test] fn batch_long_record_rejected() {
        let mut x=vec![b' ';16385]; x.push(b'\n');
        let err = batch(&x,2).err().expect("expected an error");
        assert!(err.message.contains("NDJSON line must be an object"));
    }
    #[test] fn batch_over_max_rejected() {
        let err = batch(b"{\"text\":[\"hi\"]}\n{\"text\":[\"hi\"]}\n",1).err().expect("expected an error");
        assert!(err.message.contains("job count limit"));
    }
    #[test] fn batch_missing_png_rejected() {
        let err = batch(b"{\"png\":\"missing.png\"}\n",2).err().expect("expected an error");
        assert!(err.message.contains("Could not open the PNG file"));
    }
}
