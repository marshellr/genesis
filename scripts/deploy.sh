#!/usr/bin/env bash
set -Eeuo pipefail
export PYTHONDONTWRITEBYTECODE=1

ROOT_DIR="/projects/genesis"
RELEASE_SHA="${1:-}"
RELEASE_DIR="${2:-}"
COMPOSE_FILE="$ROOT_DIR/infra/compose/docker-compose.yml"
ENV_FILE="$ROOT_DIR/infra/compose/.env"
RUNTIME_DIR="$ROOT_DIR/infra/runtime"
STATE_FILE="$RUNTIME_DIR/deploy-state.env"
BACKUP_ROOT="$ROOT_DIR/releases/_backups"
HOST_HEADER="${DEPLOY_HOST_HEADER:-shellr.net}"
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_DIR="$BACKUP_ROOT/${TIMESTAMP}-${RELEASE_SHA:0:12}"
LOCK_DIR="$RUNTIME_DIR/deploy.lock"
LOGROTATE_SOURCE="$ROOT_DIR/infra/monitoring/logrotate/uptime-kuma.conf"
LOGROTATE_TARGET="/etc/logrotate.d/genesis-uptime-kuma"
SYSTEMD_SOURCE_DIR="$ROOT_DIR/infra/systemd"
SYSTEMD_TARGET_DIR="/etc/systemd/system"
readonly INSTALL_HOST_INTEGRATION="${GENESIS_INSTALL_HOST_INTEGRATION:-0}"
readonly EMERGENCY_HOST_BUILD="${GENESIS_EMERGENCY_HOST_BUILD:-0}"
SYSTEMD_UNITS=(
  genesis-post-reboot-health.service
  genesis-weekly-maintenance.service
  genesis-weekly-maintenance.timer
)
RELEASE_BACKUP_RETENTION="${RELEASE_BACKUP_RETENTION:-10}"

SYNC_DIRS=(app dma docs scripts .github infra/nginx/conf.d infra/nginx/snippets infra/nginx/static infra/backup/cron infra/systemd infra/security)
SYNC_FILES=(infra/nginx/nginx.conf infra/compose/docker-compose.yml infra/compose/.env.example infra/monitoring/logrotate/uptime-kuma.conf)
PLATFORM_CONFIG_FILES=(
  infra/monitoring/docker-compose.monitoring.yml
  infra/monitoring/.env.example
  infra/monitoring/prometheus/prometheus.yml
  infra/monitoring/grafana/provisioning/datasources/prometheus.yml
  infra/monitoring/grafana/provisioning/datasources/loki.yml
  infra/monitoring/grafana/provisioning/dashboards/dashboards.yml
  infra/monitoring/grafana/dashboards/genesis-vm-overview.json
  infra/logging/docker-compose.logging.yml
  infra/logging/.env.example
  infra/logging/loki/config.yml
  infra/logging/alloy/config.alloy
)
BACKUP_ITEMS=(app dma docs scripts .github infra/nginx/nginx.conf infra/nginx/conf.d infra/nginx/snippets infra/nginx/static infra/compose/docker-compose.yml infra/compose/.env infra/compose/.env.example infra/monitoring infra/logging infra/backup/cron infra/systemd infra/security)
PLATFORM_CONFIG_CHANGED=0
NGINX_CONFIG_CHANGED=0

log() {
  printf '[deploy] %s\n' "$*"
}

fail() {
  printf '[deploy] ERROR: %s\n' "$*" >&2
  exit 1
}

if [[ "$INSTALL_HOST_INTEGRATION" == 1 && "$(hostname -s)" == docker01 ]]; then
  fail "Host integration is managed separately on docker01."
fi

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "Required command missing: $1"
}

cleanup() {
  rm -rf "$LOCK_DIR"
}

backup_item() {
  local relative="$1"
  local source_path="$ROOT_DIR/$relative"
  local target_path="$BACKUP_DIR/$relative"

  if [[ -e "$source_path" ]]; then
    mkdir -p "$(dirname "$target_path")"
    if [[ -d "$source_path" ]]; then
      # Private operator state is preserved in place by sync and rollback.
      # Do not read credentials there into a deploy-user release backup.
      mkdir -p "$target_path"
      rsync -a --exclude=/local/ "$source_path/" "$target_path/"
    else
      cp -a "$source_path" "$target_path"
    fi
  fi
}

restore_item() {
  local relative="$1"
  local live_path="$ROOT_DIR/$relative"
  local backup_path="$BACKUP_DIR/$relative"

  if [[ -d "$backup_path" ]]; then
    mkdir -p "$live_path"
    rsync -a --delete --exclude=/local/ "$backup_path/" "$live_path/"
  elif [[ -e "$backup_path" ]]; then
    mkdir -p "$(dirname "$live_path")"
    cp -a "$backup_path" "$live_path"
  fi
}

sync_directory() {
  local relative="$1"
  local source_path="$RELEASE_DIR/$relative"
  local live_path="$ROOT_DIR/$relative"

  [[ -d "$source_path" ]] || return 0

  # Keep the target directory inode so Docker bind mounts remain valid.
  mkdir -p "$live_path"
  if [[ "$relative" == dma ]]; then
    rsync -a --delete --exclude=/inc/env.local.php --exclude=/backend/inc/env.local.php --exclude=/local/ "$source_path/" "$live_path/"
  else
    rsync -a --delete --exclude=/local/ "$source_path/" "$live_path/"
  fi
}

sync_file() {
  local relative="$1"
  local source_path="$RELEASE_DIR/$relative"
  local live_path="$ROOT_DIR/$relative"

  [[ -f "$source_path" ]] || return 0

  if [[ "$relative" == infra/nginx/nginx.conf ]]; then
    if [[ -f "$live_path" ]] && cmp -s "$source_path" "$live_path"; then
      return 0
    fi
    NGINX_CONFIG_CHANGED=1
  fi
  mkdir -p "$(dirname "$live_path")"
  install -m 0644 "$source_path" "$live_path"
}

sync_platform_file() {
  local relative="$1"
  local source_path="$RELEASE_DIR/$relative"
  local live_path="$ROOT_DIR/$relative"

  [[ -f "$source_path" ]] || return 0
  if [[ -f "$live_path" ]] && cmp -s "$source_path" "$live_path"; then
    return 0
  fi

  mkdir -p "$(dirname "$live_path")"
  install -m 0644 "$source_path" "$live_path"
  PLATFORM_CONFIG_CHANGED=1
}

install_cron_jobs() {
  local cron_file target name existing keep
  local -a expected_targets=()

  for cron_file in "$ROOT_DIR"/infra/backup/cron/*.cron; do
    [[ -f "$cron_file" ]] || continue
    name="$(basename "${cron_file%.cron}")"
    if [[ "$name" == genesis-* ]]; then
      target="/etc/cron.d/$name"
    else
      target="/etc/cron.d/genesis-$name"
    fi
    sudo install -m 0644 "$cron_file" "$target"
    expected_targets+=("$target")
  done

  for existing in /etc/cron.d/genesis-*; do
    [[ -f "$existing" ]] || continue
    keep=0
    for target in "${expected_targets[@]}"; do
      [[ "$existing" == "$target" ]] && keep=1 && break
    done
    (( keep == 1 )) || sudo rm -f -- "$existing"
  done
}

install_logrotate_config() {
  if [[ -f "$LOGROTATE_SOURCE" ]]; then
    sudo install -o root -g root -m 0644 "$LOGROTATE_SOURCE" "$LOGROTATE_TARGET"
  else
    # Keep rollbacks to releases without this policy consistent.
    sudo rm -f -- "$LOGROTATE_TARGET"
  fi
}

install_systemd_units() {
  local unit

  for unit in "${SYSTEMD_UNITS[@]}"; do
    [[ -f "$SYSTEMD_SOURCE_DIR/$unit" ]] || fail "Missing systemd unit: $unit"
    sudo install -o root -g root -m 0644 "$SYSTEMD_SOURCE_DIR/$unit" "$SYSTEMD_TARGET_DIR/$unit"
  done

  sudo systemctl daemon-reload
  sudo systemctl enable genesis-post-reboot-health.service >/dev/null
  sudo systemctl enable --now genesis-weekly-maintenance.timer >/dev/null
}

restart_platform_services() {
  (( PLATFORM_CONFIG_CHANGED == 1 )) || return 0

  log "Applying monitoring and logging configuration changes"
  docker compose --env-file "$ROOT_DIR/infra/monitoring/.env" -f "$ROOT_DIR/infra/monitoring/docker-compose.monitoring.yml" config >/dev/null || return 1
  docker compose --env-file "$ROOT_DIR/infra/monitoring/.env" -f "$ROOT_DIR/infra/monitoring/docker-compose.monitoring.yml" restart prometheus grafana || return 1
  docker compose --env-file "$ROOT_DIR/infra/monitoring/.env" -f "$ROOT_DIR/infra/monitoring/docker-compose.monitoring.yml" up -d --no-build --remove-orphans --wait || return 1

  docker compose --env-file "$ROOT_DIR/infra/logging/.env" -f "$ROOT_DIR/infra/logging/docker-compose.logging.yml" config >/dev/null || return 1
  docker compose --env-file "$ROOT_DIR/infra/logging/.env" -f "$ROOT_DIR/infra/logging/docker-compose.logging.yml" up -d --no-build --remove-orphans --wait loki alloy || return 1

  # Recreating a monitoring container can change its address after the first
  # reload. Refresh every static upstream only after all services are healthy.
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T nginx nginx -t || return 1
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T nginx nginx -s reload || return 1
}

upsert_env_value() {
  local key="$1"
  local value="$2"

  touch "$ENV_FILE"

  if grep -q "^${key}=" "$ENV_FILE"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$value" >> "$ENV_FILE"
  fi
}

healthcheck() {
  local attempt
  local response

  for attempt in $(seq 1 24); do
    if response="$(curl -fsS --max-time 5 --resolve "$HOST_HEADER:443:127.0.0.1" "https://$HOST_HEADER/health" 2>/dev/null)"; then
      if printf '%s' "$response" | grep -Eq '"status"[[:space:]]*:[[:space:]]*"ok"'; then
        log "Healthcheck passed on attempt ${attempt}."
        return 0
      fi
    fi

    sleep 5
  done

  return 1
}

smoke_check() {
  local name="$1"
  local url="$2"
  local expected="$3"
  local attempt response status curl_exit

  for ((attempt=0; attempt<=12; attempt++)); do
    curl_exit=0
    response="$(curl -fsS --max-time 10 --write-out $'\n%{http_code}' "$url")" || curl_exit=$?
    status="${response##*$'\n'}"
    if (( curl_exit == 0 )) && [[ "$status" == 200 ]]; then
      if grep -Fq -- "$expected" <<< "${response%$'\n'*}"; then
        return 0
      fi
      log "Public smoke check returned an unexpected response for $name"
      return 1
    fi
    case "$status:$curl_exit" in
      502:*|503:*|504:*|000:6|000:7|000:28|000:35|000:52|000:55|000:56|\
      200:6|200:7|200:28|200:35|200:52|200:55|200:56)
        if (( attempt < 12 )); then
          sleep 5
          continue
        fi
        ;;
    esac
    log "Public smoke check failed for $name (HTTP $status, curl exit $curl_exit)"
    return 1
  done
}

check_step() {
  local name="$1"
  shift
  if "$@"; then
    return 0
  fi
  log "Post-deployment check failed: $name"
  return 1
}

prune_release_backups() {
  local -a backups=()
  local index

  mapfile -t backups < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r)
  for ((index=RELEASE_BACKUP_RETENTION; index<${#backups[@]}; index++)); do
    rm -rf -- "$BACKUP_ROOT/${backups[$index]}"
  done
}

rollback() {
  log "Starting rollback to previous release state."

  local item
  for item in "${BACKUP_ITEMS[@]}"; do
    restore_item "$item" || return 1
  done
  if [[ "$INSTALL_HOST_INTEGRATION" == 1 ]]; then
    install_cron_jobs || return 1
    install_logrotate_config || return 1
    install_systemd_units || return 1
  fi

  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" config >/dev/null || return 1
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --no-build --wait db app dma || return 1
  local -a nginx_recreate=()
  if (( NGINX_CONFIG_CHANGED == 1 )); then
    nginx_recreate=(--force-recreate)
  fi
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --no-deps --no-build --wait "${nginx_recreate[@]}" nginx || return 1
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T nginx nginx -t || return 1
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T nginx nginx -s reload || return 1

  restart_platform_services || return 1

  if [[ -f "$ROOT_DIR/infra/security/release-images.json" ]]; then
    python3 "$ROOT_DIR/scripts/release-images.py" verify "$ROOT_DIR/infra/security/release-images.json" "$PREVIOUS_IMAGE_TAG" --sudo-docker || return 1
  fi

  if healthcheck; then
    log "Rollback completed successfully."
    return 0
  fi

  return 1
}

trap cleanup EXIT

require_command docker
require_command cp
require_command curl
require_command grep
require_command install
require_command sed
require_command cmp
require_command rsync
if [[ "$INSTALL_HOST_INTEGRATION" == 1 ]]; then
  require_command sudo
  require_command systemctl
fi

[[ -n "$RELEASE_SHA" ]] || fail "Usage: deploy.sh <release-sha> <release-dir>"
[[ -n "$RELEASE_DIR" ]] || fail "Usage: deploy.sh <release-sha> <release-dir>"
[[ -d "$RELEASE_DIR" ]] || fail "Release directory not found: $RELEASE_DIR"
[[ -f "$RELEASE_DIR/app/Dockerfile" ]] || fail "Release is missing app/Dockerfile"
[[ -f "$RELEASE_DIR/app/schema.sql" ]] || fail "Release is missing app/schema.sql"
[[ -f "$RELEASE_DIR/dma/Dockerfile" ]] || fail "Release is missing dma/Dockerfile"
[[ -f "$RELEASE_DIR/infra/compose/docker-compose.yml" ]] || fail "Release is missing infra/compose/docker-compose.yml"
for unit in "${SYSTEMD_UNITS[@]}"; do
  [[ -f "$RELEASE_DIR/infra/systemd/$unit" ]] || fail "Release is missing infra/systemd/$unit"
done
[[ -f "$RELEASE_DIR/scripts/check-public-routing.py" ]] || fail "Release is missing routing verification"
[[ -f "$ENV_FILE" ]] || fail "Compose env file missing: $ENV_FILE"

# Detect unreadable/unwritable generated directories before any release file changes.
while IFS= read -r -d '' release_directory; do
  [[ -r "$release_directory" && -w "$release_directory" && -x "$release_directory" ]] || fail "Release-managed directory is not writable by the deploy user."
done < <(find "$ROOT_DIR/app" "$ROOT_DIR/dma" "$ROOT_DIR/docs" "$ROOT_DIR/scripts" "$ROOT_DIR/.github" -type d -print0)

mkdir -p "$RUNTIME_DIR" "$BACKUP_ROOT"

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  fail "Another deployment appears to be running."
fi

PREVIOUS_IMAGE_TAG="$(awk -F= '/^APP_IMAGE_TAG=/{print $2}' "$ENV_FILE" | tail -n1)"
PREVIOUS_IMAGE_REPOSITORY="$(awk -F= '/^APP_IMAGE_REPOSITORY=/{print $2}' "$ENV_FILE" | tail -n1)"
PREVIOUS_DMA_IMAGE_TAG="$(awk -F= '/^DMA_IMAGE_TAG=/{print $2}' "$ENV_FILE" | tail -n1)"
PREVIOUS_DMA_IMAGE_REPOSITORY="$(awk -F= '/^DMA_IMAGE_REPOSITORY=/{print $2}' "$ENV_FILE" | tail -n1)"
PREVIOUS_IMAGE_TAG="${PREVIOUS_IMAGE_TAG:-manual}"
PREVIOUS_IMAGE_REPOSITORY="${PREVIOUS_IMAGE_REPOSITORY:-genesis-app}"
PREVIOUS_DMA_IMAGE_TAG="${PREVIOUS_DMA_IMAGE_TAG:-manual}"
PREVIOUS_DMA_IMAGE_REPOSITORY="${PREVIOUS_DMA_IMAGE_REPOSITORY:-genesis-dma}"

if [[ "$PREVIOUS_IMAGE_REPOSITORY" != genesis-app || "$PREVIOUS_DMA_IMAGE_REPOSITORY" != genesis-dma ]]; then
  fail "Release image repositories must match the verified local deployment tags."
fi

log "Creating backup in $BACKUP_DIR"
for item in "${BACKUP_ITEMS[@]}"; do
  backup_item "$item"
done

case "$EMERGENCY_HOST_BUILD" in
  0)
    log "Pulling the scanned registry digests before changing live files"
    python3 "$RELEASE_DIR/scripts/release-images.py" prepare "$RELEASE_DIR/infra/security/release-images.json" "$RELEASE_SHA" --sudo-docker || fail "Scanned release images are unavailable or do not match."
    ;;
  1) log "Explicit emergency host-build requested; this bypasses CI image provenance." ;;
  *) fail "GENESIS_EMERGENCY_HOST_BUILD must be 0 or 1." ;;
esac

log "Syncing release files into live tree"
for item in "${SYNC_DIRS[@]}"; do
  sync_directory "$item"
done
for item in "${SYNC_FILES[@]}"; do
  sync_file "$item"
done
for item in "${PLATFORM_CONFIG_FILES[@]}"; do
  sync_platform_file "$item"
done

if [[ "$INSTALL_HOST_INTEGRATION" == 1 ]]; then
  install_cron_jobs
  install_logrotate_config
  install_systemd_units
fi

chmod 755 "$ROOT_DIR/scripts" || true
find "$ROOT_DIR/scripts" -maxdepth 1 -type f -name '*.sh' -exec chmod 750 {} \; || true

upsert_env_value APP_IMAGE_REPOSITORY "${PREVIOUS_IMAGE_REPOSITORY}"
upsert_env_value APP_IMAGE_TAG "$RELEASE_SHA"
upsert_env_value DMA_IMAGE_REPOSITORY "${PREVIOUS_DMA_IMAGE_REPOSITORY}"
upsert_env_value DMA_IMAGE_TAG "$RELEASE_SHA"

log "Validating Compose configuration"
docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" config >/dev/null

if [[ "$EMERGENCY_HOST_BUILD" == 1 ]]; then
  log "Emergency building app image tag ${RELEASE_SHA}"
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" build app dma
  rm -f -- "$ROOT_DIR/infra/security/release-images.json"
fi

log "Starting updated services"
docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --no-build --wait db app dma
nginx_recreate=()
if (( NGINX_CONFIG_CHANGED == 1 )); then
  # nginx.conf is a file bind mount. Recreate nginx to pick up the new inode.
  nginx_recreate=(--force-recreate)
fi
if ! { [[ "$EMERGENCY_HOST_BUILD" == 1 ]] || check_step "scanned runtime image digests" python3 "$ROOT_DIR/scripts/release-images.py" verify "$ROOT_DIR/infra/security/release-images.json" "$RELEASE_SHA" --sudo-docker; } \
  || ! check_step "nginx startup" docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --no-deps --no-build --wait "${nginx_recreate[@]}" nginx \
  || ! check_step "nginx config test" docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T nginx nginx -t \
  || ! check_step "nginx reload" docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T nginx nginx -s reload \
  || ! check_step "origin readiness" python3 "$ROOT_DIR/scripts/check-public-routing.py" --wait-for-origin \
  || ! check_step "monitoring and logging" restart_platform_services \
  || ! check_step "Grafana nonce headers" python3 "$ROOT_DIR/scripts/check-grafana-headers.py" \
  || ! check_step "origin routing" python3 "$ROOT_DIR/scripts/check-public-routing.py" --local --rounds 3 --gateway-retries 12 \
  || ! check_step "DMA boundary" python3 "$ROOT_DIR/scripts/check-dma-boundary.py" --origin-ip 127.0.0.1 \
  || ! check_step "security headers" python3 "$ROOT_DIR/scripts/check-security-headers.py" --origin-ip 127.0.0.1 \
  || ! smoke_check "shellr health" "https://shellr.net/health" '"status":"ok"' \
  || ! smoke_check "DMA showcase" "https://dma.shellr.net/" 'DMA Statistics Module'; then
  log "Post-deployment verification failed."
  if rollback; then
    fail "Deployment failed and rollback succeeded."
  else
    fail "Deployment failed and rollback also failed. Manual intervention required."
  fi
fi

rm -f -- "$ROOT_DIR/infra/monitoring/prometheus/alerts.yml" "$ROOT_DIR/infra/monitoring/alertmanager/alertmanager.yml"
sed -i '/^ALERTMANAGER_PORT=/d' "$ROOT_DIR/infra/monitoring/.env"

prune_release_backups

cat > "$STATE_FILE" <<EOF
LAST_DEPLOYED_SHA=$RELEASE_SHA
LAST_DEPLOYED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
LAST_BACKUP_DIR=$BACKUP_DIR
PREVIOUS_APP_IMAGE_REPOSITORY=$PREVIOUS_IMAGE_REPOSITORY
PREVIOUS_APP_IMAGE_TAG=$PREVIOUS_IMAGE_TAG
CURRENT_APP_IMAGE_REPOSITORY=$PREVIOUS_IMAGE_REPOSITORY
CURRENT_APP_IMAGE_TAG=$RELEASE_SHA
PREVIOUS_DMA_IMAGE_REPOSITORY=$PREVIOUS_DMA_IMAGE_REPOSITORY
PREVIOUS_DMA_IMAGE_TAG=$PREVIOUS_DMA_IMAGE_TAG
CURRENT_DMA_IMAGE_REPOSITORY=$PREVIOUS_DMA_IMAGE_REPOSITORY
CURRENT_DMA_IMAGE_TAG=$RELEASE_SHA
EOF

log "Deployment completed successfully."
