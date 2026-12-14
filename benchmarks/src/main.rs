//! Each sample launches a real APE via sh. Never time Cargo, compilation,
//! fixture creation, remote traffic or multiple cases competing for the host.
use serde_json::json;
use std::env;
use std::fs::{self, File};
use std::io::{self, Error};
use std::os::unix::process::ExitStatusExt;
use std::path::Path;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::time::Instant;
use tempfile::tempdir;

const CASES: [&str; 6] = ["build", "help", "plan", "verify", "install-1", "install-4"];
const FULL_CASES: [&str; 2] = ["build-23", "help-23"];
const ROUNDS: usize = 7;

fn repo() -> &'static Path {
    Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap()
}

fn binary(name: &str) -> std::path::PathBuf {
    let dir = env::var_os("RHUN_BENCH_BIN_DIR").unwrap_or_else(|| "build".into());
    repo().join(dir).join(name)
}

fn shell(binary: &Path, work: &Path) -> Command {
    let mut cmd = Command::new("/bin/sh");
    cmd.arg(binary)
        .current_dir(work)
        .env_clear()
        .env("PATH", env::var_os("PATH").unwrap_or_default())
        .env("HOME", work)
        .env("TMPDIR", work)
        .env("CI", "1")
        .env("DO_NOT_TRACK", "1")
        .stdin(Stdio::null());
    cmd
}

fn prepare(fixture: &Path) -> io::Result<()> {
    let status = Command::new("python3")
        .arg(repo().join("benchmarks/fixture.py"))
        .arg(fixture)
        .arg(binary("elide-install.exe"))
        .status()?;
    if !status.success() {
        return Err(Error::other("cannot prepare benchmark inputs"));
    }
    for (source, output) in [
        ("release.rhun", "install.exe"),
        ("elide-5.rhun", "elide-5.exe"),
    ] {
        let status = shell(&binary("rhun.exe"), fixture)
            .args([source, output])
            .stdout(Stdio::null())
            .status()?;
        if !status.success() {
            return Err(Error::other(format!("cannot prepare {output}")));
        }
    }
    Ok(())
}

fn command(case: &str, fixture: &Path, work: &Path) -> io::Result<Command> {
    let mut cmd = match case {
        "build" | "build-23" => shell(&binary("rhun.exe"), work),
        "help" => shell(&fixture.join("elide-5.exe"), work),
        "help-23" => shell(&binary("elide-install.exe"), work),
        _ => shell(&fixture.join("install.exe"), work),
    };
    match case {
        "build" => cmd.arg(fixture.join("elide-5.rhun")).arg("output.exe"),
        "build-23" => cmd.arg(fixture.join("elide-23.rhun")).arg("output.exe"),
        "help" | "help-23" => cmd.arg("--help"),
        "plan" => cmd.args(["--plan", "--json", "--prefix", "product"]),
        "verify" | "install-1" | "install-4" => {
            cmd.arg("--archive").arg(fixture.join("payload.zip"));
            match case {
                "verify" => cmd.arg("--verify-only"),
                "install-1" => cmd.args(["--prefix", "product", "--jobs", "1"]),
                _ => cmd.args(["--prefix", "product", "--jobs", "4"]),
            }
        }
        _ => return Err(Error::other(format!("unknown benchmark {case}"))),
    };
    Ok(cmd)
}

// wait4 reports one command's peak RSS. RUSAGE_CHILDREN would carry the
// largest command's high-water mark into every subsequent sample.
fn reap(child: Child) -> io::Result<(ExitStatus, u64)> {
    let pid = child.id() as libc::pid_t;
    let mut status = 0;
    let mut usage = std::mem::MaybeUninit::<libc::rusage>::uninit();
    loop {
        // SAFETY: this function owns the child. Both result pointers are
        // valid for the call. Only a successful wait initializes rusage.
        let result = unsafe { libc::wait4(pid, &mut status, 0, usage.as_mut_ptr()) };
        if result == pid {
            // SAFETY: wait4 successfully reaped our one child above.
            let rss = unsafe { usage.assume_init() }.ru_maxrss;
            let unit = if cfg!(target_os = "macos") { 1 } else { 1024 };
            return Ok((ExitStatus::from_raw(status), rss as u64 * unit));
        }
        let error = Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

fn sample(case: &str, fixture: &Path) -> io::Result<(u64, u64)> {
    let work = tempdir()?;
    let diagnostics = work.path().join("stderr");
    let mut cmd = command(case, fixture, work.path())?;
    cmd.stdout(Stdio::null())
        .stderr(File::create(&diagnostics)?);
    let start = Instant::now();
    let (status, rss) = reap(cmd.spawn()?)?;
    let ns = start.elapsed().as_nanos() as u64;
    if !status.success() {
        return Err(Error::other(format!(
            "{case} failed ({status})\n{}",
            fs::read_to_string(diagnostics)?
        )));
    }
    work.close()?;
    Ok((ns, rss))
}

fn measure() -> io::Result<()> {
    let fixture = tempdir()?;
    prepare(fixture.path())?;
    let mut results = Vec::new();
    let full = fixture.path().join("elide-23.rhun").try_exists()?;
    for case in CASES
        .into_iter()
        .chain(full.then_some(FULL_CASES).into_iter().flatten())
    {
        sample(case, fixture.path())?; // One untimed warm-up.
        let mut latency = Vec::new();
        let mut rss = Vec::new();
        for _ in 0..ROUNDS {
            let (ns, bytes) = sample(case, fixture.path())?;
            latency.push(ns);
            rss.push(bytes);
        }
        let mut sorted = latency.clone();
        sorted.sort_unstable();
        results.push(json!({
            "case": case, "median_ns": sorted[ROUNDS / 2], "peak_rss_bytes": rss.iter().max(),
            "samples_ns": latency, "samples_rss_bytes": rss,
        }));
    }
    let report = json!({
        "os": env::consts::OS, "arch": env::consts::ARCH, "rounds": ROUNDS,
        "archive_bytes": fixture.path().join("payload.zip").metadata()?.len(),
        "results": results,
    });
    println!("{}", serde_json::to_string_pretty(&report)?);
    Ok(())
}

fn main() -> io::Result<()> {
    let prepared = repo().join("build/benchmarks");
    match env::args().skip(1).collect::<Vec<_>>().as_slice() {
        [op] if op == "measure" => measure(),
        [op] if op == "prepare" => {
            // Give CodSpeed a stable executable path regardless of target-dir.
            let work = tempfile::tempdir_in(repo().join("build"))?;
            prepare(work.path())?;
            fs::copy(env::current_exe()?, work.path().join("rhun-bench"))?;
            fs::create_dir_all(&prepared)?;
            // CodSpeed runs all eight cases on the current pair. Refuse
            // incomplete inputs before replacing any prepared files.
            if !work.path().join("elide-23.rhun").try_exists()? {
                return Err(Error::other("CodSpeed requires the 23-archive installer"));
            }
            for name in [
                "elide-5.rhun",
                "elide-5.exe",
                "elide-23.rhun",
                "payload.zip",
                "install.exe",
                "rhun-bench",
            ] {
                fs::rename(work.path().join(name), prepared.join(name))?;
            }
            Ok(())
        }
        [op, case] if op == "once" => sample(case, &prepared).map(|_| ()),
        _ => Err(Error::other("expected measure, prepare or once CASE")),
    }
}

#[cfg(test)]
mod tests;
