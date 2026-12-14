#!/bin/zsh
# Install LaunchAgents so the sidecar and sightd start at login and restart on crash.
# Uninstall: scripts/install-agents.sh --uninstall
set -e
ROOT=${0:A:h:h}
LA=~/Library/LaunchAgents
LOGS=~/Library/Logs/sight
if [[ $1 == --uninstall ]]; then
  for l in vlm sightd; do launchctl bootout gui/$UID $LA/local.sight.$l.plist 2>/dev/null || true; rm -f $LA/local.sight.$l.plist; done
  echo "removed"; exit 0
fi
mkdir -p $LOGS
(cd $ROOT/sightd && swift build -c release)
(cd $ROOT/sidecar && uv sync -q)
UV=$(command -v uv)
plist() { # label, workdir, args...
  local label=$1 dir=$2; shift 2
  local args=""; for a in "$@"; do args+="<string>$a</string>"; done
  cat > $LA/$label.plist <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>WorkingDirectory</key><string>$dir</string>
<key>ProgramArguments</key><array>$args</array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>ProcessType</key><string>Interactive</string>
<key>StandardOutPath</key><string>$LOGS/${label##*.}.log</string>
<key>StandardErrorPath</key><string>$LOGS/${label##*.}.log</string>
</dict></plist>
P
  launchctl bootout gui/$UID $LA/$label.plist 2>/dev/null || true
  launchctl bootstrap gui/$UID $LA/$label.plist
}
plist local.sight.vlm $ROOT/sidecar $UV run python server.py
plist local.sight.sightd $ROOT/sightd $ROOT/sightd/.build/release/sightd serve 7878
echo "installed. Grant Accessibility + Screen Recording to $ROOT/sightd/.build/release/sightd"
echo "(System Settings > Privacy & Security), then: launchctl kickstart -k gui/$UID/local.sight.sightd"
echo "logs: $LOGS"
