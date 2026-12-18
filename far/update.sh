#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
exec 9<..
flock -w 1500 9
source ./release.sh
verify_far
"${far_compose[@]}" run --rm --no-deps -T updater
