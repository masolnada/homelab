#!/usr/bin/env bash
# Offline: disposable checkout and local Git source; no VM, registry or Docker daemon.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export GIT_ALLOW_PROTOCOL=file GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export PATH="$root/bin:$PATH" LOG="$root/events"
mkdir -p "$root"/{bin,far,registry,src}
cp far/{release.sh,update.sh,docker-compose.yml,version.env} "$root/far/"
cp far/.env.example "$root/far/.env"
# The scoped release starts only dashboard and gateway explicitly.
grep -Fq 'depends_on: [refresh]' far/docker-compose.yml
grep -Fq 'command: ["--watch-refresh"]' far/docker-compose.yml
if sed -n '/^  refresh:/,/^  updater:/p' far/docker-compose.yml | grep -q '/sessions'; then exit 1; fi
sed 's|^BUILD_CACHE=.*|BUILD_CACHE="$HOMELAB_DIR/cache"|' deploy.sh > "$root/deploy.sh"
sed "s|https://github.com/masolnada/far.git|$root/src|g" registry/apps.conf > "$root/registry/apps.conf"
cd "$root"
git init -q src
touch src/Dockerfile
git -C src add Dockerfile
git -C src -c user.name=test -c user.email=test@example.invalid commit -qm fixture
sha=$(git -C src rev-parse HEAD)
cat > bin/flock <<'EOF'
#!/bin/sh
test "$3" = 9 && test -d /dev/fd/9
EOF
cat > bin/curl <<'EOF'
#!/bin/sh
case "$*" in *manifests*) echo "${HTTP:-404}" ;; esac
EOF
cat > bin/docker <<'EOF'
#!/bin/sh
set -eu
echo "$*" >> "$LOG"
case "$*" in
  'build '*) test "${FAIL:-}" != build ;;
  *' up '*) test "${FAIL:-}" != health ;;
  *' ps -q dashboard') echo dashboard-id ;;
  'inspect '*) echo "localhost:5000/far:${RUNNING:-$FAR_SHA} healthy" ;;
esac
EOF
chmod +x bin/*
# Exercise the exact SSH invocation, with only the homelab pull intercepted.
git() {
  if [[ ${3:-} == pull ]]; then return 0; fi
  command git "$@"
}
export -f git
reject() {
  if "$@" > failure 2>&1; then echo "Expected failure: $*" >&2; exit 1; fi
}
for stack in registry gateway security media contacts notes gitea agent cpa automation dashboard; do
  mkdir -p "$stack"
  touch "$stack/docker-compose.yml"
done
printf 'FAR_SHA=\n' > far/version.env
bash deploy.sh --no-pull > /dev/null
if grep -q '/far/' "$LOG"; then exit 1; fi
: > "$LOG"
reject bash deploy.sh far "$sha"
printf 'FAR_SHA=%s\n' "$sha" > far/version.env
reject bash deploy.sh far main
reject bash deploy.sh far 0000000000000000000000000000000000000000
HTTP=503 reject bash deploy.sh far "$sha"
test ! -s "$LOG"
FAIL=build reject bash deploy.sh far "$sha"
grep -q '^build ' "$LOG"
if grep -q ' up ' "$LOG"; then exit 1; fi
: > "$LOG"
touch far/docker-compose.override.yml
bash deploy.sh far "$sha" > /dev/null
grep -q 'docker-compose.override.yml up ' "$LOG"
for target in gateway app; do grep -q "build --target $target " "$LOG"; done
for image in far far-gateway; do grep -q "push localhost:5000/$image:$sha" "$LOG"; done
grep -q 'up .*--wait-timeout 120 dashboard gateway' "$LOG"
: > "$LOG"
export HTTP=200
FAIL=health reject bash deploy.sh far "$sha"
RUNNING=old reject bash deploy.sh far "$sha"
RUNNING=old reject bash far/update.sh
if grep -Eq '^build | run ' "$LOG"; then exit 1; fi
bash deploy.sh --no-pull > /dev/null
bash far/update.sh
grep -q 'docker-compose.override.yml run --rm --no-deps -T updater' "$LOG"
echo 'Far release checks passed'
