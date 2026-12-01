#!/bin/zsh
# Run by launchd at login (com.mimbre.atlas-runtime): starts this Mac's standalone Runtime
# with its Bus link, as configured in ~/.config/atlas-runtime/machine.json. The Bus token is
# kept in that folder, the credential root every worker profile of every Runtime home
# denies, as bus.token (mode 600): the one registered through Control (`bus.registered`),
# which goes only over TLS (`bus.tls`, the core's tailnet edge, verified by name); or the
# core secret's, from Infisical (secret.sh), which is there only between writing it and the
# service having loaded it, and goes to a Fly proxy on this Mac's loopback.
set -e
umask 077
C=$HOME/.config/atlas-runtime
get() { /usr/bin/plutil -extract "$1" "${2:-raw}" -o - $C/machine.json }
on() { [[ $(/usr/bin/plutil -extract "$1" raw -o - $C/machine.json 2>/dev/null) == true ]] }
export PATH=$(get path)
export ATLAS_RUNTIME_HOME=$(get runtime_home)
H=$ATLAS_RUNTIME_HOME
BUS_HOST=$(get bus.host)
BUS_PORT=$(get bus.port)
BUS_TOKEN=$C/bus.token
TLS=; on bus.tls && TLS=',"tls":true'
# After a reboot the network or the login keychain may not be ready yet: one try here; on a
# failure this exits non-zero and launchd starts it again a minute later (KeepAlive
# SuccessfulExit false, ThrottleInterval 60, install.sh), for as long as it fails. Once the
# service started it exits 0 and launchd leaves it: a later `service stop`, drain or update
# is never undone by launchd.
if on bus.registered; then
  [[ -n $TLS ]] || { echo "$(date '+%F %T') a registered Bus token goes only over TLS: bus.tls in machine.json"; exit 1; }
  [[ -s $BUS_TOKEN ]] || { echo "$(date '+%F %T') no $BUS_TOKEN: run the install command from Control again"; exit 1; }
else
  trap 'rm -f $BUS_TOKEN' EXIT
  T=$($C/secret.sh ATLAS_BUS_LINK_TOKEN 2>/dev/null || true)
  [[ $T =~ '^[A-Za-z0-9._~+/=-]+$' ]] || { echo "$(date '+%F %T') no bus token yet; launchd tries again in a minute"; exit 75; }
  printf "%s" "$T" > $BUS_TOKEN; chmod 600 $BUS_TOKEN; unset T
fi
cat > $H/server.json <<J
{"environment":"$(get environment)","host":"$BUS_HOST","port":$BUS_PORT,"machine":"$(get machine)","token_file":"$BUS_TOKEN","workers":$(get workers json)$TLS}
J
# The Bus tunnel (com.mimbre.atlas-fly-proxy) may still be opening: wait up to 60 s for it.
for i in $(seq 1 60); do nc -z $BUS_HOST $BUS_PORT 2>/dev/null && break; sleep 1; done
set +e
atlas-runtime service start; rc=$?
on bus.registered || rm -f $BUS_TOKEN
exit $rc
