#!/bin/sh
# Run with sh. The complete block must parse before a piped script can run.
{
  set -eu
  umask 077
  base=${TMPDIR:-/tmp}
  case "$base" in
    /*) ;;
    *) echo 'A temporary directory with an absolute path is required.' >&2; exit 1 ;;
  esac

  attach=no
  for arg do
    if [ "$arg" = --interactive ] && [ ! -t 0 ]; then
      if [ ! -t 1 ] || [ ! -t 2 ] || [ ! -c /dev/tty ] || ! ( : </dev/tty ) 2>/dev/null; then
        echo 'Interactive installation requires a terminal.' >&2
        exit 1
      fi
      attach=yes
    fi
  done

  work=
  cleanup() {
    code=$?
    trap - 0
    trap '' HUP INT TERM
    # A native installer can still have a read-only disk image open.
    if [ -n "$work" ]; then
      for stage in "$work"/install-*; do
        if [ -d "$stage" ]; then
          rm -f -- "$work/installer.exe"
          echo "Close the installer and eject any image before removing $work" >&2
          exit 1
        fi
      done
    fi
    if [ -n "$work" ] && ! rm -rf -- "$work"; then
      echo 'Could not remove the temporary installer.' >&2
      if [ "$code" -eq 0 ]; then code=1; fi
    fi
    exit "$code"
  }
  trap cleanup 0
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  work=$(mktemp -d "${base%/}/installer-XXXXXXXXXX")
  installer=$work/installer.exe
  curl -q --fail --silent --show-error --location --max-redirs 5 \
    --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 300 --max-filesize 67108864 \
    --output "$installer" '@RHUN_URL@' || {
      code=$?
      echo 'Download failed. Use curl with TLS 1.2 or newer.' >&2
      exit "$code"
    }

  if command -v sha256sum >/dev/null 2>&1; then
    hash=$(sha256sum <"$installer")
  elif command -v shasum >/dev/null 2>&1; then
    hash=$(shasum -a 256 <"$installer")
  elif command -v openssl >/dev/null 2>&1; then
    hash=$(openssl dgst -sha256 -r <"$installer")
  else
    echo 'Install sha256sum, shasum or openssl to verify the installer.' >&2
    exit 1
  fi
  if [ "${hash%% *}" != '@RHUN_SHA256@' ]; then
    echo 'Installer SHA-256 mismatch.' >&2
    exit 1
  fi

  chmod 700 "$installer"
  export TMPDIR="$work"
  if [ "$attach" = yes ]; then
    # One shared terminal for capability checks. The installer still decides
    # whether its release policy and terminal environment allow questions.
    /bin/sh "$installer" "$@" 0<>/dev/tty 1>&0 2>&0
  else
    /bin/sh "$installer" "$@"
  fi
}
