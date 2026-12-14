# Try software in Docker

[Download the trial helper](../scripts/try.py) and authenticate the installer before running it. The host needs Python 3 and Docker running Linux containers with [volume subdirectory support](https://docs.docker.com/engine/storage/volumes/#mount-a-volume-subdirectory). You can use the helper on its own without installing the builder, compiler or a package manager.

```sh
python3 scripts/try.py ./elide-install.exe --require-attestation -- elide --version
```

Omit `-- COMMAND ...` in a terminal to get a disposable shell. Run `elide --version`, experiment, then type `exit`. In automation, provide an explicit command. The helper forwards the trial command's exit status. Installer diagnostics go to stderr so a script can capture the command's stdout.

## Run offline

Cache `python:3.13-slim-bookworm` on your Docker host ahead of time. With `--archive`, both containers have networking disabled and Docker image pulls are disabled. Use the Linux ZIP, TGZ or TXZ matching the Docker engine architecture, even if the host operating system is macOS or Windows.

For example, after `mise run container` on Linux arm64 or Apple Silicon, use the cached archive and disposable test signature.

```sh
python3 scripts/try.py build/demo-signed/elide-install.exe \
  --archive build/assets/1.7.0-rc.1/elide.linux-arm64.zip \
  --require-attestation -- elide --version
```

On amd64, substitute `elide.linux-amd64.zip`. For a local unsigned development build, omit `--require-attestation`. Requiring an attestation rejects unsigned installers and missing upstream proof. A self-check still relies on authenticating the installer before running its code.

## What is isolated

1. The helper streams the installer and optional archive to a non-root install container. It uses a temporary Docker volume at `/tmp`. Without `--archive`, this step can pull the base image and fetch the selected distribution over HTTPS. An installation error prevents the trial from starting.
2. A separate container mounts only the installed directory at `/opt/app`, read-only. It puts `/opt/app/bin` first on PATH and uses a private 512 MiB tmpfs at `/tmp` as its home and working directory. The trial always uses [Docker's none network](https://docs.docker.com/engine/network/drivers/none/). Network-dependent features will be unavailable.
3. Both containers use a read-only root filesystem, UID and GID 65532, dropped capabilities, no new privileges and `DO_NOT_TRACK=1`. Neither gets a host directory, Docker socket or persistent user profile. No host PATH, profile or registry changes are requested.
4. Docker removes the containers on exit. The helper also removes its volume on command failure and normal interruption. A hard kill, host crash or unavailable daemon can leave a `trial-*` volume behind. Inspect it before removing anything.

The Docker engine and the base image are part of the trust boundary. Use a trusted daemon. The helper transfers files to whichever context the Docker CLI selects. Allow room for the optional archive, a working copy and the expanded tree in Docker storage.

Run `python3 tests/try.py` after building the local installer and caching the image to exercise the isolated trial, terminal shell, status forwarding, attestation refusal and cleanup.
