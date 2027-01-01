#!/usr/bin/env bash
set -euo pipefail

# Reconcile the running homelab with this git checkout.
#
#   1. pull the homelab repo (unless --no-pull)
#   2. build any app image referenced by a stack but missing from the local
#      registry, from the app's own git repo at that tag
#   3. docker compose up -d every stack
#
# Nothing outside the network ever pushes here: the VM pulls both code and
# sources, builds locally, and stores images in the local zot registry.
#
# Usage:
#   ./deploy.sh                 # pull, build what's missing, apply all stacks
#   ./deploy.sh --no-pull       # apply the current checkout as-is
#   ./deploy.sh automation      # only the given stacks (still builds for them)
#   ./deploy.sh far <full-sha>  # require this exact published Far version

HOMELAB_DIR="$(cd "$(dirname "$0")" && pwd)"
REGISTRY="localhost:5000"
APPS_CONF="$HOMELAB_DIR/registry/apps.conf"
BUILD_CACHE="/var/tmp/homelab-build"

ALL_STACKS=(registry gateway security media contacts notes gitea agent cpa automation dashboard)

PULL=1
EXPECTED_FAR_SHA=
if [[ ${1:-} == far && $# == 2 && $2 != --no-pull ]]; then
  [[ $2 =~ ^[0-9a-f]{40}$ ]] || { echo 'Expected a full Far SHA' >&2; exit 2; }
  EXPECTED_FAR_SHA=$2
  set -- far
fi
STACKS=()
for arg in "$@"; do
  case "$arg" in
    --no-pull) PULL=0 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *) STACKS+=("$arg") ;;
  esac
done
log() { echo "==> $*"; }

# ── 1. Sync the desired state ─────────────────────────────────────────
# Serialize manual releases, timer runs and Far's scheduled updater on the VM.
exec 9<"$HOMELAB_DIR"
flock -w 1500 9
if [ "$PULL" -eq 1 ]; then
  log "Pulling homelab repo..."
  git -C "$HOMELAB_DIR" pull --ff-only
fi

if (( ${#STACKS[@]} == 0 )); then
  STACKS=("${ALL_STACKS[@]}")
  if [[ $(<"$HOMELAB_DIR/far/version.env") != FAR_SHA= ]]; then
    STACKS+=(far)
  fi
fi
for stack in "${STACKS[@]}"; do
  [[ $stack == far ]] || continue
  source "$HOMELAB_DIR/far/release.sh"
  if [[ -n $EXPECTED_FAR_SHA && $FAR_SHA != "$EXPECTED_FAR_SHA" ]]; then
    echo "Expected Far $EXPECTED_FAR_SHA, found $FAR_SHA" >&2
    exit 1
  fi
  break
done

# ── 2. Build missing app images ───────────────────────────────────────
# Every image reference of the form localhost:5000/<name>:<tag> found in the
# selected compose files is a build request. The tag is a git ref in the app
# repo listed in registry/apps.conf. An image already in the registry is never
# rebuilt, so this is a no-op on every run but the first after a version bump.
#
# apps.conf columns are: image-name git-url [build-context] [dockerfile] [target].
# Context is relative to the checked-out app repository; Dockerfile is relative
# to that build context. Both default to . and Dockerfile, respectively.

app_field() {
  local name="$1" field="$2"
  awk -v name="$name" -v field="$field" '$1 == name { print $field; exit }' "$APPS_CONF"
}

image_exists() {
  local status
  status=$(curl -sS -o /dev/null -w '%{http_code}' "http://$REGISTRY/v2/$1/manifests/$2" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json') || exit 1
  case $status in
    200) return 0 ;;
    404) return 1 ;;
    *) echo "Registry returned HTTP $status for $1:$2" >&2; exit 1 ;;
  esac
}

build_app() {
  local name="$1" ref="$2" repo src context dockerfile target
  local -a options=()
  repo="$(app_field "$name" 2)"
  context="$(app_field "$name" 3)"
  dockerfile="$(app_field "$name" 4)"
  target="$(app_field "$name" 5)"
  if [[ -n $target ]]; then options+=(--target "$target"); fi
  context="${context:-.}"
  dockerfile="${dockerfile:-Dockerfile}"
  if [ -z "$repo" ]; then
    echo "no git url for '$name' in registry/apps.conf" >&2
    exit 1
  fi
  case "$context" in /*|../*|*/../*|..)
    echo "$name: build context must stay inside the checkout" >&2
    exit 1
  esac
  case "$dockerfile" in /*|../*|*/../*|..)
    echo "$name: Dockerfile path must stay inside the checkout" >&2
    exit 1
  esac

  src="$BUILD_CACHE/$name"
  if [ -d "$src/.git" ]; then
    git -C "$src" fetch --tags --prune --force origin
  else
    mkdir -p "$BUILD_CACHE"
    git clone "$repo" "$src"
  fi

  if ! git -C "$src" rev-parse --verify --quiet "$ref^{commit}" >/dev/null; then
    echo "$name: no such git ref '$ref' in $repo" >&2
    exit 1
  fi
  git -C "$src" checkout --detach --force "$ref"
  if [[ $ref =~ ^[0-9a-f]{40}$ && $(git -C "$src" rev-parse HEAD) != "$ref" ]]; then
    echo "$name: checkout does not match $ref" >&2
    exit 1
  fi
  git -C "$src" clean -fdx
  if [ ! -d "$src/$context" ]; then
    echo "$name: no such build context '$context'" >&2
    exit 1
  fi
  dockerfile_path="$src/$context/$dockerfile"
  if [ ! -f "$dockerfile_path" ]; then
    echo "$name: no such Dockerfile '$dockerfile' in build context '$context'" >&2
    exit 1
  fi

  log "Building $name:$ref (context $context, Dockerfile $dockerfile)"
  docker build "${options[@]}" -f "$dockerfile_path" -t "$REGISTRY/$name:$ref" "$src/$context"
  docker push "$REGISTRY/$name:$ref"
}

required_images() {
  local stack
  for stack in "${STACKS[@]}"; do
    if [[ $stack == far ]]; then
      printf 'image: %s\n' "$REGISTRY/far:$FAR_SHA" "$REGISTRY/far-gateway:$FAR_SHA"
      continue
    fi
    [ -f "$HOMELAB_DIR/$stack/docker-compose.yml" ] || continue
    grep -oE "image:[[:space:]]*$REGISTRY/[^[:space:]]+" \
      "$HOMELAB_DIR/$stack/docker-compose.yml" || true
  done | awk '{ print $2 }' | sed "s|^$REGISTRY/||" | sort -u
}

mapfile -t WANTED < <(required_images)

if [ ${#WANTED[@]} -gt 0 ]; then
  if ! curl -sfo /dev/null "http://$REGISTRY/v2/"; then
    log "Starting registry (needed to build app images)..."
    docker compose -f "$HOMELAB_DIR/registry/docker-compose.yml" up -d
    curl --retry 30 --retry-connrefused --retry-delay 1 --max-time 5 -fsS -o /dev/null "http://$REGISTRY/v2/"
  fi

  for image in "${WANTED[@]}"; do
    name="${image%:*}"
    ref="${image##*:}"
    if image_exists "$name" "$ref"; then
      log "$name:$ref already in registry"
    else
      build_app "$name" "$ref"
    fi
  done
fi

# ── 3. Apply ──────────────────────────────────────────────────────────
for stack in "${STACKS[@]}"; do
  if [ ! -f "$HOMELAB_DIR/$stack/docker-compose.yml" ]; then
    echo "no such stack: $stack" >&2
    exit 1
  fi
  log "Applying $stack..."
  if [[ $stack == far ]]; then
    "${far_compose[@]}" up -d --no-build --wait --wait-timeout 120 dashboard gateway
    verify_far
    log "Far $FAR_SHA healthy"
  else
    docker compose -f "$HOMELAB_DIR/$stack/docker-compose.yml" up -d --remove-orphans
  fi
done

log "Deploy complete."
