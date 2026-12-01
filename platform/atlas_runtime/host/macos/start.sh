#!/bin/zsh
# Run by launchd at login (com.mimbre.atlas-runtime): starts this Mac's standalone Runtime
# with its Bus link, as configured in ~/.config/atlas-runtime/machine.json. The Bus token is
# the one registered through Control (login keychain, atlas-bus-token), else the core
# secret's (secret.sh, from Infisical); it exists on disk only between writing server.token
# and the service having loaded it.
set -e
umask 077
C=$HOME/.config/atlas-runtime
get() { /usr/bin/plutil -extract "$1" "${2:-raw}" -o - $C/machine.json }
has() { /usr/bin/plutil -extract "$1" json -o /dev/null $C/machine.json >/dev/null 2>&1 }
export PATH=$(get path)
export ATLAS_RUNTIME_HOME=$(get runtime_home)
H=$ATLAS_RUNTIME_HOME
BUS_HOST=$(get bus.host)
BUS_PORT=$(get bus.port)
trap 'rm -f $H/server.token' EXIT
# After a reboot the network or the login keychain may not be ready yet: one try here; on a
# failure this exits non-zero and launchd starts it again a minute later (KeepAlive
# SuccessfulExit false, ThrottleInterval 60, install.sh), for as long as it fails. Once the
# service started it exits 0 and launchd leaves it: a later `service stop`, drain or update
# is never undone by launchd.
T=$(security find-generic-password -a "$(get machine)" -s atlas-bus-token -w 2>/dev/null ||
  { has infisical && $C/secret.sh ATLAS_BUS_LINK_TOKEN 2>/dev/null } || true)
[[ $T =~ '^[A-Za-z0-9._~+/=-]+$' ]] || { echo "$(date '+%F %T') no bus token yet; launchd tries again in a minute"; exit 75; }
printf "%s" "$T" > $H/server.token; chmod 600 $H/server.token; unset T
cat > $H/server.json <<J
{"environment":"$(get environment)","host":"$BUS_HOST","port":$BUS_PORT,"machine":"$(get machine)","token_file":"server.token","workers":$(get workers json)}
J
# The Bus tunnel (com.mimbre.atlas-fly-proxy) may still be opening: wait up to 60 s for it.
for i in $(seq 1 60); do nc -z $BUS_HOST $BUS_PORT 2>/dev/null && break; sleep 1; done
set +e
atlas-runtime service start; rc=$?
rm -f $H/server.token
exit $rc
