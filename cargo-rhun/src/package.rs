use anyhow::{Context, Result, bail, ensure};
use object::{Architecture, BinaryFormat, Object, ObjectKind, ReadCache};
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::{self, Read, Seek};
use std::path::Path;
use zip::{CompressionMethod, DateTime, ZipWriter, write::SimpleFileOptions};

pub fn check_url(base: &str) -> Result<&str> {
    let base = base.strip_suffix('/').unwrap_or(base);
    let uri: http::Uri = base
        .parse()
        .context("expected an HTTPS release directory")?;
    ensure!(
        base.starts_with("https://")
            && uri.host().is_some_and(|h| !h.is_empty())
            && !base.contains(['?', '#', '@', '\\', '"'])
            && base.bytes().all(|b| b.is_ascii_graphic()),
        "use an HTTPS base URL without credentials, query or fragment"
    );
    Ok(base)
}

fn token(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
}

pub fn check_version(version: &str) -> Result<()> {
    ensure!(
        token(version) && version.len() <= 47,
        "Rhun needs a version of 1–47 ASCII letters, digits, dots, hyphens or underscores"
    );
    Ok(())
}

pub fn check_bin(bin: &str) -> Result<()> {
    let stem = bin.split('.').next().unwrap().to_ascii_lowercase();
    let device = matches!(stem.as_str(), "aux" | "prn" | "con" | "nul")
        || ((stem.starts_with("com") || stem.starts_with("lpt"))
            && stem.len() == 4
            && stem.as_bytes()[3].is_ascii_digit());
    ensure!(
        token(bin)
            && !bin.starts_with(['-', '.'])
            && !bin.ends_with('.')
            && !bin.to_ascii_lowercase().ends_with(".exe")
            && bin.len() <= 31
            && !device,
        "invalid portable binary name (use 1–31 characters without .exe)"
    );
    Ok(())
}

#[derive(Clone, Copy, PartialOrd, Ord, PartialEq, Eq)]
pub struct Target {
    os: &'static str,
    arch: &'static str,
    pub musl: bool,
}

impl Target {
    pub fn parse(triple: &str) -> Result<Self> {
        let (cpu, abi) = triple
            .split_once('-')
            .context("expected a Rust target triple")?;
        let arch = match cpu {
            "x86_64" => "amd64",
            "aarch64" => "arm64",
            _ => bail!("unsupported Rust architecture: {cpu}"),
        };
        let os = match abi {
            "unknown-linux-gnu" | "unknown-linux-musl" => "linux",
            "apple-darwin" => "macos",
            "pc-windows-msvc" | "pc-windows-gnu" | "pc-windows-gnullvm" => "windows",
            _ => bail!("unsupported Rust target: {triple}"),
        };
        Ok(Self {
            os,
            arch,
            musl: abi.ends_with("-musl"),
        })
    }

    pub fn gnu(self) -> Self {
        Self {
            musl: false,
            ..self
        }
    }

    fn validate(self, input: &File) -> Result<()> {
        let cache = ReadCache::new(input);
        let binary = object::File::parse(&cache)?;
        let format = match self.os {
            "linux" => BinaryFormat::Elf,
            "macos" => BinaryFormat::MachO,
            _ => BinaryFormat::Pe,
        };
        let arch = if self.arch == "amd64" {
            Architecture::X86_64
        } else {
            Architecture::Aarch64
        };
        // Linux position-independent executables are ET_DYN with an entry point.
        let executable = binary.kind() == ObjectKind::Executable
            || (format == BinaryFormat::Elf
                && binary.kind() == ObjectKind::Dynamic
                && binary.entry() != 0);
        ensure!(
            binary.is_64()
                && binary.is_little_endian()
                && executable
                && binary.architecture() == arch
                && binary.format() == format,
            "expected a {}-{} executable",
            self.os,
            self.arch
        );
        Ok(())
    }

    pub fn package(
        self,
        path: &Path,
        dir: &Path,
        base: &str,
        bin: &str,
        stem: &str,
        variant: &str,
    ) -> Result<String> {
        let Self { os, arch, musl } = self;
        let libc = if musl { "-musl" } else { "" };
        let suffix = if os == "windows" { ".exe" } else { "" };
        let filename = format!("{stem}-{os}-{arch}{libc}.zip");
        let url = format!("{base}/{filename}");
        ensure!(url.len() <= 1023, "release URL exceeds Rhun's limit");
        let mut input = File::open(path).with_context(|| format!("opening {}", path.display()))?;
        let meta = input.metadata()?;
        ensure!(
            meta.is_file() && meta.len() < u32::MAX as u64,
            "expected a regular file below 4 GiB"
        );
        self.validate(&input)
            .with_context(|| format!("checking {}", path.display()))?;
        input.rewind()?;
        let archive = dir.join(filename);
        let mut zip = ZipWriter::new(File::create_new(&archive)?);
        let options = SimpleFileOptions::default()
            .compression_method(CompressionMethod::Deflated)
            .compression_level(Some(6))
            .unix_permissions(0o755)
            .last_modified_time(DateTime::DEFAULT);
        zip.start_file(format!("bin/{bin}{suffix}"), options)?;
        let expanded = io::copy(&mut input, &mut zip)?;
        ensure!(
            expanded == meta.len(),
            "artifact size changed while packaging"
        );
        zip.finish()?;
        let mut file = File::open(archive)?;
        let size = file.metadata()?.len();
        ensure!(
            size < u32::MAX as u64,
            "ZIP exceeds Rhun's classic ZIP limit"
        );
        let mut hash = Sha256::new();
        let mut buf = [0; 65536];
        loop {
            let n = file.read(&mut buf)?;
            if n == 0 {
                break;
            }
            hash.update(&buf[..n]);
        }
        let digest: String = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
        Ok(format!(
            "{os} {arch} base {variant} zip {size} {digest} {url}\ncontents 1 {expanded} bin\n"
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn target_mapping() {
        for (triple, os, arch, musl) in [
            ("x86_64-unknown-linux-musl", "linux", "amd64", true),
            ("aarch64-unknown-linux-gnu", "linux", "arm64", false),
            ("x86_64-pc-windows-msvc", "windows", "amd64", false),
            ("aarch64-apple-darwin", "macos", "arm64", false),
        ] {
            let target = Target::parse(triple).unwrap();
            assert_eq!((target.os, target.arch, target.musl), (os, arch, musl));
            if musl {
                assert!(target.gnu() == Target::parse("x86_64-unknown-linux-gnu").unwrap());
            }
        }
        for triple in [
            "wasm32-unknown-unknown",
            "x86_64-unknown-freebsd",
            "x86_64-apple-ios",
            "aarch64-linux-android",
        ] {
            assert!(Target::parse(triple).is_err());
        }
    }
}
