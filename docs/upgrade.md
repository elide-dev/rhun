# Install over an existing directory

To give an archive installer a stable destination and allow repeat installs,
add these directives before the first distribution row.

```text
destination xdg elide ELIDE_HOME
manifest .elide-manifest
```

Only `manifest` enables in-place publication. Without it, the destination
must still be new. Use `--install-dir=/path/to/elide` or
`--prefix /path/to/elide` to choose a different directory.

## Ownership

Rhun reads legacy file lists from `elide upgrade`. Each file entry is a path
relative to the installation root, with forward slashes. For example,

```text
bin/elide
lib/plugin.so
README.txt
```

A manifest lists files and symlinks from the combined installation,
including selected components. It omits directories and the manifest
itself. Upgrading replaces listed files, including local edits to those
files, and removes listed files absent from the new release. Missing files
are harmless. Files outside this list and existing directories remain in
place.

Rhun 0.10 adds a `:component NAME` record for each selected overlay.
The colon cannot occur in an archive path. A subsequent managed install
selects those components for the new version and stops if one is unavailable.
Review the `keeping` flags with `--plan --json` or use `--only-base` to drop
the saved set. Older installers cannot read these records. Repeat component
flags once when migrating from a path-only manifest. Rhun leaves files
installed independently by another client under that client's ownership.

An existing directory without a manifest starts with no owned files.
Collisions with unowned files stop the installation. Move any conflicting
files aside or choose another destination. Avoid sharing an installation
directory between products.

## Publication and recovery

The installer verifies and extracts the entire selection in private staging
beside the destination before updating any owned files. A new installation
publishes by directory rename. Updates need a filesystem supporting hard
links, such as NTFS on Windows. Windows updates reject reparse points,
including junctions, along managed paths. On Unix, the destination, managed
parent directories, and manifest must belong to the current user and deny
group and other writes.

Rhun rejects unsafe relative paths, symlink parents inside the installation,
and manifests that are symlinks or have multiple hard links. It never removes
a directory listed as an owned file. It backs up individual owned files,
publishes the selected files without overwriting any remaining names, then
publishes the new manifest. A publication error triggers rollback. If rollback
itself fails, Rhun keeps the backup and prints its location.

Updates change the live tree one file at a time. Stop running programs
and other updaters first. A power loss or forced termination can interrupt
publication. In that case inspect the adjacent `*.install-*/previous`
directory for the original files before trying again. PATH changes run after
publication and do not roll back the installed files on failure.
