#!/bin/sh
# release.sh BUILD OUT [GOOS GOARCH]: packs the Runtime release BUILD (IS-Atlas-26) from this
# checkout into OUT, as atlas-runtime-BUILD-GOOS-GOARCH.tar.gz and its .sha256, which CI
# publishes as the GitHub release atlas-runtime-BUILD (job deploy-runtime-release) and
# `atlas-runtime service update --build BUILD` installs.
#
# The release is the Atlas tree at this checkout's revision (with its generated targets: run
# bin/generate first; and the umbrella's Hex dependencies: run mix deps.get in
# products/software_factory first), plus BUILD; bin/atlas-runtime: the CLI, built without a
# checkout location, so it runs the Runtime from the release it is in; service/: the Runtime
# service as a compiled OTP release with its ERTS, which `service start` runs (no Mix, compile or
# Erlang on the Mac, #837); and code/: the atlas_code OTP release with its ERTS, which the Mac's
# Code launch agent runs (macos/code.sh, IS-Atlas-116). The two OTP releases carry this machine's
# ERTS, so it builds only a release for its own GOOS/GOARCH (CI: the macOS arm64 runner). Next to
# the archive it writes install-macos.sh (macos/bootstrap.sh): the command that installs a Runtime
# on a Mac from this release.
set -eu
[ $# -ge 2 ] || { echo "usage: release.sh BUILD OUT [GOOS GOARCH]" >&2; exit 2; }
build=$1 out=$2 goos=${3:-darwin} goarch=${4:-arm64}
printf '%s' "$build" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' || { echo "release.sh: $build is no build name" >&2; exit 2; }
here=$(uname -s | tr '[:upper:]' '[:lower:]')/$(uname -m | sed 's/^x86_64$/amd64/; s/^aarch64$/arm64/')
[ "$here" = "$goos/$goarch" ] || { echo "release.sh: the OTP releases carry this machine's ERTS ($here); build a $goos/$goarch release on $goos/$goarch" >&2; exit 2; }
root=$(cd "$(dirname "$0")/../../.." && pwd)
[ -d "$root/products/software_factory/deps" ] || { echo "release.sh: run mix deps.get in products/software_factory first" >&2; exit 1; }
[ -f "$root/products/software_factory/model/targets/rela/atlas.json" ] || { echo "release.sh: run bin/generate first" >&2; exit 1; }

stage=$(mktemp -d "${TMPDIR:-/tmp}/atlas-runtime-release.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/tree/bin" "$out"

# The tracked tree at HEAD, then the generated targets and the umbrella's dependencies.
git -C "$root" archive --format=tar HEAD | tar -x -C "$stage/tree"
(cd "$root" && git ls-files --others --ignored --exclude-standard --directory \
  products/software_factory/model/targets platform/atlas_control/backend/targets \
  platform/atlas_runtime platform/atlas_code/boundary/targets products/software_factory/deps \
  | grep -v -E '(^|/)(_build|\.elixir_ls)/' | grep -v -E '^platform/atlas_[a-z_]+/(deps|tmp)/' \
  | tar -c -T - -f -) | tar -x -C "$stage/tree"

printf '%s\n' "$build" >"$stage/tree/BUILD"
(cd "$root/products/software_factory" && MIX_ENV=prod mix release atlas_runtime_service --path "$stage/tree/service" --overwrite --quiet)
(cd "$root/products/software_factory" && MIX_ENV=prod mix release atlas_code --path "$stage/tree/code" --overwrite --quiet)
CGO_ENABLED=0 GOOS=$goos GOARCH=$goarch go -C "$root/platform/atlas_runtime/host" build -trimpath -o "$stage/tree/bin/atlas-runtime" .

name="atlas-runtime-$build-$goos-$goarch.tar.gz"
tar -C "$stage/tree" -czf "$out/$name" .
(cd "$out" && { command -v sha256sum >/dev/null && sha256sum "$name" || shasum -a 256 "$name"; } >"$name.sha256")
install -m 755 "$root/platform/atlas_runtime/host/macos/bootstrap.sh" "$out/install-macos.sh"
(cd "$out" && { command -v sha256sum >/dev/null && sha256sum install-macos.sh || shasum -a 256 install-macos.sh; } >install-macos.sh.sha256)
echo "$out/$name"
