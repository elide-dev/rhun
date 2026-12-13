use crate::Options;
use anyhow::{Context, Result, ensure};
use serde_json::Value;
use std::env;
use std::path::PathBuf;
use std::process::{Command, Stdio};

fn text(value: &Value) -> Result<String> {
    Ok(value
        .as_str()
        .context("missing Cargo metadata field")?
        .into())
}

pub fn host() -> Result<String> {
    let out = Command::new(env::var_os("RUSTC").unwrap_or_else(|| "rustc".into()))
        .arg("-vV")
        .output()
        .context("running rustc -vV")?;
    ensure!(out.status.success(), "rustc -vV failed");
    String::from_utf8(out.stdout)?
        .lines()
        .find_map(|l| l.strip_prefix("host: ").map(str::to_owned))
        .context("cannot detect the host triple, specify --target")
}

fn cargo(opts: &Options, command: &str) -> Command {
    let mut cmd = Command::new(env::var_os("CARGO").unwrap_or_else(|| "cargo".into()));
    cmd.arg(command).arg("--locked").stderr(Stdio::inherit());
    if let Some(manifest) = &opts.manifest_path {
        cmd.arg("--manifest-path").arg(manifest);
    }
    if opts.offline {
        cmd.arg("--offline");
    }
    cmd
}

pub struct Binary {
    id: String,
    package: String,
    pub bin: String,
    pub version: String,
}

pub fn select(opts: &Options) -> Result<Binary> {
    let output = cargo(opts, "metadata")
        .args(["--no-deps", "--format-version", "1"])
        .output()?;
    ensure!(output.status.success(), "cargo metadata failed");
    let metadata: Value = serde_json::from_slice(&output.stdout)?;
    let defaults = metadata["workspace_default_members"]
        .as_array()
        .context("missing workspace members")?;
    let mut choices = Vec::new();
    for package in metadata["packages"]
        .as_array()
        .context("missing packages")?
    {
        let name = text(&package["name"])?;
        if !opts
            .package
            .as_ref()
            .map_or_else(|| defaults.contains(&package["id"]), |p| p == &name)
        {
            continue;
        }
        for target in package["targets"].as_array().context("missing targets")? {
            let bin = text(&target["name"])?;
            if target["kind"][0] == "bin" && opts.bin.as_ref().is_none_or(|b| b == &bin) {
                choices.push(Binary {
                    id: text(&package["id"])?,
                    package: name.clone(),
                    bin,
                    version: text(&package["version"])?,
                });
            }
        }
    }
    ensure!(
        choices.len() == 1,
        "found {} binary targets, select one with --package and --bin",
        choices.len()
    );
    Ok(choices.remove(0))
}

pub fn build(opts: &Options, package: &Binary, triple: &str) -> Result<PathBuf> {
    let output = cargo(opts, "build")
        .args([
            "--release",
            "--message-format=json-render-diagnostics",
            "--package",
            &package.package,
            "--bin",
            &package.bin,
            "--target",
            triple,
        ])
        .output()?;
    ensure!(output.status.success(), "cargo build failed for {triple}");
    // Honor Cargo's configured target directory and file naming. Ignore other
    // packages, build scripts and dependency artifacts.
    let mut paths = Vec::new();
    for line in output.stdout.split(|b| *b == b'\n') {
        let Ok(v) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        if v["reason"] == "compiler-artifact"
            && v["package_id"] == package.id
            && v["target"]["kind"][0] == "bin"
            && v["target"]["name"] == package.bin
        {
            paths.push(PathBuf::from(text(&v["executable"])?));
        }
    }
    ensure!(
        paths.len() == 1,
        "expected one executable from Cargo for {triple}"
    );
    Ok(paths.remove(0))
}
