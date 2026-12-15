# GitHub Actions installer output

Use `--github-actions` on a generated installer for a noninteractive,
portable installation. The flag enables GitHub's
[collapsible log groups and job summaries](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands).
Setting `GITHUB_ACTIONS=true` alone keeps the usual plain output.

For example, after obtaining and authenticating the Elide installer on Linux,
install the release and its Python component in a job-specific directory.

```yaml
- name: Install Elide with Python
  shell: bash
  run: |
    sh ./elide-install.exe --github-actions --with-python \
      --prefix "$RUNNER_TEMP/elide" --no-path --no-telemetry
    echo "$RUNNER_TEMP/elide/bin" >> "$GITHUB_PATH"
```

The installer writes GitHub commands to standard output. Forward each line
unchanged. A timestamp, indentation or logger prefix can prevent the runner
from recognizing the command. The installer keeps its process exit status.

* **📦 Download** shows transfer results. Local archives use **📦 Read archives**.
* **🔏 Verify** distinguishes the installer's OpenPGP signature, the number of
  archive digests checked successfully, verified upstream provenance and GitHub release verification.
  A publisher signature alone does not establish upstream provenance.
* **⚡ Install** groups extraction, component overlays and final publication.
  Work may overlap. The result reports wall time for the whole attempt.

The final line shows the product and version, platform, selected components
and elapsed time. A handled failure closes any open group before emitting an
error annotation with the failure category and a suggested next step.
The renderer omits paths, URLs, credentials, raw diagnostics, terminal
controls and per-chunk updates.

The `--github` switch separately selects GitHub release assets when available.
Add `--tool-cache` to an online install to reuse archives from
`RUNNER_TOOL_CACHE`. Cache hits appear as local reads and still require
verification.

## Wrappers and summaries

By default the installer appends a Markdown result with expandable timing
and verification details to `GITHUB_STEP_SUMMARY` when the runner supplies
that file. Existing step content is preserved. A wrapper that owns the
summary can use `--github-actions --no-summary` and forward the groups.
Use `--events=jsonl` instead if the wrapper wants to render its own timeline.
Output selection is independent of [installation reporting](reporting.md).

## Check a hosted run

Run `python3 tests/actions.py` after building Rhun to test a signed local
installation with a Python component, a corrupted Python archive, early
setup failures, upstream provenance and a wrapper with its own summary.
The fixture uses a disposable GnuPG key.

On a GitHub-hosted runner, use `python3 tests/actions.py --hosted`. The
test forwards the checked success output to the runner and writes the real
step summary. Open the step log and expand each group. Only the result
should remain outside the groups, with no literal command markers. On the
run summary page, open **Timing and verification** and check the component
rows. The test captures the expected failure annotation so a deliberate
digest mismatch does not add a false error to a successful job.
