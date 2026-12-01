#!/usr/bin/env bash

# Validate config, pull images, deploy, verify & record deployment
set -Eeuo pipefail
umask 077

RELEASE_SHA="${1:?Release SHA is required}"
DOMAIN="${2:?Application domain is required}"
RELEASE_COMPOSE="${3:?Release Compose file is required}"

APP_DIR="/opt/quiz-app"
PROJECT_NAME="quiz-app"
STATE_DIR="${APP_DIR}/state"

COMPOSE_FILE="${APP_DIR}/docker-compose.prod.yml"
ENV_FILE="${APP_DIR}/.env"

RELEASE_TAG="sha-${RELEASE_SHA}"
REGISTRY="ghcr.io/keneojiteli"

SERVICES=(backend frontend webhook-receiver)

CANDIDATE_ENV=""
CANDIDATE_COMPOSE=""
BACKUP_DIR=""

DEPLOYMENT_STARTED=false
DEPLOYMENT_VERIFIED=false

log() {
    printf '[%s] %s\n' "$(date -u +'%FT%TZ')" "$*"
}

# Common Docker Compose command

compose_with() {
    local compose_file="$1"
    local env_file="$2"

    shift 2

    docker compose \
        --project-name "$PROJECT_NAME" \
        --project-directory "$APP_DIR" \
        --env-file "$env_file" \
        -f "$compose_file" \
        "$@"
}

current_compose() {
    compose_with "$COMPOSE_FILE" "$ENV_FILE" "$@"
}

candidate_compose() {
    compose_with "$CANDIDATE_COMPOSE" "$CANDIDATE_ENV" "$@"
}

# Retrieve the resolved image for a specific Compose service
get_service_image() {
    local compose_command="$1"
    local service="$2"

    "$compose_command" config --format json |
        python3 -c '
import json
import sys

config = json.load(sys.stdin)
print(config["services"][sys.argv[1]]["image"])
' "$service"
}
# HTTP health check helper

check_http() {
    curl --fail --silent --show-error \
        --retry 5 \
        --retry-delay 3 \
        --retry-connrefused \
        --max-time 10 \
        "$@" > /dev/null
}

# Validate application and monitoring health

verify_health() {
    local compose_command="$1"

    log "Validating Nginx configuration"

    "$compose_command" exec -T nginx nginx -t || return 1

    log "Reloading Nginx"

    "$compose_command" exec -T nginx nginx -s reload || return 1

    log "Verifying internal application networking"

    "$compose_command" exec -T nginx \
        wget -qO- http://backend:3000/health || return 1

    "$compose_command" exec -T nginx \
        wget -qO- http://frontend/ > /dev/null || return 1

    log "Verifying HTTPS"

    check_http \
        --resolve "${DOMAIN}:443:127.0.0.1" \
        "https://${DOMAIN}/nginx-health" || return 1

    check_http \
        --resolve "${DOMAIN}:443:127.0.0.1" \
        "https://${DOMAIN}/" || return 1

    log "Verifying monitoring services"

    check_http http://127.0.0.1:9090/-/ready || return 1
    check_http http://127.0.0.1:3001/api/health || return 1
    check_http http://127.0.0.1:9093/-/ready || return 1
    check_http http://127.0.0.1:8081/metrics || return 1
    check_http http://127.0.0.1:9100/metrics || return 1
}

# Restore previous configuration after deployment failure

recover_previous() {
    log "Attempting to restore previous deployment"

    cp "$BACKUP_DIR/docker-compose.prod.yml" "$COMPOSE_FILE" \
        || return 1

    cp "$BACKUP_DIR/.env" "$ENV_FILE" || return 1

    current_compose config --quiet || return 1

    current_compose up -d \
        --no-deps \
        --no-build \
        --pull never \
        --wait \
        --wait-timeout 180 \
        "${SERVICES[@]}" || return 1

    verify_health current_compose || return 1

    log "Previous deployment restored successfully"
}

# Cleanup and failure recovery

cleanup() {
    local exit_code=$?

    trap - EXIT

    if [[ "$exit_code" -ne 0 ]]; then

        log "Deployment failed with exit code $exit_code"

        if [[ "$DEPLOYMENT_STARTED" == true &&
              "$DEPLOYMENT_VERIFIED" == false ]]; then

            if recover_previous; then
                log "Failure recovery completed"
            else
                log "ERROR: Recovery failed. Manual intervention required."
                log "Backup directory: $BACKUP_DIR"
            fi

        fi
    fi

    if [[ -n "$CANDIDATE_ENV" ]]; then
        rm -f -- "$CANDIDATE_ENV"
    fi

    if [[ -n "$CANDIDATE_COMPOSE" ]]; then
        rm -f -- "$CANDIDATE_COMPOSE"
    fi

    exit "$exit_code"
}

trap cleanup EXIT
trap 'log "Error at line $LINENO"' ERR

# 1. Validate deployment input

if [[ ! "$RELEASE_SHA" =~ ^[0-9a-f]{40}$ ]]; then
    log "Invalid release SHA"
    exit 1
fi

test -s "$RELEASE_COMPOSE"

cd "$APP_DIR"

mkdir -p "$STATE_DIR"

# Prevent overlapping deployments

exec 9>"${STATE_DIR}/deploy.lock"

if ! flock -n 9; then
    log "Another deployment is already running"
    exit 1
fi

# 2. Verify existing production files

for FILE in \
    docker-compose.prod.yml \
    .env \
    backend.env \
    monitoring.env \
    nginx/app.conf \
    monitoring/prometheus.yml \
    monitoring/alert-rules.yml \
    monitoring/alertmanager.yml
do
    if [[ ! -f "$FILE" ]]; then
        log "Required file missing: $FILE"
        exit 1
    fi
done

test -d monitoring/secrets
test -d monitoring/grafana/provisioning

# 3. Verify existing TLS certificates

CERT_FILE="certbot/conf/live/${DOMAIN}/fullchain.pem"
KEY_FILE="certbot/conf/live/${DOMAIN}/privkey.pem"

# 3. Verify existing TLS certificates

CERT_FILE="certbot/conf/live/${DOMAIN}/fullchain.pem"
KEY_FILE="certbot/conf/live/${DOMAIN}/privkey.pem"

if [[ ! -f "$CERT_FILE" || ! -f "$KEY_FILE" ]]; then
    log "TLS certificate missing. Bootstrap is required."
    exit 1
fi

if ! openssl x509 \
    -in "$CERT_FILE" \
    -noout \
    -checkend 0
then
    log "TLS certificate expired or invalid. Renewal is required."
    exit 1
fi

log "Existing TLS certificate is valid"

# Verify HTTPS before modifying production containers

if ! check_http \
    --resolve "${DOMAIN}:443:127.0.0.1" \
    "https://${DOMAIN}/nginx-health"
then
    log "Existing HTTPS health check failed. Deployment aborted."
    exit 1
fi

log "Existing HTTPS health check passed"

# Prevent inherited variables overriding Compose .env

unset IMAGE_TAG
unset BACKEND_IMAGE_TAG
unset FRONT_IMAGE_TAG
unset RECEIVERS_IMAGE_TAG

# 4. Prepare candidate Compose and environment files

CANDIDATE_COMPOSE="$(mktemp "${APP_DIR}/compose.candidate.XXXXXX.yml")"

CANDIDATE_ENV="$(mktemp "${APP_DIR}/.env.candidate.XXXXXX")"

cp "$RELEASE_COMPOSE" "$CANDIDATE_COMPOSE"

# Preserve unrelated variables and remove legacy release tags

awk '!/^[[:space:]]*(IMAGE_TAG|BACKEND_IMAGE_TAG|FRONT_IMAGE_TAG|RECEIVERS_IMAGE_TAG|RELEASE_SHA)[[:space:]]*=/' \
    "$ENV_FILE" > "$CANDIDATE_ENV"

cat >> "$CANDIDATE_ENV" <<EOF

RELEASE_SHA=${RELEASE_SHA}
BACKEND_IMAGE_TAG=${RELEASE_TAG}
FRONT_IMAGE_TAG=${RELEASE_TAG}
RECEIVERS_IMAGE_TAG=${RELEASE_TAG}
EOF

# 5. Validate current and candidate Compose configurations

log "Validating existing production configuration"

current_compose config --quiet

log "Validating candidate production configuration"

candidate_compose config --quiet

# Ensure candidate application images match selected release

declare -A EXPECTED_IMAGES=(
    [backend]="${REGISTRY}/quiz-backend:${RELEASE_TAG}"
    [frontend]="${REGISTRY}/quiz-frontend:${RELEASE_TAG}"
    [webhook-receiver]="${REGISTRY}/quiz-webhook-receiver:${RELEASE_TAG}"
)

for SERVICE in "${SERVICES[@]}"; do

    # ACTUAL_IMAGE="$(candidate_compose config --images "$SERVICE")"
    ACTUAL_IMAGE="$(get_service_image candidate_compose "$SERVICE")"

    EXPECTED_IMAGE="${EXPECTED_IMAGES[$SERVICE]}"

    if [[ "$ACTUAL_IMAGE" != "$EXPECTED_IMAGE" ]]; then
        log "Image mismatch for $SERVICE"
        log "Expected: $EXPECTED_IMAGE"
        log "Actual: $ACTUAL_IMAGE"
        exit 1
    fi

    log "Verified $SERVICE: $ACTUAL_IMAGE"

done

# Reject infrastructure changes outside application deployment scope

python3 - \
    <(current_compose config --format json) \
    <(candidate_compose config --format json) <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    current = json.load(f)

with open(sys.argv[2]) as f:
    candidate = json.load(f)

for service in ("backend", "frontend", "webhook-receiver"):
    current["services"].pop(service, None)
    candidate["services"].pop(service, None)

if current != candidate:
    sys.exit(
        "Infrastructure configuration differs. "
        "Review changes before deploying."
    )

print("Infrastructure configuration unchanged")
PY

# 6. Back up existing production configuration

BACKUP_DIR="$(mktemp -d "${STATE_DIR}/before-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")"

cp "$COMPOSE_FILE" "$BACKUP_DIR/docker-compose.prod.yml"
cp "$ENV_FILE" "$BACKUP_DIR/.env"

log "Previous configuration saved: $BACKUP_DIR"

# Verify existing configuration matches running containers
# and that previous images remain available locally

for SERVICE in "${SERVICES[@]}"; do

    # OLD_IMAGE="$(current_compose config --images "$SERVICE")"
    OLD_IMAGE="$(get_service_image current_compose "$SERVICE")"

    CONTAINER_ID="$(current_compose ps -q "$SERVICE")"

    test -n "$CONTAINER_ID"

    RUNNING_IMAGE_ID="$(docker inspect \
        --format '{{.Image}}' "$CONTAINER_ID")"

    LOCAL_IMAGE_ID="$(docker image inspect \
        --format '{{.Id}}' "$OLD_IMAGE")"

    if [[ "$RUNNING_IMAGE_ID" != "$LOCAL_IMAGE_ID" ]]; then
        log "Recovery baseline mismatch for $SERVICE"
        exit 1
    fi

    printf '%s %s %s\n' \
        "$SERVICE" "$OLD_IMAGE" "$RUNNING_IMAGE_ID" \
        >> "$BACKUP_DIR/images.txt"

done

# 7. Pull existing release images with retries

log "Pulling release ${RELEASE_TAG}"

for SERVICE in "${SERVICES[@]}"; do

    PULL_SUCCESS=false

    for ATTEMPT in 1 2 3; do

        log "Pulling $SERVICE (attempt $ATTEMPT/3)"

        if candidate_compose pull "$SERVICE"; then
            PULL_SUCCESS=true
            log "Successfully pulled $SERVICE"
            break
        fi

        if [[ "$ATTEMPT" -lt 3 ]]; then
            log "Pull failed for $SERVICE. Retrying in 15 seconds."
            sleep 15
        fi

    done

    if [[ "$PULL_SUCCESS" != true ]]; then
        log "ERROR: Failed to pull $SERVICE after 3 attempts"
        exit 1
    fi

done

# Ensure pulling did not overwrite a previous image tag

while read -r SERVICE OLD_IMAGE OLD_ID; do

    LOCAL_ID="$(docker image inspect \
        --format '{{.Id}}' "$OLD_IMAGE")"

    if [[ "$LOCAL_ID" != "$OLD_ID" ]]; then
        log "Previous image tag changed: $OLD_IMAGE"
        exit 1
    fi

done < "$BACKUP_DIR/images.txt"

# 8. Deploy application containers

log "Starting selected release"

DEPLOYMENT_STARTED=true

candidate_compose up -d \
    --no-deps \
    --no-build \
    --pull never \
    --wait \
    --wait-timeout 180 \
    "${SERVICES[@]}"

# 9. Verify running application images

for SERVICE in "${SERVICES[@]}"; do

    CONTAINER_ID="$(candidate_compose ps -q "$SERVICE")"

    RUNNING_IMAGE_ID="$(docker inspect \
        --format '{{.Image}}' "$CONTAINER_ID")"

    EXPECTED_IMAGE_ID="$(docker image inspect \
        --format '{{.Id}}' "${EXPECTED_IMAGES[$SERVICE]}")"

    if [[ "$RUNNING_IMAGE_ID" != "$EXPECTED_IMAGE_ID" ]]; then
        log "Running image mismatch for $SERVICE"
        exit 1
    fi

done

# 10. Verify application and monitoring health

verify_health candidate_compose

# 11. Promote verified deployment configuration

log "Promoting verified Compose and environment files"

mv "$CANDIDATE_COMPOSE" "$COMPOSE_FILE"
mv "$CANDIDATE_ENV" "$ENV_FILE"

current_compose config --quiet

# 12. Record successful deployment

printf '%s release=%s status=success previous=%s\n' \
    "$(date -u +'%FT%TZ')" \
    "$RELEASE_SHA" \
    "$BACKUP_DIR" \
    >> "${STATE_DIR}/deployments.log"

DEPLOYMENT_VERIFIED=true

log "Deployment completed successfully"

current_compose ps
