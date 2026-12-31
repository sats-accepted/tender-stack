//! Spec: specs/deployment-and-bootstrap.md: thin effectful shell running `ldk-server-cli` and writing `last-run.json`.

use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, ErrorKind, Write as _};
use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};
use std::os::unix::process::ExitStatusExt as _;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tender_stack_core::json::JsonValue;

use crate::Error;
use crate::model::{exit_may_have_broadcast, select_error_line};

/// Leaves 5 s headroom under systemd's `TimeoutStartSec = "30s"`.
pub const TIMEOUT_SECS: u64 = 25;
const EXCERPT: usize = 200;

// Linux's values, which differ by architecture: include/uapi/asm-generic/fcntl.h and
// arch/arm64/include/uapi/asm/fcntl.h.
#[cfg(target_arch = "x86_64")]
const O_NOFOLLOW: i32 = 0o400_000;
#[cfg(target_arch = "aarch64")]
const O_NOFOLLOW: i32 = 0o100_000;
#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
compile_error!("O_NOFOLLOW is not known for this architecture: add its value");
const ELOOP: i32 = 40;

fn excerpt(text: &str) -> String {
    text.chars().take(EXCERPT).collect()
}

enum Stream {
    Out,
    Err,
}

fn drain(
    pipe: Option<impl io::Read + Send + 'static>,
    stream: Stream,
    done: mpsc::Sender<(Stream, io::Result<Vec<u8>>)>,
) {
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let read = match pipe {
            Some(mut pipe) => pipe.read_to_end(&mut bytes).map(|_| bytes),
            None => Ok(bytes),
        };
        let _ = done.send((stream, read));
    });
}

struct Captured {
    status: ExitStatus,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
}

fn capture(
    child: &mut Child,
    until: Instant,
    cli: &Path,
    timeout_secs: u64,
    may_have_broadcast: bool,
) -> Result<Captured, Error> {
    let io_error = |e: io::Error| Error::CliIo {
        cli: cli.to_owned(),
        cause: e.to_string(),
        may_have_broadcast,
    };
    let timed_out = || Error::CliTimedOut {
        cli: cli.to_owned(),
        timeout_secs,
        may_have_broadcast,
    };
    let (done, drained) = mpsc::channel();
    drain(child.stdout.take(), Stream::Out, done.clone());
    drain(child.stderr.take(), Stream::Err, done);
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    for _ in 0..2 {
        let left = until.saturating_duration_since(Instant::now());
        match drained.recv_timeout(left).map_err(|_| timed_out())? {
            (Stream::Out, read) => stdout = read.map_err(io_error)?,
            (Stream::Err, read) => stderr = read.map_err(io_error)?,
        }
    }
    loop {
        if let Some(status) = child.try_wait().map_err(io_error)? {
            return Ok(Captured {
                status,
                stdout,
                stderr,
            });
        }
        if Instant::now() >= until {
            return Err(timed_out());
        }
        thread::sleep(Duration::from_millis(5));
    }
}

pub(crate) fn run_within(
    cli: &Path,
    args: &[OsString],
    deadline: Duration,
    timeout_secs: u64,
    may_have_broadcast: bool,
) -> Result<String, Error> {
    let mut child = Command::new(cli)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| Error::CliSpawn {
            cli: cli.to_owned(),
            cause: e.to_string(),
        })?;
    let captured = capture(
        &mut child,
        Instant::now() + deadline,
        cli,
        timeout_secs,
        may_have_broadcast,
    );
    if captured.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    let Captured {
        status,
        stdout,
        stderr,
    } = captured?;
    let not_utf8 = |_| Error::CliNotUtf8 {
        cli: cli.to_owned(),
        may_have_broadcast,
    };
    let stdout = String::from_utf8(stdout).map_err(not_utf8)?;
    let stderr = String::from_utf8_lossy(&stderr);
    if !status.success() {
        let code = status
            .code()
            .unwrap_or_else(|| -status.signal().unwrap_or_default());
        let uncertain = exit_may_have_broadcast(may_have_broadcast, code, &stderr);
        let first = select_error_line(&stderr)
            .or_else(|| stdout.trim().lines().next())
            .unwrap_or("no error output");
        return Err(Error::CliExit {
            cli: cli.to_owned(),
            code,
            stderr: excerpt(first),
            may_have_broadcast: uncertain,
        });
    }
    Ok(stdout)
}

pub fn run_json(
    cli: &Path,
    args: &[OsString],
    may_have_broadcast: bool,
) -> Result<JsonValue, Error> {
    let out = run_within(
        cli,
        args,
        Duration::from_secs(TIMEOUT_SECS),
        TIMEOUT_SECS,
        may_have_broadcast,
    )?;
    JsonValue::parse(&out).map_err(|e| Error::CliBadJson {
        cli: cli.to_owned(),
        detail: e.to_string(),
        may_have_broadcast,
    })
}

pub fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

fn nofollow() -> OpenOptions {
    let mut options = File::options();
    options.custom_flags(O_NOFOLLOW);
    options
}

fn status_io(operation: &'static str, path: &Path) -> impl FnOnce(io::Error) -> Error {
    let path = path.to_owned();
    move |e| {
        let cause = if e.raw_os_error() == Some(ELOOP) {
            "it is a symlink".to_owned()
        } else {
            e.to_string()
        };
        Error::StatusFileIo {
            operation,
            path,
            cause,
            outcome: None,
        }
    }
}

fn refuse_symlink(path: &Path) -> Result<bool, Error> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.is_symlink() => Err(Error::StatusFileIo {
            operation: "write",
            path: path.to_owned(),
            cause: "it is a symlink".to_owned(),
            outcome: None,
        }),
        Ok(_) => Ok(true),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
        Err(e) => Err(status_io("stat", path)(e)),
    }
}

pub fn precheck_status_file(path: &Path) -> Result<(), Error> {
    if path.file_name().is_none() {
        return Err(Error::StatusFileIo {
            operation: "write",
            path: path.to_owned(),
            cause: "path has no file name".to_owned(),
            outcome: None,
        });
    }
    if refuse_symlink(path)?
        && fs::symlink_metadata(path)
            .map_err(status_io("stat", path))?
            .is_dir()
    {
        return Err(Error::StatusFileIo {
            operation: "write",
            path: path.to_owned(),
            cause: "it is a directory".to_owned(),
            outcome: None,
        });
    }
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let parent_meta = fs::metadata(parent).map_err(status_io("access parent of", path))?;
    if !parent_meta.is_dir() {
        return Err(Error::StatusFileIo {
            operation: "write",
            path: path.to_owned(),
            cause: "parent path is not a directory".to_owned(),
            outcome: None,
        });
    }
    Ok(())
}

/// Atomically writes non-secret `last-run.json` (mode `0644`), refusing symlinks on the file or temp file
/// while allowing a symlinked parent directory (such as systemd `DynamicUser` `/var/lib/<unit>` -> `private/<unit>`).
pub fn write_status_file(path: &Path, content: &str) -> Result<(), Error> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let file_name = path.file_name().ok_or_else(|| Error::StatusFileIo {
        operation: "write",
        path: path.to_owned(),
        cause: "path has no file name".to_owned(),
        outcome: None,
    })?;
    let mut tmp_name = file_name.to_os_string();
    tmp_name.push(format!(".tmp.{}", std::process::id()));
    let tmp: PathBuf = parent.join(tmp_name);

    refuse_symlink(path)?;
    if refuse_symlink(&tmp)? {
        fs::remove_file(&tmp).map_err(status_io("remove", &tmp))?;
    }

    let mut file = nofollow()
        .create_new(true)
        .write(true)
        .mode(0o644)
        .open(&tmp)
        .map_err(status_io("create", &tmp))?;

    let write_res = file
        .set_permissions(fs::Permissions::from_mode(0o644))
        .map_err(status_io("chmod", &tmp))
        .and_then(|()| writeln!(file, "{content}").map_err(status_io("write", &tmp)))
        .and_then(|()| file.sync_all().map_err(status_io("sync", &tmp)))
        .and_then(|()| fs::rename(&tmp, path).map_err(status_io("replace", path)));

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }

    if let Ok(dir) = File::open(parent) {
        let _ = dir.sync_all();
    }
    Ok(())
}

#[cfg(test)]
mod tests;
