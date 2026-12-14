//! nextest validates the operations outside of the benchmark loop.
use super::*;
use std::process::Output;

fn checked(case: &str, fixture: &Path, work: &Path) -> Output {
    let output = command(case, fixture, work).unwrap().output().unwrap();
    assert!(output.status.success(), "{case}: {output:?}");
    output
}

#[test]
fn builds_identical_elide_installer_and_reads_help() {
    let work = tempdir().unwrap();
    prepare(work.path()).unwrap();
    checked("build", work.path(), work.path());
    let output = fs::read(work.path().join("output.exe")).unwrap();
    let expected = fs::read(binary("elide-install.exe")).unwrap();
    assert!(output == expected, "rebuilt installer bytes differ");
    let help = checked("help", work.path(), work.path());
    let help = String::from_utf8(help.stdout).unwrap();
    assert!(help.contains("Elide") && help.contains("--verify-only"));
}

#[test]
fn verifies_inventory_and_rejects_a_bad_digest() {
    let fixture = tempdir().unwrap();
    let work = tempdir().unwrap();
    prepare(fixture.path()).unwrap();
    let output = checked("plan", fixture.path(), work.path());
    let plan: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(plan["name"], "Fixture");
    assert_eq!(plan["inventory"]["entries"], 128);
    assert_eq!(plan["inventory"]["expanded_bytes"], 8 << 20);
    let output = checked("verify", fixture.path(), work.path());
    assert!(
        String::from_utf8(output.stderr)
            .unwrap()
            .contains("ZIP inventory verified")
    );
    assert_eq!(work.path().read_dir().unwrap().count(), 0);
    let path = fixture.path().join("payload.zip");
    let mut data = fs::read(&path).unwrap();
    data[64] ^= 1;
    fs::write(&path, data).unwrap();
    let error = sample("verify", fixture.path()).unwrap_err();
    assert!(error.to_string().contains("SHA-256 mismatch"), "{error}");
}

#[test]
fn installs_all_entries_at_both_concurrency_levels() {
    let fixture = tempdir().unwrap();
    prepare(fixture.path()).unwrap();
    let a = tempdir().unwrap();
    let b = tempdir().unwrap();
    checked("install-1", fixture.path(), a.path());
    checked("install-4", fixture.path(), b.path());
    for work in [&a, &b] {
        assert_eq!(work.path().read_dir().unwrap().count(), 1);
        assert_eq!(
            work.path().join("product/lib").read_dir().unwrap().count(),
            128
        );
    }
    for i in 0..128 {
        let name = format!("product/lib/part{i:03}");
        let serial = fs::read(a.path().join(&name)).unwrap();
        assert_eq!(serial.len(), 65536);
        assert!(serial == fs::read(b.path().join(&name)).unwrap());
    }
}

#[test]
fn local_and_codspeed_cases_match() {
    let codspeed = include_str!("../codspeed.yml").lines().filter_map(|line| {
        line.trim_start()
            .strip_prefix("exec: ./build/benchmarks/rhun-bench once ")
    });
    assert!(codspeed.eq(CASES));
}

#[test]
fn records_fresh_child_measurements() {
    let (ns, bytes) = sample("help", repo()).unwrap();
    assert!(ns > 0 && bytes > 0);
}
