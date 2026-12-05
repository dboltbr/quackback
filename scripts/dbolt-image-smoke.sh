#!/usr/bin/env bash
set -euo pipefail

image=${1:?image required}
revision=${2:?source revision required}
[[ "$revision" =~ ^[0-9a-f]{40}$ ]]

tmp=$(mktemp -d)
project="quackback-smoke-$(basename "$tmp" | tr '[:upper:]' '[:lower:]' | tr -cd '[:alnum:]')"
app="$project-app"
compose() { timeout 90s docker compose -p "$project" -f "$tmp/compose.yml" "$@"; }
cleanup() {
  timeout 15s docker rm -f "$app" >/dev/null 2>&1 || true
  compose down --volumes >/dev/null 2>&1 || true
  rm -f "$tmp/compose.yml" "$tmp/portal.html" "$tmp/widget.html"
  rmdir "$tmp"
}
trap cleanup EXIT

export QB_SMOKE_IMAGE="$image"
cat > "$tmp/compose.yml" <<'YAML'
services:
  postgres:
    image: pgvector/pgvector:pg17
    environment:
      POSTGRES_PASSWORD: disposable-local-postgres
    healthcheck:
      test: [CMD, pg_isready, -h, 127.0.0.1]
      interval: 1s
      timeout: 2s
      retries: 45
  app:
    image: ${QB_SMOKE_IMAGE:?}
    environment:
      BASE_URL: http://127.0.0.1:3000
      DATABASE_URL: postgresql://quackback:disposable-local-quackback@postgres:5432/quackback
      DB_POOL_MAX: '6'
      QUACKBACK_ROLE: all
      SECRET_KEY: disposable-smoke-key-for-local-isolated-test-only
      SEED_DATABASE: 'true'
YAML

compose up -d --wait --wait-timeout 60 postgres
compose exec -T postgres psql -q -U postgres -v ON_ERROR_STOP=1 <<'SQL'
CREATE ROLE quackback LOGIN PASSWORD 'disposable-local-quackback' CONNECTION LIMIT 8;
CREATE DATABASE quackback OWNER quackback;
\connect quackback
CREATE EXTENSION vector;
CREATE EXTENSION pg_trgm;
SQL
compose exec -T postgres psql -U postgres -Atc \
  "SELECT rolconnlimit, rolsuper, rolcreatedb, rolcreaterole FROM pg_roles WHERE rolname = 'quackback'" |
  grep -Fx '8|f|f|f'

compose run --no-deps --pull never -d --name "$app" -p '127.0.0.1::3000' app
port=$(timeout 15s docker port "$app" 3000/tcp)
base="http://${port:?}"
request() { timeout 15s curl --max-time 10s -sS -H 'Host: 127.0.0.1:3000' "$@"; }
if ! timeout 105s curl --max-time 5s --retry 25 --retry-delay 1 --retry-all-errors \
  --retry-max-time 100 --fail --silent --show-error -H 'Host: 127.0.0.1:3000' \
  "$base/api/health/ready" | jq -e '.status == "ok"'; then
  timeout 15s docker inspect --format 'status={{.State.Status}} exit={{.State.ExitCode}}' "$app" >&2
  exit 1
fi
request --fail "$base/api/health/live" | jq -e '.status == "ok"'
request --fail -H 'Accept: text/html' -H 'Accept-Language: en' "$base/" > "$tmp/portal.html"
grep -Fq "href=\"https://github.com/dboltbr/quackback/tree/$revision\">Código-fonte</a>" "$tmp/portal.html"
request --fail -H 'Accept: text/html' -H 'Accept-Language: en' "$base/widget/" > "$tmp/widget.html"
for page in portal widget; do
  if grep -Eq 'Powered by (<!--[^>]*-->)*Quackback' "$tmp/$page.html"; then
    echo "Unexpected Powered by badge in $page" >&2
    exit 1
  fi
done
timeout 15s docker exec "$app" sh -c 'test -s /app/LICENSE && test -s /app/NOTICE'

compose stop -t 1 postgres
[[ $(request --output /dev/null --write-out '%{http_code}' "$base/api/health/ready") == 503 ]]
request --fail "$base/api/health/live" | jq -e '.status == "ok"'
echo 'Limited-role boot, portal source link, notices and probe behavior passed.'
