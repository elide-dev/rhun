//! Verify immutable CDN staging files against a local copy of TUF metadata.
//! Never execute the staged files or fetch trust roots from their origin.
use anyhow::{Context, Result, ensure};
use clap::Parser;
use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use tough::{
    ExpirationEnforcement, FilesystemTransport, RepositoryLoader, TargetName, schema::Target,
};
use url::Url;

#[derive(Parser)]
#[command(version, about)]
struct Options {
    /// Independently authenticated publisher root.json.
    #[arg(long)]
    root: PathBuf,

    /// Local copy of the repository's metadata directory.
    #[arg(long)]
    metadata: PathBuf,

    /// Staging directory containing install.sh, install.ps1, installer.exe and optional assets.
    #[arg(long)]
    release: PathBuf,

    /// Exact TUF target directory, e.g. products/tool/1.0.0.
    #[arg(long)]
    prefix: String,

    /// Existing trusted local directory for this repository's rollback state.
    #[arg(long)]
    state: Option<PathBuf>,
}

fn directory(path: &Path) -> Result<Url> {
    Url::from_directory_path(path.canonicalize()?)
        .map_err(|_| anyhow::anyhow!("invalid directory {}", path.display()))
}

fn component(s: &str) -> bool {
    !s.is_empty()
        && !s.ends_with('.')
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-+".contains(&b))
}

// Construct names only from the release tree. Metadata never supplies a local
// filesystem path. Require exact names even on case-insensitive file systems.
fn inventory(dir: &Path) -> Result<BTreeSet<String>> {
    let mut files = BTreeSet::new();
    let mut pending = vec![String::new()];
    while let Some(relative) = pending.pop() {
        for entry in fs::read_dir(dir.join(&relative))? {
            let entry = entry?;
            let name = entry.file_name();
            let name = name.to_str().context("non-UTF8 file name")?;
            ensure!(component(name), "unsupported release file name");
            let kind = entry.file_type()?;
            if kind.is_dir() {
                pending.push(format!("{relative}{name}/"));
            } else {
                ensure!(
                    kind.is_file(),
                    "expected a regular release file at {relative}{name}"
                );
                files.insert(format!("{relative}{name}"));
            }
        }
    }
    for name in ["install.sh", "install.ps1", "installer.exe"] {
        ensure!(files.contains(name), "missing required file {name}");
    }
    Ok(files)
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<()> {
    let opts = Options::parse();
    ensure!(
        opts.prefix.split('/').all(component),
        "expected a relative versioned target prefix"
    );
    let prefix = format!("{}/", opts.prefix);
    let root = fs::read(&opts.root).context("reading pinned publisher root")?;
    let metadata = opts.metadata.canonicalize()?;
    let release = opts.release.canonicalize()?;
    let mut loader = RepositoryLoader::new(&root, directory(&metadata)?, directory(&release)?)
        .transport(FilesystemTransport)
        .expiration_enforcement(ExpirationEnforcement::Safe);
    if let Some(state) = opts.state {
        let state = state
            .canonicalize()
            .context("open trusted rollback state directory")?;
        ensure!(
            state.is_dir()
                && !state.starts_with(&metadata)
                && !state.starts_with(&release)
                && !release.starts_with(&state)
                && !metadata.starts_with(&state)
                && !opts.root.canonicalize()?.starts_with(&state),
            "keep rollback state in a separate trusted directory"
        );
        loader = loader.datastore(state);
    }
    let repository = loader.load().await.context("verifying TUF metadata")?;
    let targets = &repository.targets().signed;
    let local = inventory(&release)?;
    let mut signed = BTreeSet::new();
    for (name, _) in targets.targets_iter() {
        if let Some(path) = name.raw().strip_prefix(&prefix) {
            ensure!(
                name.raw() == name.resolved() && path.split('/').all(component),
                "invalid signed target path"
            );
            ensure!(signed.insert(path), "duplicate signed target {path}");
            ensure!(
                local.contains(path),
                "signed target missing from release: {path}"
            );
        }
    }

    for path in &local {
        ensure!(
            signed.contains(path.as_str()),
            "unsigned release file: {path}"
        );
        let name = TargetName::new(format!("{prefix}{path}"))?;
        let expected = targets.find_target(&name, false)?;
        let actual = Target::from_path(release.join(path)).await?;
        ensure!(
            expected.length == actual.length,
            "length mismatch for {path}"
        );
        ensure!(
            expected.hashes.sha256 == actual.hashes.sha256,
            "SHA-256 mismatch for {path}"
        );
    }
    println!("Verified {} TUF targets under {prefix}", local.len());
    Ok(())
}
