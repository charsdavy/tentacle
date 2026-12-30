#!/bin/bash
set -euo pipefail
if [[ "${1:-}" != --install ]]; then
  echo 'Usage: host-install-launch-agent.sh --install /absolute/path/to/helpers [listen-address]' >&2
  echo 'Creates and loads a per-user LaunchAgent. Invoke only when automatic login startup is desired.' >&2
  exit 2
fi
HELPERS="${2:?absolute helpers directory required}"
LISTEN="${3:-127.0.0.1:8443}"
[[ "$HELPERS" = /* && -x "$HELPERS/tentacle-host" && -x "$HELPERS/tentacle-pty-host" ]] || { echo 'Missing host helpers' >&2; exit 1; }
STATE="$HOME/Library/Application Support/Tentacle/Host"
PLIST="$HOME/Library/LaunchAgents/com.tentacle.host.plist"
mkdir -p "$STATE" "$(dirname "$PLIST")"
chmod 700 "$STATE"
python3 - "$HELPERS" "$STATE" "$LISTEN" "$PLIST" <<'PY'
import os,plistlib,sys
helpers,state,listen,path=sys.argv[1:]
record={'Label':'com.tentacle.host','ProgramArguments':[helpers+'/tentacle-host','serve','--state-dir',state,'--listen',listen,'--pty-host',helpers+'/tentacle-pty-host'],'RunAtLoad':True,'KeepAlive':{'SuccessfulExit':False},'StandardOutPath':'/dev/null','StandardErrorPath':state+'/service.log','EnvironmentVariables':{'PATH':'/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin'}}
with open(path,'wb') as f: plistlib.dump(record,f)
os.chmod(path,0o600)
PY
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo 'Tentacle host LaunchAgent installed. Remove with launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/com.tentacle.host.plist, then delete that plist.'
