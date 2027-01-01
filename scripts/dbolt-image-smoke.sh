#!/usr/bin/env bash
set -euo pipefail

image=${1:?image required}

tmp=$(mktemp -d)
project="quackback-smoke-$(basename "$tmp" | tr '[:upper:]' '[:lower:]' | tr -cd '[:alnum:]')"
app="$project-app"
mailpit="$project-mailpit"
compose() { timeout 90s docker compose -p "$project" -f "$tmp/compose.yml" "$@"; }
cleanup() {
  timeout 15s docker rm -f "$app" "$mailpit" >/dev/null 2>&1 || true
  compose down --volumes >/dev/null 2>&1 || true
  rm -f "$tmp/compose.yml" "$tmp/portal.html" "$tmp/widget.html"
  rmdir "$tmp"
}
trap cleanup EXIT

export QB_SMOKE_IMAGE="$image"
cat > "$tmp/compose.yml" <<'YAML'
services:
  postgres:
    image: pgvector/pgvector:pg17@sha256:b513c48566e4777cd3370451400000c78eda6a08131d68f4c31d4a76f27bd8fd
    environment:
      POSTGRES_PASSWORD: disposable-local-postgres
    healthcheck:
      test: [CMD, pg_isready, -h, 127.0.0.1]
      interval: 1s
      timeout: 2s
      retries: 45
  mailpit:
    image: axllent/mailpit:v1.29.2@sha256:030f06031ce5c60913ac9363da1ab0d4be6fd2a78147dd0e1ca0fcac665d6b34
  app:
    image: ${QB_SMOKE_IMAGE:?}
    environment:
      BASE_URL: http://127.0.0.1:3000
      DATABASE_URL: postgresql://quackback:disposable-local-quackback@postgres:5432/quackback
      DB_POOL_MAX: '6'
      EMAIL_FROM: Help <help@example.test>
      EMAIL_SMTP_HOST: mailpit
      EMAIL_SMTP_PORT: '1025'
      QUACKBACK_ROLE: all
      SECRET_KEY: disposable-smoke-key-for-local-isolated-test-only
      SEED_ALLOW_PRODUCTION: 'true'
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

compose run --no-deps --use-aliases -d --name "$mailpit" -p '127.0.0.1::8025' mailpit
compose run --no-deps --pull never -d --name "$app" -p '127.0.0.1::3000' app
port=$(timeout 15s docker port "$app" 3000/tcp)
mail_port=$(timeout 15s docker port "$mailpit" 8025/tcp)
base="http://${port:?}"
mail="http://${mail_port:?}"
request() { timeout 15s curl --max-time 10 -sS -H 'Host: 127.0.0.1:3000' "$@"; }
if ! timeout 105s curl --max-time 5 --retry 25 --retry-delay 1 --retry-all-errors \
  --retry-max-time 100 --fail --silent --show-error -H 'Host: 127.0.0.1:3000' \
  "$base/api/health/ready" | jq -e '.status == "ok"'; then
  timeout 15s docker inspect --format 'status={{.State.Status}} exit={{.State.ExitCode}}' "$app" >&2
  exit 1
fi
request --fail "$base/api/health/live" | jq -e '.status == "ok"'
request --fail -H 'Accept: text/html' -H 'Accept-Language: en' "$base/" > "$tmp/portal.html"
request --fail -H 'Accept: text/html' -H 'Accept-Language: en' "$base/widget/" > "$tmp/widget.html"
for page in portal widget; do
  if grep -Eq 'utm_source=powered-by' "$tmp/$page.html"; then
    echo "Unexpected Powered by badge in $page" >&2
    exit 1
  fi
  for hidden in 'Código-fonte' 'github.com/dboltbr/quackback'; do
    if grep -Fq "$hidden" "$tmp/$page.html"; then
      echo "Unexpected source link in $page: $hidden" >&2
      exit 1
    fi
  done
done
timeout 15s docker exec "$app" sh -c 'test -s /app/LICENSE && test -s /app/NOTICE'

request --fail --output /dev/null -H 'Origin: http://127.0.0.1:3000' \
  -H 'Content-Type: application/json' \
  --data '{"email":"demo@example.com","redirectTo":"/auth/reset-password"}' \
  "$base/api/auth/request-password-reset"
message=$(timeout 15s curl --max-time 10 --fail --silent --show-error "$mail/api/v1/messages" |
  jq -er '.messages[] | select(.Subject | startswith("Reset your")) | .ID')
timeout 15s curl --max-time 10 --fail --silent --show-error "$mail/api/v1/message/$message" |
  jq -e '(.HTML | contains("Reset your password")) and
    ([.HTML, .Text] | all(contains("Powered by Quackback") | not))'

compose stop -t 1 postgres
[[ $(request --output /dev/null --write-out '%{http_code}' "$base/api/health/ready") == 503 ]]
request --fail "$base/api/health/live" | jq -e '.status == "ok"'
echo 'Limited-role boot, no source link, notices, email badge and probe behavior passed.'
