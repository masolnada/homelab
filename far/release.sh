# Sourced only while holding the homelab deployment lock.
far_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
pin=$(<"$far_dir/version.env")
if [[ ! $pin =~ ^FAR_SHA=([0-9a-f]{40})$ ]]; then
  echo 'Far needs a valid release in far/version.env' >&2
  exit 1
fi
export FAR_SHA=${BASH_REMATCH[1]}
[[ -f $far_dir/.env ]] || { echo 'Provision far/.env first' >&2; exit 1; }
far_compose=(docker compose --env-file "$far_dir/.env" -f "$far_dir/docker-compose.yml")
if [[ -f $far_dir/docker-compose.override.yml ]]; then
  far_compose+=(-f "$far_dir/docker-compose.override.yml")
fi

verify_far() {
  local dashboard running
  dashboard=$("${far_compose[@]}" ps -q dashboard)
  running=$(docker inspect -f '{{.Config.Image}} {{.State.Health.Status}}' "$dashboard")
  if [[ $running != "localhost:5000/far:$FAR_SHA healthy" ]]; then
    echo "Far $FAR_SHA failed verification: $running" >&2
    exit 1
  fi
}
