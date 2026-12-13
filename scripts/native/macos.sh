#!/bin/sh
# Embedded in the signed stage. All six arguments arrive as data, never code.
set -u
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
exec </dev/null
[ "$#" -eq 6 ] || exit 1
payload=$1 format=$2 team=$3 member=$4 mode=$5 expected=$6
case "$payload" in /*."$format") ;; *) exit 1 ;; esac
[ -f "$payload" ] && [ ! -L "$payload" ] || exit 1
case "$team" in *[!A-Z0-9]*) exit 1 ;; esac
[ "${#team}" -eq 10 ] || exit 1
case "$mode" in verify|launch) ;; *) exit 1 ;; esac
trap 'exit 3' HUP INT TERM

assess() {
  # A local policy exception alone must never authorize a handoff.
  result=$(/usr/sbin/spctl --assess --ignore-cache --no-cache --raw "$@") || return 1
  verdict=$(printf '%s\n' "$result" | /usr/bin/plutil -extract assessment:verdict raw -) || return 1
  source=$(printf '%s\n' "$result" | /usr/bin/plutil -extract assessment:authority.assessment:authority:source raw -) || return 1
  [ "$verdict" = true ] && [ "$source" = 'Notarized Developer ID' ]
}

application() {
  # Apple TN3127. Require the Developer ID intermediate, Application leaf
  # extension and this publisher's Team ID on the signed image or bundle.
  /usr/bin/codesign --verify --strict --deep \
    -R="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$team\"" "$1"
}

package() {
  # pkgutil lists the signer first. Match its whole Team ID suffix, never
  # a substring of the organization name or another certificate in the chain.
  signature=$(/usr/sbin/pkgutil --check-signature "$1") || return 1
  printf '%s\n' "$signature" | /usr/bin/awk -v team="$team" '
    /^[[:space:]]*1\./ {
      if (++leaves > 1 || !/^[[:space:]]*1\. Developer ID Installer: .+ / ||
          $NF != "(" team ")") exit 1
    }
    END { if (leaves != 1) exit 1 }
  ' && assess --type install "$1"
}

check_bytes() {
  actual=$(/usr/bin/openssl dgst -sha256 -r <"$payload") || return 1
  [ "${actual%% *}" = "$expected" ]
}

# Called by the DMG exit trap.
# shellcheck disable=SC2329
detach() {
  status=$?
  trap - 0
  trap '' HUP INT TERM
  # The private mount point was absent before attach. hdiutil removes it
  # when ejected. Never force an in-use volume off the system.
  for delay in 0 1 2; do
    if [ "$delay" -gt 0 ]; then /bin/sleep "$delay"; fi
    [ ! -L "$mount" ] || exit 4
    [ -d "$mount" ] || exit "$status"
    /usr/bin/hdiutil detach -quiet "$mount" && exit "$status"
  done
  printf 'Could not eject the installer image at %s. Close it and eject it manually.\n' "$mount" >&2
  exit 4
}

case "$format" in
  pkg)
    [ -z "$member" ] || exit 1
    package "$payload" && check_bytes || exit 1
    target=$payload
    ;;
  dmg)
    case "$member" in
      .*|*/*|*:*|*\\*) exit 1 ;;
      *.app|*.pkg) ;;
      *) exit 1 ;;
    esac
    application "$payload" &&
      assess --type open --context context:primary-signature "$payload" &&
      check_bytes || exit 1
    mount=${payload%/*}/image
    [ ! -e "$mount" ] && [ ! -L "$mount" ] || exit 1
    trap detach 0
    # Defer cancellation until attach finishes so the exit trap can eject.
    (trap '' HUP INT TERM
     /usr/bin/hdiutil attach -quiet -readonly -nobrowse -noautoopen -verify \
       -noignorebadchecksums -stdinpass -mountpoint "$mount" "$payload") || exit 1
    target=$mount/$member
    [ ! -L "$mount" ] && [ ! -L "$target" ] || exit 1
    case "$member" in
      *.app) [ -d "$target" ] && application "$target" && assess --type execute "$target" || exit 1 ;;
      *.pkg) [ -f "$target" ] && package "$target" || exit 1 ;;
    esac
    ;;
  *) exit 1 ;;
esac

[ "$mode" = launch ] || exit 0
# Wait for a fresh GUI instance before removing its backing files. Installer
# handles authorization itself. open reports handoff, not installation status.
printf 'Verified Apple Team ID %s. Close the installer to finish.\n' "$team" >&2
(
  trap '' HUP INT TERM
  case "$target" in
    *.pkg) /usr/bin/open -n -W -a /System/Library/CoreServices/Installer.app "$target" ;;
    *.app) /usr/bin/open -n -W -a "$target" ;;
  esac
) || exit 2
exit 0
