#!/bin/zsh
# Rebuild, re-sign and reinstall the iPhone app.
#
# With a free Apple ID, Xcode's signing profile lasts 7 days; after that the
# app refuses to open. Run this once a week (phone unlocked, Developer Mode
# on, cable or same Wi-Fi). App data and settings are kept.
#
#   ./resign.sh            # first paired iPhone
#   DEVICE="My iPhone" ./resign.sh   # pick a device by name or identifier
#   ./resign.sh --auto     # scheduled mode (launchd, 10:00 + 18:00): does
#                          # nothing until the signature on the phone has
#                          # < 3 days left, then
#                          # forces a fresh profile and installs (no launch)
#   ./resign.sh --install-schedule / --remove-schedule
#
# The signing team comes from .env (DEVELOPMENT_TEAM=...), never from here.
set -e
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

MODE="$1"
LABEL="local.extrascreen.resign"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/Extra Screen Dev/resign.log"
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"

if [[ "$MODE" == "--install-schedule" ]]; then
  mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$PWD/resign.sh</string><string>--auto</string>
  </array>
  <key>StartCalendarInterval</key><array>
    <dict><key>Hour</key><integer>10</integer><key>Minute</key><integer>0</integer></dict>
    <dict><key>Hour</key><integer>18</integer><key>Minute</key><integer>0</integer></dict>
  </array>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict></plist>
EOF
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  echo "Scheduled daily at 10:00 and 18:00 (runs at next wake if the Mac was asleep). Log: $LOG"
  exit 0
fi
if [[ "$MODE" == "--remove-schedule" ]]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$PLIST"
  echo "Schedule removed."
  exit 0
fi

notify() { osascript -e "display notification \"$1\" with title \"Extra Screen\"" 2>/dev/null || true; }
expiry_of() {  # ISO expiry date of a .mobileprovision / embedded profile
  security cms -D -i "$1" 2>/dev/null | plutil -extract ExpirationDate raw -o - - 2>/dev/null
}
seconds_left() {  # seconds until an ISO date (UTC)
  local t; t=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null) || { echo 0; return; }
  echo $(( t - $(date +%s) ))
}

BUNDLE_ID="local.extrascreen.ios"
DERIVED="../build/dd-ios"
APP="$DERIVED/Build/Products/Debug-iphoneos/OpenSidecariOS.app"
MIN_DAYS="${MIN_DAYS:-3}"  # --auto re-signs when fewer days than this are left
# Written only after a successful install, so they describe what is on the
# phone (not just what was built). Missing = unknown = re-sign.
STATE_EXPIRY="$DERIVED/installed-expiry"
STATE_DEVICE="$DERIVED/installed-device"

if [[ "$MODE" == "--auto" ]]; then
  trap 'rc=$?; (( rc )) && notify "Re-sign failed — run ./resign.sh by hand (see resign.log)."' EXIT
  echo "--- $(date '+%F %T') auto check"
  CURRENT=$(cat "$STATE_EXPIRY" 2>/dev/null || true)
  if [[ -n "$CURRENT" ]] && (( $(seconds_left "$CURRENT") > MIN_DAYS*24*3600 )); then
    echo "Signature valid until $CURRENT — nothing to do."
    exit 0
  fi
fi

if [[ ! -f .env ]]; then
  echo "Missing .env — create it with: DEVELOPMENT_TEAM=<your team id>"
  exit 1
fi
set -a; . ./.env; set +a
if [[ -z "$DEVELOPMENT_TEAM" ]]; then
  echo "DEVELOPMENT_TEAM is empty in .env"
  exit 1
fi

# Find the phone: $DEVICE if given, else the one last installed to (if still
# paired), else a connected one, else the first paired one.
if [[ -z "$DEVICE" ]]; then
  JSON=$(mktemp)
  xcrun devicectl list devices --json-output "$JSON" >/dev/null 2>&1 || true
  LAST_DEVICE=$(cat "$STATE_DEVICE" 2>/dev/null || true)
  DEVICE=$(python3 - "$JSON" "$LAST_DEVICE" <<'PY'
import json, sys
try:
    devices = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception:
    devices = []
phones = [d for d in devices if d.get("hardwareProperties", {}).get("platform") == "iOS"]
# Prefer one that is connected right now.
phones.sort(key=lambda d: d.get("connectionProperties", {}).get("tunnelState") != "connected")
phones.sort(key=lambda d: d.get("identifier") != sys.argv[2])  # stable: last device first
print(phones[0]["identifier"] if phones else "")
PY
)
  rm -f "$JSON"
  if [[ -z "$DEVICE" ]]; then
    echo "No paired iPhone found. Plug it in once, trust this Mac, then retry."
    exit 1
  fi
fi

if [[ "$MODE" == "--auto" ]]; then
  # Xcode keeps reusing a cached profile while it is still valid, so drop the
  # cached profile(s) for this app to force a fresh 7-day one.
  for f in "$PROFILES"/*.mobileprovision(N); do
    if security cms -D -i "$f" 2>/dev/null \
        | plutil -extract Entitlements.application-identifier raw -o - - 2>/dev/null \
        | grep -q "\.$BUNDLE_ID\$"; then
      rm -f "$f"
    fi
  done
fi

echo "==> Building and signing ($BUNDLE_ID)…"
xcodegen generate -q
xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecariOS \
  -configuration Debug -destination generic/platform=iOS \
  -derivedDataPath "$DERIVED" -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  build -quiet

echo "==> Installing on the phone…"
xcrun devicectl device install app --device "$DEVICE" "$APP" >/dev/null

EXPIRES=$(expiry_of "$APP/embedded.mobileprovision" || true)
print -r -- "$EXPIRES" > "$STATE_EXPIRY"
print -r -- "$DEVICE" > "$STATE_DEVICE"
EXPIRES="${EXPIRES:-unknown}"

if [[ "$MODE" == "--auto" ]]; then
  echo "Re-signed and installed. Valid until: $EXPIRES"
  notify "iPhone app re-signed (valid until ${EXPIRES%%T*}) — reopen Extra Screen on the phone."
  exit 0
fi

echo "==> Launching…"
if ! xcrun devicectl device process launch --terminate-existing \
    --device "$DEVICE" "$BUNDLE_ID" >/dev/null 2>&1; then
  echo "Installed, but could not launch — unlock the phone and open Extra Screen."
fi

echo "Done. Signature valid until: $EXPIRES"
