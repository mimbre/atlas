#!/bin/zsh
# bootstrap.sh: installs a Runtime on this Mac from a build Atlas released, with its Fly
# proxy and Code service (IS-Atlas-116, UC-Atlas-50). It is the command a supervisor runs on
# a Mac that has no Runtime; published next to the release as install-macos.sh (release.sh).
#
#   zsh install-macos.sh --build BUILD --environment test|prod --machine NAME \
#     --workers dev1,dev2 --source-url https://… --ask-tokens [options]
#
# Secrets never come from an argument (`ps` shows none). With --ask-tokens it asks on the
# terminal (/dev/tty, also when this script itself comes on stdin, as in curl … | zsh) for
# each token below that is not in the environment, with echo off, and never shows it: a
# token pasted there is no shell input, so no shell history keeps it (a history file is
# readable by workers). An empty answer keeps the one stored. The command `atlas runtime
# install` prints runs it so, and prints the two tokens to paste. A dry run asks nothing.
# The environment is for automation only: never set these on an interactive shell's
# command line, whose history keeps them.
#   ATLAS_WORK_SOURCE_TOKEN                     the credential the work source admits this
#                                               Runtime with; stored as ~/.config/atlas-
#                                               runtime/sources/SOURCE/token (0600), the
#                                               credential root every worker profile denies
#   ATLAS_BUS_TOKEN                             the token the core's Bus link admits this
#                                               machine with (registered through Control);
#                                               stored as ~/.config/atlas-runtime/bus.token
#                                               (0600), which every worker profile denies;
#                                               only over the TLS route (--bus-host)
#   INFISICAL_UNIVERSAL_AUTH_CLIENT_ID/_SECRET  this machine's Infisical identity, only with
#                                               --infisical-project-id (a Fly proxy's token,
#                                               or a Bus token of the core secret); stored in
#                                               the login keychain for secret.sh (or put
#                                               there first: README, "By hand")
# Each may be left out once it is stored. What it does, each step skipped when done already:
#   1. the keychain items, the Runtime home with its source credential, and a first
#      policy.json (version 1: the work source and the slots, no profile) when there is none.
#      Control's configuration of the machinery (version 2 and up) replaces it on the first
#      poll; the source itself is fixed at install (a configuration cannot move it);
#   2. the released build: downloads atlas-runtime-BUILD, checks its SHA-256 and installs it
#      with its own `atlas-runtime service update --build BUILD --restart none`
#      (~/.local/share/atlas-runtime/releases/BUILD, ~/.local/bin/atlas-runtime). A Mac
#      that runs another build is left alone: upgrade it through Control;
#      on a Mac installed before (its Runtime's credentials in a Runtime home, machine.json
#      without "credentials": "root"), then the migration: `atlas-runtime credentials
#      migrate` with the new credentials, which refuses while any Runtime process runs or its
#      launch agent is loaded, and while a credential found in the home has no new one;
#      it moves the Mac to the credential root and says what to revoke (README, "Credential
#      layout and migration");
#   3. ~/.config/atlas-runtime/machine.json from the arguments, and ATLAS_RUNTIME_HOME in
#      ~/.zshenv when that names none;
#   4. the release's install.sh: the Runtime, Fly proxy and Code launch agents, loaded.
# Running it again with the same arguments changes nothing (with --ask-tokens: given empty
# answers). --dry-run shows what it would do.
#
# Options (defaults in brackets):
#   --ask-tokens                  (ask for the tokens on the terminal, see above)
#   --source-name NAME [flow]  --git-url URL  --source-max-slots N [number of workers]
#   --runtime-home DIR [~/.local/state/atlas-runtime]  --path PATH [~/.local/bin:$PATH]
#   --bus-host HOST [127.0.0.1]  --bus-port PORT [7595]   the Bus route: the core's TLS edge
#                                (its tailnet name, port 7594; verified by name before the
#                                token is sent), or this Mac's loopback with a Fly proxy
#   --fly-app APP --fly-remote-port PORT        (both, with a loopback --bus-host: the Fly
#                                                proxy; it needs --infisical-project-id)
#   --infisical-domain URL [https://eu.infisical.com] --infisical-project-id ID (no Infisical without)
#   --infisical-env ENV [the environment] --infisical-path PATH [/runtimes/MACHINE]
#   --code-home DIR [~/.local/state/atlas-code]  --code-port PORT [7596]
#   --code-repository NAME=REMOTE (repeatable) [github.com/mimbre/atlas=https://github.com/mimbre/atlas.git]
#   --no-code                     (no Code service)
#   --releases URL|DIR [https://github.com/mimbre/atlas/releases/download]
set -eu
die() { echo "install: $*" >&2; exit 1 }
[[ $(uname) == Darwin && $(uname -m) == arm64 ]] || die "an Apple silicon Mac only (the release is darwin-arm64)"

typeset -A O
O=(source-name flow runtime-home $HOME/.local/state/atlas-runtime path "$HOME/.local/bin:$PATH"
  bus-host 127.0.0.1 bus-port 7595 infisical-domain https://eu.infisical.com
  code-home $HOME/.local/state/atlas-code code-port 7596
  releases https://github.com/mimbre/atlas/releases/download)
typeset -a REPOS
DRY= CODE=1 ASK=
while (( $# )); do
  case $1 in
    --dry-run) DRY=1; shift ;;
    --ask-tokens) ASK=1; shift ;;
    --no-code) CODE=; shift ;;
    --code-repository) (( $# > 1 )) || die "$1 needs a value"; REPOS+=$2; shift 2 ;;
    --(build|environment|machine|workers|source-url|source-name|git-url|source-max-slots|runtime-home|path|bus-host|bus-port|fly-app|fly-remote-port|infisical-domain|infisical-project-id|infisical-env|infisical-path|code-home|code-port|releases))
      (( $# > 1 )) || die "$1 needs a value"; O[${1#--}]=$2; shift 2 ;;
    *) die "unknown argument $1 (see the head of this script)" ;;
  esac
done
for k in build environment machine workers source-url; do
  [[ -n ${O[$k]:-} ]] || die "--$k is required"
done
INFISICAL=${O[infisical-project-id]:-}
[[ -n $INFISICAL || -z ${O[fly-app]:-}${O[fly-remote-port]:-} ]] || die "--fly-app needs --infisical-project-id: its Fly token comes from Infisical"
: ${O[infisical-env]:=${O[environment]}} ${O[infisical-path]:=/runtimes/${O[machine]}}
(( ${#REPOS} )) || REPOS=(github.com/mimbre/atlas=https://github.com/mimbre/atlas.git)

plain() { [[ $2 =~ '^[A-Za-z0-9._/:-]+$' ]] || die "--$1 '$2' is not a plain value" }
port() { [[ $2 == <1-65535> ]] || die "--$1 must be a port number" }
https() { [[ $2 =~ '^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$' ]] || die "--$1 must be an https:// URL" }
B=${O[build]}; [[ $B =~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' ]] || die "--build $B is no build name"
[[ ${O[environment]} == (test|prod) ]] || die "--environment must be test or prod"
plain machine ${O[machine]}
[[ ${O[workers]} =~ '^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$' ]] || die "--workers must be worker IDs, comma separated"
WORKERS=(${(s:,:)O[workers]})
[[ ${O[source-name]} =~ '^[a-z][a-z0-9_-]{0,63}$' && ${O[source-name]} != local ]] || die "--source-name must be a plain lower-case name, not local"
https source-url ${O[source-url]}
[[ -z ${O[git-url]:-} ]] || https git-url ${O[git-url]}
: ${O[source-max-slots]:=${#WORKERS}}
[[ ${O[source-max-slots]} == <0-> ]] || die "--source-max-slots must be a number"
H=${O[runtime-home]}; [[ $H == /* ]] || die "--runtime-home must be absolute"
[[ ${O[path]} =~ '^[A-Za-z0-9._/:@+-]+$' ]] || die "--path holds characters a PATH here may not (only letters, digits and ._/:@+-)"
for k in runtime-home code-home; do plain $k ${O[$k]}; done
plain bus-host ${O[bus-host]}; port bus-port ${O[bus-port]}
# The Bus route: TLS to the core's edge, or this Mac's loopback through a Fly proxy; the
# token never goes in the clear over a network.
BUS_TLS=1; [[ ${O[bus-host]} == (127.0.0.1|localhost|::1) ]] && BUS_TLS=
[[ -n $BUS_TLS || -n ${O[fly-app]:-} ]] || die "the Bus needs a route: --bus-host the core's TLS edge (its tailnet name), or a Fly proxy (--fly-app) on this Mac's loopback"
[[ -z $BUS_TLS || -z ${O[fly-app]:-} ]] || die "a Fly proxy listens on this Mac's loopback: --bus-host 127.0.0.1 with --fly-app"
if [[ -n ${O[fly-app]:-}${O[fly-remote-port]:-} ]]; then
  plain fly-app ${O[fly-app]:-}; port fly-remote-port ${O[fly-remote-port]:-}
fi
if [[ -n $INFISICAL ]]; then
  https infisical-domain ${O[infisical-domain]}
  for k in infisical-project-id infisical-env infisical-path; do plain $k ${O[$k]}; done
fi
if [[ -n $CODE ]]; then
  [[ ${O[code-home]} == /* ]] || die "--code-home must be absolute"; port code-port ${O[code-port]}
  for r in $REPOS; do
    [[ $r =~ '^github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+=[^"\\[:space:]]+$' ]] || die "--code-repository $r is not github.com/OWNER/REPO=REMOTE"
  done
fi
[[ ${O[releases]} == (https://*|/*) ]] || die "--releases must be an https:// URL or an absolute folder"
MACHINE=${O[machine]} SOURCE=${O[source-name]}
C=$HOME/.config/atlas-runtime
BIN=$HOME/.local/bin/atlas-runtime
SHARE=${XDG_DATA_HOME:-$HOME/.local/share}/atlas-runtime
RELEASE=$SHARE/releases/$B
note() { echo "install: $*" }
act() { if [[ -n $DRY ]]; then note "would $1"; return 1; fi; note "$1" }

# Tools the Runtime and its scripts need, on the Runtime's path.
for t in elixir erl; do PATH=${O[path]} whence -p $t >/dev/null || die "$t is not on --path (install Erlang and Elixir, e.g. with asdf)"; done
[[ -z $INFISICAL ]] || PATH=/opt/homebrew/bin:/usr/local/bin:$PATH whence -p infisical >/dev/null || die "the Infisical CLI is not installed (brew install infisical/get-cli/infisical)"
[[ -z ${O[fly-app]:-} ]] || PATH=/opt/homebrew/bin:/usr/local/bin:$PATH whence -p fly >/dev/null || die "flyctl (fly) is not installed"
PATH=${O[path]} whence -p codex >/dev/null || PATH=${O[path]} whence -p claude >/dev/null ||
  note "warning: neither codex nor claude is on --path; the Runtime runs no turn without one"

# 1. Keychain items, from the environment. `security -i` reads its command on stdin (print
# is a shell builtin), so the value is no process argument.
keychain() {
  local service=$1 value=${(P)2:-}
  if [[ -z $value ]]; then
    security find-generic-password -a $MACHINE -s $service >/dev/null 2>&1 || die "set $2 (no keychain item $service for $MACHINE yet)"
    return 0
  fi
  [[ $value =~ '^[A-Za-z0-9._~+/=-]+$' ]] || die "$2 holds characters a credential does not"
  [[ $(security find-generic-password -a $MACHINE -s $service -w 2>/dev/null) == $value ]] && return 0
  act "store $service for $MACHINE in the login keychain" || return 0
  print -r -- "add-generic-password -U -a \"$MACHINE\" -s \"$service\" -w \"$value\"" | security -i >/dev/null
}
if [[ -n $INFISICAL ]]; then
  keychain atlas-infisical-client-id INFISICAL_UNIVERSAL_AUTH_CLIENT_ID
  keychain atlas-infisical-client-secret INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET
fi

# The Runtime home, and its source credential in the credential root (~/.config/atlas-
# runtime), which every worker profile of every Runtime home denies by path, also before
# it exists. machine.json marks it ("credentials": "root"): the Runtime then reads its
# credentials only there, never from a Runtime home.
if [[ ! -d $H ]] && act "create the Runtime home $H"; then mkdir -p -m 700 $H; fi
TOKEN_FILE=sources/$SOURCE/token
# A Mac installed before kept them in a Runtime home, where workers of other homes started
# before it was registered, or by an older build, could read them: such a Mac migrates
# (step 2), with new credentials only, written into the root by the migration once nothing
# of a Runtime runs; nothing is written into the root before.
in_home=($H/sources/*/token(N) $H/server.token(N) $H/server.token.tmp(N))
named=$(/usr/bin/plutil -extract token_file raw -o - $H/server.json 2>/dev/null || true)
LEGACY=
if [[ -f $C/machine.json && $(/usr/bin/plutil -extract credentials raw -o - $C/machine.json 2>/dev/null) != root ]] ||
  (( ${#in_home} )) || [[ -n $named && $named != $C/* ]]; then
  LEGACY=1
fi
running() { local s; s=$(ATLAS_RUNTIME_HOME=$H $BIN service status 2>/dev/null) && [[ $s != *'"service":"stopped"'* ]] }
if [[ -n $LEGACY && -z $DRY ]] && running; then
  die "a Mac installed before migrates its credentials only while no Runtime runs: drain it (atlas-runtime service drain), stop it (atlas-runtime service stop), unload its launch agent (launchctl bootout gui/$(id -u)/com.mimbre.atlas-runtime), then run this again (it loads the agent again)"
fi

# 2. The released build.
installed=$(readlink $BIN 2>/dev/null || true)
if [[ $installed == $RELEASE/bin/atlas-runtime && -f $RELEASE/BUILD && $(<$RELEASE/BUILD) == $B ]]; then
  :
elif [[ -n $installed || -e $BIN ]] && running; then
  die "a Runtime runs here on another build ($installed): upgrade it through Control (a runtime_upgrade naming $B)"
elif act "install the released build $B"; then
  T=$(mktemp -d "${TMPDIR:-/tmp}/atlas-install.XXXXXX"); trap 'rm -rf $T' EXIT INT TERM
  A=atlas-runtime-$B-darwin-arm64.tar.gz
  mkdir -p $T/atlas-runtime-$B
  if [[ ${O[releases]} == /* ]]; then
    cp ${O[releases]}/atlas-runtime-$B/$A{,.sha256} $T/atlas-runtime-$B/
  else
    for f in $A.sha256 $A; do curl -fsSL --proto '=https' -o $T/atlas-runtime-$B/$f ${O[releases]}/atlas-runtime-$B/$f || die "download of $f failed"; done
  fi
  (cd $T/atlas-runtime-$B && shasum -a 256 -c $A.sha256 >/dev/null) || die "$A does not have the SHA-256 its .sha256 names"
  mkdir $T/cli && tar -xzf $T/atlas-runtime-$B/$A -C $T/cli ./bin/atlas-runtime ./BUILD
  # The release's own update command installs it (and checks the SHA-256 again).
  ATLAS_RUNTIME_HOME=$H $T/cli/bin/atlas-runtime service update --build $B --releases $T --install $BIN --restart none >/dev/null ||
    die "atlas-runtime service update failed; see $H/update.json"
  rm -rf $T; trap - EXIT INT TERM
fi

# --ask-tokens: each token not in the environment, read from the terminal with echo off (off
# before the prompt shows), so it is no shell input, no history line and no process's
# argument or environment (only the migration's below gets it). A dry run asks nothing and
# goes on as if a new one were given.
ask() {
  local name=$1 what=$2 answer= tty
  [[ -n $ASK && -z ${(P)name:-} ]] || return 0
  if [[ -n $DRY ]]; then
    note "would ask for $what on the terminal"
    typeset -g $name=asked-on-the-terminal
    return 0
  fi
  tty=$(stty -g 2>/dev/null </dev/tty) || die "--ask-tokens asks on the terminal, and there is none to ask for $what on (automation sets $name)"
  trap "stty $tty </dev/tty; print >/dev/tty; exit 130" INT TERM
  stty -echo </dev/tty
  print -rn -- "install: paste $what (not shown; empty keeps the one stored): " >/dev/tty
  read -r answer </dev/tty || answer=
  stty $tty </dev/tty
  trap - INT TERM
  print >/dev/tty
  typeset -g $name=$answer
}
ask ATLAS_WORK_SOURCE_TOKEN "the work source token"
# A registered Bus token goes only over TLS: no Bus token to ask for without it.
[[ -z $BUS_TLS ]] || ask ATLAS_BUS_TOKEN "the Bus token"
# The credentials this install keeps, decided before anything is written (written below, once
# the runtime id is checked). The work source's, given or kept in the root.
if [[ -n ${ATLAS_WORK_SOURCE_TOKEN:-} ]]; then
  [[ $ATLAS_WORK_SOURCE_TOKEN =~ '^[A-Za-z0-9._~+/=-]+$' ]] || die "ATLAS_WORK_SOURCE_TOKEN holds characters a token does not"
elif [[ -f $H/$TOKEN_FILE ]]; then
  die "a new work source token is needed ($H/$TOKEN_FILE could be read by workers of other Runtime homes: the migration takes no credential from the home): paste it at the --ask-tokens prompt (automation sets ATLAS_WORK_SOURCE_TOKEN)"
elif [[ ! -f $C/$TOKEN_FILE ]]; then
  [[ -n $DRY ]] && note "would need the work source token: no $C/$TOKEN_FILE yet" || die "the work source token is needed (no $C/$TOKEN_FILE yet): paste it at the --ask-tokens prompt (automation sets ATLAS_WORK_SOURCE_TOKEN)"
fi
# The Bus token registered through Control, kept as the source credential is; without one
# (nor kept from an earlier install), the core secret's, which start.sh takes from Infisical.
# It is kept in the credential root (~/.config/atlas-runtime), which every worker profile of
# every Runtime home denies, and it only ever goes over TLS: never to a Fly proxy on loopback,
# where whatever listens first would get it. REGISTERED is what machine.json says below
# (bus.registered), so whether the Runtime polls as its machine after this install.
REGISTERED=
BUS_TOKEN=$C/bus.token
if [[ -n ${ATLAS_BUS_TOKEN:-} ]]; then
  [[ $ATLAS_BUS_TOKEN =~ '^[A-Za-z0-9._~+/=-]+$' ]] || die "ATLAS_BUS_TOKEN holds characters a token does not"
  [[ -n $BUS_TLS ]] || die "a registered Bus token goes only over TLS: --bus-host the core's TLS edge (its tailnet name), no --fly-app"
  REGISTERED=1
elif [[ -f $BUS_TOKEN && $(/usr/bin/plutil -extract bus.registered raw -o - $C/machine.json 2>/dev/null) == true ]]; then
  [[ -n $BUS_TLS ]] || die "a registered Bus token goes only over TLS: --bus-host the core's TLS edge (its tailnet name), no --fly-app"
  REGISTERED=1
elif [[ -z $INFISICAL ]]; then
  [[ -n $DRY ]] && note "would need the Bus token: no $BUS_TOKEN yet" || die "the Bus token is needed (no $BUS_TOKEN yet, and no Infisical for the core secret's): paste it at the --ask-tokens prompt (automation sets ATLAS_BUS_TOKEN)"
fi
# Given to the CLI as it is: the runtime id after this install follows it, not machine.json now.
[[ -n $REGISTERED ]] && REGISTERED_ARG=--registered=true || REGISTERED_ARG=--registered=false
# The runtime id the Runtime polls as: this install may change it (another --machine, or its
# credentials registered through Control or no longer), and Flow fences every lease granted to
# the old one. On any Mac but one installed before (whose migration checks the same), the
# installed build's CLI refuses, before anything here is written, while the Runtime may still
# hold such a lease (credentials check-identity, changing nothing), and a Runtime that runs must
# be stopped first: it took its leases under the old id. A dry run reports either; before the
# build is installed it cannot ask its CLI.
if [[ -z $LEGACY ]]; then
  if [[ $(readlink $BIN 2>/dev/null) == $RELEASE/bin/atlas-runtime ]]; then
    if ! ids=$($BIN credentials check-identity --runtime-home $H --machine $MACHINE $REGISTERED_ARG); then
      # The CLI answers its refusal on its output: shown here.
      print -u2 -r -- "$ids"
      why="this install would change the runtime id the Runtime polls as while it may still hold a lease (see above): its credentials, machine.json and server.json are unchanged"
      [[ -n $DRY ]] && note "would refuse: $why" || die "$why"
    elif [[ $(print -r -- $ids | /usr/bin/plutil -extract changes raw -o - - 2>/dev/null) == true ]]; then
      was=$(print -r -- $ids | /usr/bin/plutil -extract polls_as raw -o - -)
      will=$(print -r -- $ids | /usr/bin/plutil -extract polls_as_after raw -o - -)
      [[ -z $DRY ]] || note "would change the runtime id the Runtime polls as from $was to $will"
      if running; then
        why="the Runtime runs and polls as $was, after this install as $will, for which Flow fences the leases it holds: drain it (atlas-runtime service drain) until they are reported, stop it (atlas-runtime service stop), then run this again"
        [[ -n $DRY ]] && note "would refuse: $why" || die "$why"
      fi
    fi
  else
    note "would check the runtime id the Runtime polls as with build $B's CLI once it is installed"
  fi
fi
# The new credentials: into the root, or on a Mac installed before to its migration below.
if [[ -n ${ATLAS_WORK_SOURCE_TOKEN:-} ]]; then
  if [[ -n $LEGACY ]]; then
    NEW_CREDENTIAL=1
  elif [[ ! -f $C/$TOKEN_FILE || $(<$C/$TOKEN_FILE) != $ATLAS_WORK_SOURCE_TOKEN ]] && act "write $C/$TOKEN_FILE"; then
    mkdir -p -m 700 $C $C/sources $C/sources/$SOURCE
    (umask 077; print -rn -- $ATLAS_WORK_SOURCE_TOKEN > $C/$TOKEN_FILE.tmp); mv $C/$TOKEN_FILE.tmp $C/$TOKEN_FILE
    # A running Runtime keeps the credential it started with: a new one needs a restart.
    NEW_CREDENTIAL=1
  fi
fi
if [[ -n ${ATLAS_BUS_TOKEN:-} ]]; then
  if [[ -n $LEGACY ]]; then
    NEW_CREDENTIAL=1
  elif [[ ! -f $BUS_TOKEN || $(<$BUS_TOKEN) != $ATLAS_BUS_TOKEN ]] && act "write $BUS_TOKEN"; then
    mkdir -p -m 700 $C
    (umask 077; print -rn -- $ATLAS_BUS_TOKEN > $BUS_TOKEN.tmp); mv $BUS_TOKEN.tmp $BUS_TOKEN
    NEW_CREDENTIAL=1
  fi
fi
json_list() { local out= w; for w in "$@"; do out+="${out:+,}\"$w\""; done; print -r -- "[$out]" }
if [[ ! -f $H/policy.json ]] && act "write the first policy.json (version 1, source $SOURCE; Control's configuration replaces it)"; then
  {
    print -r -- "{\"version\":1,\"changed_by\":\"install\",\"slots\":$(json_list $WORKERS),\"profiles\":{},"
    print -rn -- "\"sources\":[{\"name\":\"$SOURCE\",\"kind\":\"remote\",\"url\":\"${O[source-url]}\",\"credential_file\":\"$TOKEN_FILE\",\"priority\":1,\"max_slots\":${O[source-max-slots]},\"max_store_bytes\":2147483648"
    [[ -z ${O[git-url]:-} ]] || print -rn -- ",\"git_url\":\"${O[git-url]}\""
    print -r -- "}]}"
  } > $H/policy.json.tmp
  chmod 600 $H/policy.json.tmp
  mv $H/policy.json.tmp $H/policy.json
fi

# The migration of a Mac installed before, by the build just installed: it refuses, changing
# nothing, while anything of a Runtime runs or its launch agent is loaded, while a credential
# in the home has no new one, or while the Runtime may still hold a lease and the runtime id it
# polls as changes with this install (to $MACHINE, written below, when registered); else the new
# ones go into the root, the home's are removed and machine.json is marked. What it cannot do,
# revoke the replaced ones where they are admitted, it names. The new tokens go into its
# environment only.
if [[ -n $LEGACY ]] && act "migrate the Runtime's credentials from $H into $C"; then
  out=$(ATLAS_WORK_SOURCE_TOKEN=${ATLAS_WORK_SOURCE_TOKEN:-} ATLAS_BUS_TOKEN=${ATLAS_BUS_TOKEN:-} $BIN credentials migrate --runtime-home $H --source $SOURCE --machine $MACHINE $REGISTERED_ARG) ||
    { print -u2 -r -- "$out"; die "the credentials were not migrated (see above)" }
  for k in removed revoke; do
    for i in {0..19}; do
      r=$(print -r -- $out | /usr/bin/plutil -extract $k.$i raw -o - - 2>/dev/null) || break
      [[ $k == removed ]] && note "removed $r from the Runtime home" || note "to do: $r"
    done
  done
fi

# 3. machine.json, and the shell's Runtime home.
M=$C/machine.json
{
  print -r -- "{"
  print -r -- "  \"machine\": \"$MACHINE\", \"environment\": \"${O[environment]}\", \"runtime_home\": \"$H\","
  print -r -- "  \"credentials\": \"root\","
  print -r -- "  \"workers\": $(json_list $WORKERS),"
  print -r -- "  \"path\": \"${O[path]}\","
  [[ -z ${O[fly-app]:-} ]] || print -r -- "  \"fly_proxy\": {\"app\": \"${O[fly-app]}\", \"remote_port\": ${O[fly-remote-port]}},"
  if [[ -n $CODE ]]; then
    repos=; for r in $REPOS; do repos+="${repos:+, }\"${r%%=*}\": \"${r#*=}\""; done
    print -r -- "  \"code\": {\"home\": \"${O[code-home]}\", \"config\": {\"port\": ${O[code-port]}, \"repositories\": {$repos}}},"
  fi
  [[ -z $INFISICAL ]] || print -r -- "  \"infisical\": {\"domain\": \"${O[infisical-domain]}\", \"project_id\": \"${O[infisical-project-id]}\", \"env\": \"${O[infisical-env]}\", \"path\": \"${O[infisical-path]}\"},"
  print -r -- "  \"bus\": {\"host\": \"${O[bus-host]}\", \"port\": ${O[bus-port]}${BUS_TLS:+, \"tls\": true}${REGISTERED:+, \"registered\": true}}"
  print -r -- "}"
} > ${TMPDIR:-/tmp}/machine.json.$$
chmod 600 ${TMPDIR:-/tmp}/machine.json.$$
if ! cmp -s ${TMPDIR:-/tmp}/machine.json.$$ $M 2>/dev/null && act "write $M"; then
  mkdir -p -m 700 $C; mv ${TMPDIR:-/tmp}/machine.json.$$ $M
fi
rm -f ${TMPDIR:-/tmp}/machine.json.$$
if ! grep -q 'ATLAS_RUNTIME_HOME' $HOME/.zshenv 2>/dev/null && act "add ATLAS_RUNTIME_HOME=$H to ~/.zshenv"; then
  print -r -- "export ATLAS_RUNTIME_HOME=$H" >> $HOME/.zshenv
fi

if [[ -n ${NEW_CREDENTIAL:-} ]] && running; then
  note "the running Runtime keeps its old credentials until it is restarted; they stay admitted until it polls with the new ones (at most 24 h): restart it within that time with atlas-runtime service stop, then launchctl kickstart gui/$(id -u)/com.mimbre.atlas-runtime"
fi

# 4. The launch agents, from the release's install.sh.
if [[ -n $DRY && ! -d $RELEASE ]]; then note "would run $RELEASE/platform/atlas_runtime/host/macos/install.sh"; exit 0; fi
if [[ -n $DRY && ! -f $M ]]; then note "would run install.sh once machine.json is written"; exit 0; fi
exec /bin/zsh $RELEASE/platform/atlas_runtime/host/macos/install.sh ${DRY:+--dry-run}
