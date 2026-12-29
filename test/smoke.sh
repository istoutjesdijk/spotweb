#!/usr/bin/env bash
# Boots the standalone stack against a freshly built image and verifies the
# container comes up, serves the health endpoint, renders the UI, and bootstraps
# the database schema without fatal errors. Used by CI and can be run locally:
#
#   SPOTWEB_IMAGE=spotweb:test ./test/smoke.sh
#
set -euo pipefail

cd "$(dirname "$0")/.."

COMPOSE_FILE="deploy/standalone/docker-compose.yml"
export SPOTWEB_IMAGE="${SPOTWEB_IMAGE:-spotweb:test}"
export MYSQL_PASSWORD="smoketest"
export SPOTWEB_PORT="8081"

cleanup() {
    echo "--- spotweb logs ---"
    docker compose -f "$COMPOSE_FILE" logs spotweb || true
    docker compose -f "$COMPOSE_FILE" down -v || true
}
trap cleanup EXIT

docker compose -f "$COMPOSE_FILE" up -d

echo "Waiting for spotweb to become healthy..."
status="starting"
for _ in $(seq 1 60); do
    status="$(docker inspect --format '{{.State.Health.Status}}' spotweb 2>/dev/null || echo starting)"
    [ "$status" = "healthy" ] && break
    [ "$status" = "unhealthy" ] && { echo "container reported unhealthy"; exit 1; }
    sleep 5
done
if [ "$status" != "healthy" ]; then
    echo "spotweb did not become healthy in time"
    exit 1
fi

base="http://127.0.0.1:${SPOTWEB_PORT}"

echo "Checking ${base}/healthz"
curl -fsS "$base/healthz" | grep -q ok

echo "Checking ${base}/ returns a valid HTTP status"
code="$(curl -s -o /dev/null -w '%{http_code}' "$base/")"
case "$code" in
    200|302) echo "GET / -> $code" ;;
    *) echo "GET / returned unexpected status $code"; exit 1 ;;
esac

echo "Verifying the schema upgrade ran without fatal errors"
if docker compose -f "$COMPOSE_FILE" logs spotweb | grep -qiE 'SpotWeb crashed|PHP Fatal|Fatal error'; then
    echo "Found a fatal error in the logs"
    exit 1
fi

echo "Verifying the fallback newsserver patch is in place"
docker compose -f "$COMPOSE_FILE" exec -T spotweb sh -c '
    cd /var/www/spotweb &&
    grep -q "Services_Nntp_FailoverTransport::wrap" lib/services/Nntp/Services_Nntp_ClientPool.php &&
    grep -q "Services_Nntp_FallbackServers::SettingName" templates/we1rdo/editsettings.inc.php templates/modern/editsettings.inc.php &&
    php -r "require \"vendor/autoload.php\"; require \"lib/services/Nntp/Services_Nntp_ClientPool.php\"; exit(count(Services_Nntp_FallbackServers::slots(null)) === Services_Nntp_FallbackServers::MaxServers ? 0 : 1);"
' || { echo "fallback newsserver patch missing"; exit 1; }

echo "Verifying the spotter list patch is in place"
docker compose -f "$COMPOSE_FILE" exec -T spotweb sh -c '
    cd /var/www/spotweb &&
    grep -q "gbl.spotterid IS NULL" lib/dao/Mysql/Dao_Mysql_Spot.php &&
    grep -q "\[.spotterid., .reversestamp.\]" lib/dbstruct/SpotStruct_abs.php
' || { echo "spotter list patch missing"; exit 1; }

echo "Smoke test passed"
