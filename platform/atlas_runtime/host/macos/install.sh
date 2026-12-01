#!/bin/zsh
# Installs, or brings up to date, this Mac's Runtime launch agents from this checkout:
#   ~/.config/atlas-runtime/{start,secret,fly-proxy,code}.sh copies of the scripts next to this one
#   ~/Library/LaunchAgents/com.mimbre.atlas-runtime.plist    runs start.sh at login, and a
#                                                            minute after each failed run
#   ~/Library/LaunchAgents/com.mimbre.atlas-fly-proxy.plist  keeps fly-proxy.sh running (only
#                                                            with "fly_proxy" in machine.json)
#   ~/Library/LaunchAgents/com.mimbre.atlas-code.plist       keeps code.sh running: the Code
#                                                            service of the installed release
#                                                            (only with "code" in machine.json),
#                                                            with its home's config.json and
#                                                            runtime.token, and the Runtime
#                                                            home's code.json pointing at it
# Machine-specific settings stay in ~/.config/atlas-runtime/machine.json (machine.example.json).
# Idempotent: unchanged files are left alone; an agent is (re)loaded only when its plist changed
# or it is not loaded. It never stops or restarts a running Runtime.
# Usage: install.sh [--dry-run]   (--dry-run checks and shows what would change)
set -eu
SRC=${0:A:h}
C=$HOME/.config/atlas-runtime
LA=$HOME/Library/LaunchAgents
LOGS=$HOME/Library/Logs
M=$C/machine.json
RUNTIME=com.mimbre.atlas-runtime
PROXY=com.mimbre.atlas-fly-proxy
CODE=com.mimbre.atlas-code
DRY=
case "${1:-}" in --dry-run) DRY=1 ;; "") ;; *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;; esac

die() { echo "install: $*" >&2; exit 1 }
[[ $(uname) == Darwin ]] || die "macOS only"
[[ -f $M ]] || die "no $M; start from $SRC/machine.example.json"
has() { /usr/bin/plutil -extract "$1" json -o /dev/null "$M" >/dev/null 2>&1 }
get() { /usr/bin/plutil -extract "$1" "${2:-raw}" -o - "$M" 2>/dev/null || die "$M: no $1" }
word() { local v; v=$(get $1); [[ $v =~ '^[A-Za-z0-9._/:-]+$' ]] || die "$M: $1 '$v' is not a plain name"; print -r -- $v }

MACHINE=$(word machine)
ENVIRONMENT=$(word environment)
[[ $ENVIRONMENT == (test|prod) ]] || die "$M: environment must be test or prod"
HOME_DIR=$(word runtime_home)
[[ $HOME_DIR == /* && -d $HOME_DIR ]] || die "$M: runtime_home $HOME_DIR is not an existing absolute directory"
WORKERS=$(get workers json)
[[ $WORKERS =~ '^\["[A-Za-z0-9._-]+"(,"[A-Za-z0-9._-]+")*\]$' ]] || die "$M: workers must be a nonempty list of worker IDs"
BUS_HOST=$(word bus.host)
[[ $(get bus.port) == <1-65535> ]] || die "$M: bus.port must be a port number"
on() { [[ $(/usr/bin/plutil -extract "$1" raw -o - "$M" 2>/dev/null) == true ]] }
# The token leaves this Mac only over TLS (the core's edge) or to its loopback (a Fly proxy).
on bus.tls || [[ $BUS_HOST == (127.0.0.1|localhost|::1) ]] ||
  die "$M: bus.host $BUS_HOST is not this Mac's loopback: set bus.tls true (the core's TLS edge)"
! on bus.tls || ! has fly_proxy || die "$M: a Fly proxy listens on loopback: no bus.tls with fly_proxy"
# Infisical only for a Fly proxy's token or a Bus token of the core secret.
if has infisical; then
  for k in domain project_id env path; do word infisical.$k >/dev/null; done
fi
! has fly_proxy || has infisical || die "$M: fly_proxy needs infisical (its Fly token comes from there)"
PATH_FOR_RUNTIME=$(get path)
PATH=$PATH_FOR_RUNTIME whence -p atlas-runtime >/dev/null || die "atlas-runtime is not on machine.json's path"
! has infisical || PATH=/opt/homebrew/bin:/usr/local/bin:$PATH whence -p infisical >/dev/null || die "infisical CLI not installed"
if has fly_proxy; then
  word fly_proxy.app >/dev/null
  [[ $(get fly_proxy.remote_port) == <1-65535> ]] || die "$M: fly_proxy.remote_port must be a port number"
  PATH=/opt/homebrew/bin:/usr/local/bin:$PATH whence -p fly >/dev/null || die "flyctl (fly) not installed"
fi
if has code; then
  CODE_HOME=$(word code.home)
  [[ $CODE_HOME == /* ]] || die "$M: code.home $CODE_HOME is not an absolute path"
  [[ ${CODE_HOME:A} != ${HOME_DIR:A} ]] || die "$M: code.home must not be the Runtime home"
  [[ $(get code.config.port) == <1-65535> ]] || die "$M: code.config.port must be a port number (code.json names it)"
  has code.config.repositories || die "$M: code.config.repositories: the repositories Code serves"
  # The Code release is the installed Runtime release's: a CLI built from a checkout has none.
  ROOT=$(PATH=$PATH_FOR_RUNTIME atlas-runtime version | /usr/bin/plutil -extract root raw -o - - 2>/dev/null) ||
    die "atlas-runtime version names no release"
  [[ -x $ROOT/code/bin/atlas_code ]] ||
    die "no atlas_code release in $ROOT: install a released build (atlas-runtime service update --build BUILD)"
  PATH=$PATH_FOR_RUNTIME whence -p erl >/dev/null || die "erl is not on machine.json's path (the Code release carries no ERTS)"
  # It boots on this Mac's Erlang (in the tree, as code.sh runs it), which must be the one it was built with.
  WANT=$(<$ROOT/code/releases/start_erl.data); WANT=${WANT%% *}
  HAVE=$(cd $ROOT && PATH=$PATH_FOR_RUNTIME erl -noshell -eval 'io:format("~s",[erlang:system_info(version)]),halt().' 2>/dev/null) || HAVE=none
  [[ $HAVE == $WANT ]] || die "the Code release needs ERTS $WANT (the Erlang of $ROOT/.tool-versions); erl here runs $HAVE"
fi
if has infisical; then
  for s in atlas-infisical-client-id atlas-infisical-client-secret; do
    security find-generic-password -a "$MACHINE" -s $s >/dev/null 2>&1 ||
      die "no keychain item $s for account $MACHINE: security add-generic-password -a $MACHINE -s $s -w"
  done
elif ! on bus.registered; then
  die "$M: no infisical and no registered Bus token (bus.registered): the Bus token comes from one of them"
fi
if on bus.registered; then
  on bus.tls || die "$M: a registered Bus token goes only over TLS (bus.tls true)"
  [[ -s $C/bus.token && $(stat -f %Lp $C/bus.token) == 600 ]] ||
    die "no $C/bus.token (mode 600): run the install command from Control again"
fi
# A Mac installed before keeps its Runtime's credentials in the Runtime home, which workers of
# other homes may not deny: it keeps working, until the operator migrates it.
[[ $(/usr/bin/plutil -extract credentials raw -o - "$M" 2>/dev/null) == root ]] ||
  echo "install: warning: $M has no \"credentials\": \"root\": the Runtime reads its credentials from its home, where workers of other Runtime homes may read them; migrate them (README, Credential layout and migration)" >&2
[[ -z ${ATLAS_RUNTIME_HOME:-} || ${ATLAS_RUNTIME_HOME:A} == ${HOME_DIR:A} ]] ||
  echo "install: warning: shell ATLAS_RUNTIME_HOME=$ATLAS_RUNTIME_HOME differs from runtime_home $HOME_DIR" >&2

# What an agent's bin/check needs and cannot install in its sandbox, which has no network: ripgrep,
# the Python packages of the Rela scripts and the pinned rela in the tools folder ~/.cache/atlas
# (the machine's pinned tools, read-only in the worker sandbox). Installed here when missing, on the path the Runtime gives its workers.
REPO=${SRC:h:h:h:h}
toolchain() {
  if [[ -n $DRY ]]; then echo "would $1"; else echo "$1"; eval "$2" || die "could not $1"; fi
}
PATH=$PATH_FOR_RUNTIME whence -p rg >/dev/null ||
  toolchain "install ripgrep" "PATH=/opt/homebrew/bin:/usr/local/bin:\$PATH brew install -q ripgrep"
[[ -n $DRY ]] || PATH=$PATH_FOR_RUNTIME whence -p rg >/dev/null || die "rg is not on machine.json's path"
REQUIREMENTS=$REPO/platform/atlas_facts/rela/scripts/requirements.txt
PATH=$PATH_FOR_RUNTIME python3 -m pip install --dry-run --no-index --no-cache-dir --disable-pip-version-check \
  --break-system-packages -q -r $REQUIREMENTS >/dev/null 2>&1 ||
  toolchain "install the Python packages of $REQUIREMENTS" \
    "PATH=\$PATH_FOR_RUNTIME python3 -m pip install -q --disable-pip-version-check --break-system-packages -r \$REQUIREMENTS"
START_TEST=$REPO/platform/atlas_facts/rela/scripts/start-test.sh
RELA=$HOME/.cache/atlas/rela-$(sed -n 's/^version=//p' $START_TEST)
[[ -x $RELA/rela ]] || toolchain "install the pinned rela into $RELA" "ATLAS_RELA_BIN=\$RELA \$START_TEST install"

T=$(mktemp -d "${TMPDIR:-/tmp}/atlas-install.XXXXXX"); trap 'rm -rf $T' EXIT
typeset -A CHANGED
# place FILE DEST MODE [LABEL]: installs FILE as DEST unless identical; marks LABEL changed.
place() {
  cmp -s "$1" "$2" 2>/dev/null && return 0
  [[ -n ${4:-} ]] && CHANGED[$4]=1
  if [[ -n $DRY ]]; then
    echo "would write $2"; [[ -f $2 ]] && { diff -u "$2" "$1" || true }
  else
    install -m $3 "$1" "$2"; echo "wrote $2"
  fi
}
# agent LABEL SCRIPT [KeepAlive XML]: the launch agent's plist.
agent() {
  cat <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$1</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/zsh</string>
		<string>$C/$2</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>$HOME</string>
	</dict>
	<key>RunAtLoad</key>
	<true/>$3
	<key>StandardOutPath</key>
	<string>$LOGS/${1#com.mimbre.}${4:-}.log</string>
	<key>StandardErrorPath</key>
	<string>$LOGS/${1#com.mimbre.}${4:-}.log</string>
</dict>
</plist>
P
}
loaded() { launchctl print gui/$UID/$1 >/dev/null 2>&1 }
load() {
  [[ -z ${CHANGED[$1]:-} ]] && loaded $1 && return 0
  if [[ -n $DRY ]]; then echo "would (re)load $1"; return 0; fi
  launchctl bootout gui/$UID/$1 2>/dev/null || true
  for i in {1..50}; do loaded $1 || break; sleep 0.1; done
  launchctl bootstrap gui/$UID $LA/$1.plist
  echo "loaded $1"
}
unload() {
  [[ -f $LA/$1.plist ]] || loaded $1 || return 0
  if [[ -n $DRY ]]; then echo "would unload and remove $1"; return 0; fi
  launchctl bootout gui/$UID/$1 2>/dev/null || true
  rm -f $LA/$1.plist; echo "removed $1"
}

if [[ -z $DRY ]]; then mkdir -p -m 700 $C; mkdir -p $LA $LOGS; fi
place $SRC/secret.sh $C/secret.sh 700
place $SRC/start.sh $C/start.sh 700
# start.sh exits 0 once the service started; a failure (no Bus token yet after a reboot) is
# tried again a minute later, never sooner, and never after a success.
agent $RUNTIME start.sh '
	<key>AbandonProcessGroup</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>60</integer>' -start > $T/runtime.plist
place $T/runtime.plist $LA/$RUNTIME.plist 644 $RUNTIME
if has fly_proxy; then
  place $SRC/fly-proxy.sh $C/fly-proxy.sh 700
  agent $PROXY fly-proxy.sh '
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>10</integer>' > $T/proxy.plist
  place $T/proxy.plist $LA/$PROXY.plist 644 $PROXY
  load $PROXY
else
  unload $PROXY
  [[ -n $DRY || ! -f $C/fly-proxy.sh ]] || rm -f $C/fly-proxy.sh
fi
if has code; then
  if [[ -z $DRY ]]; then mkdir -p -m 700 $CODE_HOME; chmod 700 $CODE_HOME; fi
  /usr/bin/plutil -extract code.config json -o $T/config.json $M
  place $T/config.json $CODE_HOME/config.json 600 $CODE
  # Code's runtime token: made once, never replaced (the Runtime reads it through code.json).
  if [[ ! -f $CODE_HOME/runtime.token ]]; then
    if [[ -n $DRY ]]; then echo "would write $CODE_HOME/runtime.token (a new token)"
    else (umask 077; /usr/bin/openssl rand -hex 32 > $CODE_HOME/runtime.token); CHANGED[$CODE]=1; echo "wrote $CODE_HOME/runtime.token"; fi
  fi
  printf '{"url":"http://127.0.0.1:%s","token_file":"%s"}\n' "$(get code.config.port)" "$CODE_HOME/runtime.token" > $T/code.json
  place $T/code.json $HOME_DIR/code.json 600
  place $SRC/code.sh $C/code.sh 700 $CODE
  agent $CODE code.sh '
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>10</integer>' > $T/code.plist
  place $T/code.plist $LA/$CODE.plist 644 $CODE
  load $CODE
elif grep -qF "$C/code.sh" $LA/$CODE.plist 2>/dev/null; then
  # Only an agent this script wrote; a hand-made com.mimbre.atlas-code is left alone.
  unload $CODE
  [[ -n $DRY || ! -f $C/code.sh ]] || rm -f $C/code.sh
fi
load $RUNTIME
