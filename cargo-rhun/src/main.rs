//! Build and package one Cargo executable for one or more Rhun targets.
mod cargo;
mod package;

use anyhow::{Context, Result, ensure};
use clap::Parser;
use package::{Target, check_bin, check_url, check_version};
use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Parser)]
#[command(bin_name = "cargo rhun", version, about)]
/// Package one Rust binary as release ZIPs and a Rhun installer.
struct Options {
    /// Trusted local rhun.exe. Can also be supplied with RHUN_BUILDER.
    #[arg(long, env = "RHUN_BUILDER")]
    builder: Option<PathBuf>,

    /// Only emit ZIPs and a descriptor, ready for review and signing.
    #[arg(long)]
    descriptor_only: bool,

    /// HTTPS directory where the generated ZIPs will be published.
    #[arg(long)]
    base_url: String,

    /// New output directory [default: target/rhun/<bin>-<version>].
    #[arg(long)]
    out_dir: Option<PathBuf>,

    /// Cargo manifest to build.
    #[arg(long, conflicts_with = "artifact")]
    manifest_path: Option<PathBuf>,

    /// Workspace package to build.
    #[arg(short = 'p', long, conflicts_with = "artifact")]
    package: Option<String>,

    /// Binary target name (omit the Windows .exe suffix).
    #[arg(long)]
    bin: Option<String>,

    /// Build this Rust target triple. Repeat for more targets [default: rustc host].
    #[arg(long, conflicts_with = "artifact")]
    target: Vec<String>,

    /// Package an existing binary without running Cargo. Repeat for more targets.
    #[arg(long, value_name = "TRIPLE=PATH", requires_all = ["bin", "release_version"])]
    artifact: Vec<String>,

    /// Release version for prebuilt artifacts.
    #[arg(long, requires = "artifact")]
    release_version: Option<String>,

    /// Prevent Cargo from accessing the network.
    #[arg(long)]
    offline: bool,
}

fn main() -> Result<()> {
    // Cargo dispatches "cargo rhun ..." as "cargo-rhun rhun ...".
    let mut args = env::args_os().peekable();
    let program = args.next();
    if args.peek().is_some_and(|s| s == "rhun") {
        args.next();
    }
    run(Options::parse_from(program.into_iter().chain(args)))
}

fn run(opts: Options) -> Result<()> {
    let builder = if opts.descriptor_only {
        None
    } else {
        let path = opts
            .builder
            .as_ref()
            .context("supply --builder PATH or use --descriptor-only")?;
        Some(
            path.canonicalize()
                .with_context(|| format!("locating builder {}", path.display()))?,
        )
    };
    let base = check_url(&opts.base_url)?;
    let mut inputs = BTreeMap::new();
    let selected = if opts.artifact.is_empty() {
        Some(cargo::select(&opts)?)
    } else {
        None
    };
    let (bin, version) = if let Some(package) = &selected {
        (package.bin.as_str(), package.version.as_str())
    } else {
        (
            opts.bin.as_deref().context("missing --bin")?,
            opts.release_version
                .as_deref()
                .context("missing --release-version")?,
        )
    };
    check_bin(bin)?;
    check_version(version)?;
    let stem = format!("{bin}-{version}");
    let dest = opts
        .out_dir
        .clone()
        .unwrap_or_else(|| Path::new("target/rhun").join(&stem));
    ensure!(
        !dest.try_exists()?,
        "output already exists: {}",
        dest.display()
    );
    if let Some(package) = &selected {
        let triples = if opts.target.is_empty() {
            vec![cargo::host()?]
        } else {
            opts.target.clone()
        };
        let mut targets = BTreeMap::new();
        for triple in &triples {
            let key = Target::parse(triple)?;
            ensure!(
                targets.insert(key, triple).is_none(),
                "duplicate Rhun target for {triple}"
            );
        }
        for (key, triple) in targets {
            inputs.insert(key, cargo::build(&opts, package, triple)?);
        }
    } else {
        for item in &opts.artifact {
            let (triple, path) = item
                .split_once('=')
                .context("--artifact expects TRIPLE=PATH")?;
            let key = Target::parse(triple)?;
            ensure!(!path.is_empty(), "missing artifact path for {triple}");
            ensure!(
                inputs.insert(key, PathBuf::from(path)).is_none(),
                "duplicate Rhun target for {triple}"
            );
        }
    }
    let parent = dest
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    fs::create_dir_all(parent)?;
    let staging = tempfile::Builder::new()
        .prefix(".cargo-rhun-")
        .tempdir_in(parent)?;
    let dir = staging.path().canonicalize()?;
    let mut release = format!("{bin} {version} 39 aurora\n");
    for (target, path) in &inputs {
        let variant = if target.musl && inputs.contains_key(&target.gnu()) {
            "musl"
        } else {
            "default"
        };
        let row = target.package(path, &dir, base, bin, &stem, variant)?;
        release.push_str(&row);
    }
    let descriptor = dir.join(format!("{bin}.rhun"));
    fs::write(&descriptor, release)?;
    if let Some(builder) = builder {
        let installer = dir.join(format!("{bin}-install.exe"));
        #[cfg(unix)]
        let mut cmd = {
            let mut shell = Command::new("/bin/sh");
            shell.arg(builder);
            shell
        };
        #[cfg(windows)]
        let mut cmd = Command::new(builder);
        let status = cmd
            .arg(descriptor)
            .arg(&installer)
            .status()
            .context("running Rhun builder")?;
        ensure!(
            status.success() && installer.is_file(),
            "Rhun builder failed"
        );
        println!("Unsigned development installer. Sign the descriptor before distribution.");
    }
    fs::rename(&dir, &dest).context("moving the completed release into place")?;
    // The old temporary path is now vacant.
    let _ = staging.keep();
    println!("Release files: {}", dest.display());
    Ok(())
}
