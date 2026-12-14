#!/bin/sh
# Embedded publisher helper. Credentials stay in the publisher's keychain.
set -eu
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
exec </dev/null

fail() {
  printf 'macOS packaging failed. %s\n' "$1" >&2
  exit 1
}

[ "$#" -eq 5 ] || fail 'Expected input, output, bundle ID, signing identity and notary profile.'
input=$1 output=$2 bundle=$3 identity=$4 profile=$5
case "$input$output$identity$profile" in *[[:cntrl:]]*) fail 'Invalid control character.' ;; esac
case "$bundle" in
  [.-]*|*[.-]|*..*|*.-*|*-.*|*[!a-zA-Z0-9.-]*) fail 'Invalid bundle ID.' ;;
  *.*) ;;
  *) fail 'Use a reverse DNS bundle ID.' ;;
esac

# Both dashes are required for local tests. Any signing or notary error is fatal.
if [ "$identity" = - ] && [ "$profile" = - ]; then
  timestamp=--timestamp=none
  publisher=
else
  case "$profile" in ''|-*) fail 'Specify a notarytool keychain profile.' ;; esac
  case "$identity" in
    'Developer ID Application: '?*' ('??????????')') ;;
    *) fail 'Specify the full Developer ID Application identity, including Team ID.' ;;
  esac
  team=${identity##*(}
  team=${team%)}
  case "$team" in *[!A-Z0-9]*) fail 'Invalid Team ID.' ;; esac
  [ "${#team}" -eq 10 ] || fail 'Invalid Team ID.'
  timestamp=--timestamp
  # TN3127. Verify the Apple intermediate, Developer ID Application leaf and team.
  publisher=" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$team\""
fi

cwd=$(/bin/pwd -P)
case "$input" in /*) ;; *) input=$cwd/$input ;; esac
case "$output" in /*) ;; *) output=$cwd/$output ;; esac
[ -f "$input" ] && [ ! -L "$input" ] || fail 'Expected an installer executable.'
[ ! -e "$output" ] && [ ! -L "$output" ] || fail 'Output already exists.'
parent=${output%/*}/
leaf=${output##*/}
case "$leaf" in
  ''|.*|-*|*:*|*\\*) fail 'Invalid output name.' ;;
  *.app) kind=app ;;
  *.dmg) kind=dmg ;;
  *) kind=cli ;;
esac

# Stage on the same volume. Move into the parent by basename so even a
# directory appearing at the final path cannot absorb a nested installer.
work=$(/usr/bin/mktemp -d "${parent}.rhun.XXXXXXXX")
trap '/bin/rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
/bin/mkdir -m 755 "$work/product"
artifact=$work/product/$leaf
if [ "$kind" = cli ]; then
  target=$artifact
  executable=$target
else
  name=${leaf%.*}
  target=$work/product/$name.app
  contents=$target/Contents
  executable=$contents/MacOS/Installer
  /bin/mkdir -m 755 "$target" "$contents" "$contents/MacOS"
  plist=$contents/Info.plist
  /usr/bin/plutil -create xml1 "$plist"
  /usr/bin/plutil -insert CFBundleIdentifier -string "$bundle" "$plist"
  /usr/bin/plutil -insert CFBundleName -string "$name" "$plist"
  /usr/bin/plutil -insert CFBundleDisplayName -string "$name" "$plist"
  /usr/bin/plutil -insert CFBundleExecutable -string Installer "$plist"
  /usr/bin/plutil -insert CFBundlePackageType -string APPL "$plist"
  /usr/bin/plutil -insert CFBundleVersion -string 1 "$plist"
  /usr/bin/plutil -insert CFBundleShortVersionString -string 1.0 "$plist"
  /usr/bin/plutil -insert LSMinimumSystemVersion -string 12.0 "$plist"
  /usr/bin/plutil -insert NSHighResolutionCapable -bool YES "$plist"
  /bin/chmod 644 "$plist"
fi
/usr/bin/install -m 755 "$input" "$executable"
case "$(/usr/bin/lipo -archs "$executable")" in
  'x86_64 arm64'|'arm64 x86_64') ;;
  *) fail 'Expected a Universal 2 Mach-O executable.' ;;
esac
headers=$(/usr/bin/otool -arch all -hv "$executable")
printf '%s\n' "$headers" | /usr/bin/awk '
  $1 == "MH_MAGIC_64" && $5 == "EXECUTE" { arch[$2]++ }
  END { exit !(arch["ARM64"] == 1 && arch["X86_64"] == 1) }
' || fail 'Expected two executable Mach-O slices.'

sign() {
  path=$1 identifier=$2
  shift 2
  # Permit other users to read the generated bundle signature.
  (umask 022
    /usr/bin/codesign --force --sign "$identity" "$timestamp" --identifier "$identifier" "$@" "$path")
  requirement="identifier \"$identifier\"$publisher"
  /usr/bin/codesign --verify --all-architectures --strict -R="$requirement" "$path"
}

submit() {
  if /usr/bin/xcrun notarytool submit "$1" --keychain-profile "$profile" \
    --wait --timeout 30m --output-format plist >"$work/notary.plist"; then
    status=$(/usr/bin/plutil -extract status raw -expect string "$work/notary.plist")
    if [ "$status" = Accepted ]; then return 0; fi
  fi
  # Preserve the submission ID for notarytool log even on a nonzero exit.
  /usr/bin/plutil -p "$work/notary.plist" >&2 || :
  fail 'Apple did not accept the submission.'
}

staple() {
  (umask 022
    /usr/bin/xcrun stapler staple "$path")
  /usr/bin/xcrun stapler validate "$path"
  /usr/bin/codesign --verify --all-architectures --strict -R="$requirement" "$path"
  /usr/sbin/spctl --assess --ignore-cache --no-cache --raw "$@" "$path" >"$work/assessment.plist"
  verdict=$(/usr/bin/plutil -extract assessment:verdict raw "$work/assessment.plist")
  source=$(/usr/bin/plutil -extract assessment:authority.assessment:authority:source raw "$work/assessment.plist")
  [ "$verdict" = true ] && [ "$source" = 'Notarized Developer ID' ] || fail 'Gatekeeper rejected the installer.'
}

sign "$target" "$bundle" --options runtime
if [ "$identity" != - ]; then
  /usr/bin/ditto -c -k --sequesterRsrc "$work/product" "$work/submission.zip"
  submit "$work/submission.zip"
  if [ "$kind" = cli ]; then
    # Apple issues tickets for standalone executables but cannot staple them.
    /usr/bin/codesign --verify --all-architectures --strict --check-notarization \
      -R="$requirement and notarized" "$target"
  else
    staple --type execute
    if [ -x /usr/bin/syspolicy_check ]; then
      /usr/bin/syspolicy_check distribution "$target"
    fi
  fi
fi

if [ "$kind" = dmg ]; then
  # The app inside the signed, read-only disk image already carries its ticket.
  artifact=$work/$leaf
  /usr/bin/hdiutil create -quiet -fs HFS+ -format UDZO -volname "$name" \
    -srcfolder "$work/product" "$artifact"
  /bin/chmod 644 "$artifact"
  sign "$artifact" "$bundle.dmg"
  if [ "$identity" != - ]; then
    submit "$artifact"
    staple --type open --context context:primary-signature
  fi
fi

/bin/mv -n "$artifact" "$parent"
[ ! -e "$artifact" ] || fail 'Output already exists.'
