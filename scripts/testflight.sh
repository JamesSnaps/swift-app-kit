#!/bin/sh
# Archives an iOS app's Release build and uploads it to App Store Connect for TestFlight,
# or exports an .ipa (an App Store one, or ad hoc for registered devices) and can install
# that on a plugged-in device. One script for every app, so a fix lands once. See the
# README, "scripts/testflight.sh", for setting up the key and a GitHub Actions example.
#
#   testflight.sh --scheme MyApp --app myapp                     # archive and upload
#   testflight.sh --project-dir ios --scheme MyApp --app myapp   # the Xcode project is in ios/
#   UPLOAD=0 testflight.sh …           # archive and export an App Store .ipa only
#   ARCHIVE=build/MyApp-<build>.xcarchive testflight.sh …   # upload an existing archive
#   ADHOC=1 testflight.sh …            # an ad hoc .ipa, for devices registered with the team
#   ADHOC=1 INSTALL="<device name or UDID>" testflight.sh …   # ...and install it on that device
#   DRY_RUN=1 testflight.sh …          # print what it would do, archive nothing
#
# Run testflight.sh --help for every option.
set -eu

usage() {
  cat <<'EOF'
Usage: testflight.sh --scheme NAME --app NAME [options]

  --scheme NAME        The scheme to archive (SCHEME). Also names the archive: NAME-<build>.xcarchive.
  --app NAME           Reads the App Store Connect key's ids from ~/.appstoreconnect/NAME.env
                       (ASC_APP). ASC_ENV=<file> names the file outright instead.
  --project FILE       The .xcodeproj (PROJECT). Default: <scheme>.xcodeproj.
  --project-dir DIR    The folder with the project, and project.yml if XcodeGen makes it
                       (PROJECT_DIR). Default: the current folder.
  --build-dir DIR      Where archives, exports and ExportOptions go (BUILD_DIR). Default: build,
                       inside the project folder. Relative paths are from the project folder.
  -h, --help           This text.

Environment:
  UPLOAD=0             Export an .ipa instead of uploading.
  ARCHIVE=<path>       Upload or export this archive instead of making one (no xcodegen, no archive).
  BUILD=<number>       The build number. Default: the time, yyyymmddHHMM in UTC.
  ADHOC=1              An ad hoc .ipa (method release-testing) for registered devices. Never uploads.
  INSTALL=<device>     After exporting, install on this device (name or UDID): devicectl, or
                       Apple Configurator's cfgutil if devicectl can't (Developer Mode off).
  TEAM_ID=<id>         The team for ExportOptions. Default: the archive's team, or
                       DEVELOPMENT_TEAM from the project's Release build settings.
  ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH
                       The API key (usually from the .env file). ASC_KEY_PATH defaults to
                       ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8.
  XCODEGEN=0           Don't run `xcodegen generate` even though project.yml is there.
  DRY_RUN=1            Resolve everything (generating the project and reading the team), write
                       ExportOptions, print the archive and export commands, and stop.
EOF
}

die() { echo "testflight.sh: $*" >&2; exit 1; }

# Options win over the environment.
while [ $# -gt 0 ]; do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --scheme|--app|--project|--project-dir|--build-dir)
      [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"
      case $1 in
        --scheme) SCHEME=$2 ;;
        --app) ASC_APP=$2 ;;
        --project) PROJECT=$2 ;;
        --project-dir) PROJECT_DIR=$2 ;;
        --build-dir) BUILD_DIR=$2 ;;
      esac
      shift 2 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

[ -n "${SCHEME:-}" ] || { usage >&2; die "--scheme (or SCHEME) is required"; }
[ -n "${ASC_APP:-}" ] || [ -n "${ASC_ENV:-}" ] || { usage >&2; die "--app (or ASC_APP, or ASC_ENV) is required"; }
PROJECT=${PROJECT:-$SCHEME.xcodeproj}
PROJECT_DIR=${PROJECT_DIR:-.}
BUILD_DIR=${BUILD_DIR:-build}
DRY_RUN=${DRY_RUN:-0}

cd "$PROJECT_DIR" || die "no folder $PROJECT_DIR"
# Xcode's export copies with whichever rsync comes first; Homebrew's 3.x breaks
# it ("Copy failed", rsync "syntax or usage error"), so the system tools go first.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
mkdir -p "$BUILD_DIR"

# Signing and upload use an App Store Connect API key when there is one, so they don't
# depend on the account signed in to Xcode (Xcode 27.1 stopped sharing that with
# xcodebuild, which then fails with "No Accounts" or falls back to a wildcard profile
# with no Push or App Group). Keys are team-wide, so every app of a team can share one.
ASC_ENV=${ASC_ENV:-$HOME/.appstoreconnect/$ASC_APP.env}
if [ -f "$ASC_ENV" ]; then
  # shellcheck disable=SC1090  # the app's own file, named at run time
  . "$ASC_ENV"
else
  echo "No $ASC_ENV: signing with the account signed in to Xcode, which may fail with \"No Accounts\"." >&2
fi
KEY=""
if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ]; then
  KEY=${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}
  [ -f "$KEY" ] || die "no API key at $KEY"
  echo "Signing with App Store Connect API key $ASC_KEY_ID"
fi

# xcodebuild, with the API key when there is one. The key's options go first.
xcb() {
  if [ -n "$KEY" ]; then
    xcodebuild -authenticationKeyPath "$KEY" -authenticationKeyID "$ASC_KEY_ID" \
      -authenticationKeyIssuerID "$ASC_ISSUER_ID" "$@"
  else
    xcodebuild "$@"
  fi
}

# Runs a command, or only prints it on a dry run.
run() {
  if [ "$DRY_RUN" = 1 ]; then
    printf 'Would run:'
    if [ "$1" = xcb ]; then
      shift
      printf ' xcodebuild'
      [ -z "$KEY" ] || printf ' -authenticationKeyPath %s -authenticationKeyID %s -authenticationKeyIssuerID %s' "$KEY" "$ASC_KEY_ID" "$ASC_ISSUER_ID"
    fi
    printf ' %s' "$@"; printf '\n'
  else
    "$@"
  fi
}

if [ -n "${ARCHIVE:-}" ]; then
  [ -d "$ARCHIVE" ] || die "no archive at $ARCHIVE"
  BUILD=$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleVersion' "$ARCHIVE/Info.plist")
  SKIP_ARCHIVE=1
else
  BUILD=${BUILD:-$(date -u +%Y%m%d%H%M)}
  ARCHIVE=$BUILD_DIR/$SCHEME-$BUILD.xcarchive
  SKIP_ARCHIVE=""
fi

DESTINATION=$([ "${UPLOAD:-1}" = 1 ] && echo upload || echo export)
METHOD=app-store-connect
EXPORT=$BUILD_DIR/export-$BUILD
if [ -n "${ADHOC:-}" ] && [ "$ADHOC" != 0 ]; then
  METHOD=release-testing  # Xcode's name for ad hoc
  DESTINATION="export"
  EXPORT=$BUILD_DIR/export-adhoc-$BUILD
fi
[ -z "${INSTALL:-}" ] || [ "$DESTINATION" = export ] || die "INSTALL needs an .ipa: add ADHOC=1 (or UPLOAD=0)"

if [ -z "$SKIP_ARCHIVE" ] && [ -f project.yml ] && [ "${XCODEGEN:-1}" != 0 ]; then
  xcodegen generate
fi

# The team, which ExportOptions needs, comes from the app rather than from this script.
if [ -z "${TEAM_ID:-}" ] && [ -n "$SKIP_ARCHIVE" ]; then
  TEAM_ID=$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:Team' "$ARCHIVE/Info.plist" 2>/dev/null || true)
fi
if [ -z "${TEAM_ID:-}" ]; then
  [ -d "$PROJECT" ] || die "no $PROJECT in $(pwd) to read DEVELOPMENT_TEAM from: set TEAM_ID"
  TEAMS=$(xcodebuild -showBuildSettings -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
    -destination 'generic/platform=iOS' |
    awk '$1 == "DEVELOPMENT_TEAM" && $2 == "=" && $3 != "" { print $3 }' | sort -u)
  case $TEAMS in
    "") die "no DEVELOPMENT_TEAM in $PROJECT's Release settings for $SCHEME: set it there, or TEAM_ID" ;;
    *"
"*) die "the targets of $SCHEME have different teams ($(echo "$TEAMS" | tr '\n' ' ')): set TEAM_ID" ;;
  esac
  TEAM_ID=$TEAMS
fi

echo "Scheme $SCHEME in $(pwd)/$PROJECT, build $BUILD, team $TEAM_ID, $METHOD, $DESTINATION"

if [ -z "$SKIP_ARCHIVE" ]; then
  run xcb -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" \
    -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$BUILD" archive -quiet
fi

OPTIONS=$BUILD_DIR/ExportOptions-$METHOD.plist
cat > "$OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>$METHOD</string>
  <key>destination</key><string>$DESTINATION</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
[ "$DRY_RUN" = 1 ] && { echo "$OPTIONS:"; cat "$OPTIONS"; }

run xcb -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$OPTIONS" \
  -exportPath "$EXPORT" -allowProvisioningUpdates

if [ "$DRY_RUN" = 1 ]; then
  [ -n "${INSTALL:-}" ] && echo "Would install $EXPORT/*.ipa on $INSTALL"
  echo "Dry run: nothing archived, exported or uploaded."
  exit 0
fi

echo "Build $BUILD: $DESTINATION done."
[ "$DESTINATION" = upload ] && exit 0

IPA=""
for f in "$EXPORT"/*.ipa; do [ -f "$f" ] && IPA=$f && break; done
[ -n "$IPA" ] || die "no .ipa in $EXPORT"
echo "$IPA"

# INSTALL is a device's name or UDID. devicectl installs (and replaces) the app; it wants an
# .app, not an .ipa, and Developer Mode on, which an ad hoc app needs to open anyway. Without
# Developer Mode, Apple Configurator can still put a first copy on over USB (it won't replace
# one that's there, though it says it did).
if [ -n "${INSTALL:-}" ]; then
  UNPACKED=$(mktemp -d)
  trap 'rm -rf "$UNPACKED"' EXIT
  ditto -x -k "$IPA" "$UNPACKED"
  APP=""
  for f in "$UNPACKED"/Payload/*.app; do [ -d "$f" ] && APP=$f && break; done
  [ -n "$APP" ] || die "no .app in $IPA"
  CFGUTIL="/Applications/Apple Configurator.app/Contents/MacOS/cfgutil"
  if ! xcrun devicectl device install app --device "$INSTALL" "$APP"; then
    [ -x "$CFGUTIL" ] || exit 1
    echo "devicectl couldn't install (Developer Mode off?): trying Apple Configurator" >&2
    ECID=$("$CFGUTIL" list | awk -v n="$INSTALL" '{ t = "Name: " n } substr($0, length($0) - length(t) + 1) == t || index($0, "UDID: " n) { print }' \
      | sed -E 's/.*ECID: (0x[0-9A-Fa-f]+).*/\1/' | head -1)
    [ -n "$ECID" ] || die "no \"$INSTALL\" plugged in (cfgutil list)"
    "$CFGUTIL" --ecid "$ECID" install-app "$IPA"
  fi
  echo "Installed on $INSTALL."
fi
