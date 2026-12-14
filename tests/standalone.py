"""Keep installed loaders, compilers and archive tools off the tested PATH."""
import os
import shutil


def loader_path(root):
    directory = root / "tools"
    directory.mkdir()
    # Unix only needs tools for the APE shell stub. Windows runs the PE directly.
    if os.name != "nt":
        for name in ("sh", "mktemp", "uname", "mkdir", "dd", "gzip", "mv", "chmod", "rm"):
            if path := shutil.which(name, path="/usr/bin:/bin"):
                (directory / name).symlink_to(path)
    return str(directory)
