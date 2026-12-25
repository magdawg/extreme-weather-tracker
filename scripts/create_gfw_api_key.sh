#!/usr/bin/env bash
# Create a Global Forest Watch Data API key and store it as the GFW_API_KEY
# GitHub Actions secret (and optionally in the local .env).
#
# GFW has no "get API key" button on its website — keys are minted through the
# Data API itself: log in for a short-lived token, then POST /auth/apikey.
# Keys expire after ~1 year; when the deforestation source starts logging 403s
# again, just re-run this script.
#
# Usage (from the repo root):   bash scripts/create_gfw_api_key.sh
#
# Your password and the new key are never printed or passed on the command
# line (so they don't show up in `ps` or shell history).
set -euo pipefail
umask 077  # anything this script creates (temp file, new .env) is owner-only

API="https://data-api.globalforestwatch.org"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

die() { echo "❌ $*" >&2; exit 1; }
command -v curl >/dev/null    || die "curl is required"
command -v python3 >/dev/null || die "python3 is required"

# Strip whitespace/newlines that sneak in when copy-pasting.
trim() { printf '%s' "$1" | tr -d '[:space:]'; }

# Pull a field out of a GFW JSON response, or print GFW's error and exit.
# Usage: json_field <field> <<<"$response"
json_field() {
  python3 -c '
import json, sys
field = sys.argv[1]
raw = sys.stdin.read()
try:
    body = json.loads(raw)
except ValueError:
    sys.exit(f"Unexpected response from GFW: {raw[:300]}")
data = body.get("data") if isinstance(body.get("data"), dict) else body
value = data.get(field) if isinstance(data, dict) else None
if not value:
    msg = body.get("message") or body.get("detail") or raw[:300]
    sys.exit(f"GFW said: {msg}")
print(value, end="")
' "$1"
}

echo "Global Forest Watch → API key setup"
echo "Paste your GFW login details (right-click or Cmd+V works)."
echo

read -r -p "Email: " GFW_EMAIL
GFW_EMAIL="$(trim "$GFW_EMAIL")"
[[ -n "$GFW_EMAIL" ]] || die "email is empty"

read -r -s -p "Password (hidden — paste it and press Enter): " GFW_PW
echo
[[ -n "$GFW_PW" ]] || die "password is empty"

# 1) Log in → short-lived bearer token. Password goes in via stdin.
echo "→ Logging in…"
# printf, not <<<: a here-string appends "\n", which would become part of the
# password and make every login fail.
TOKEN_RESP="$(printf '%s' "$GFW_PW" | curl -sS -X POST "$API/auth/token" \
  --data-urlencode "username=$GFW_EMAIL" \
  --data-urlencode "password@-")" || die "could not reach GFW"
unset GFW_PW
TOKEN="$(json_field access_token <<<"$TOKEN_RESP")" \
  || die "login failed. Check the email/password. If you signed up with Google/Facebook, set a password on your GFW account first."

# 2) Create the API key. Token goes in via stdin as a header, not argv.
echo "→ Creating API key…"
BODY="$(python3 -c 'import json,sys; print(json.dumps({
  "alias": "extreme-weather-tracker",
  "organization": "personal",
  "email": sys.argv[1],
  "domains": [],
}))' "$GFW_EMAIL")"
KEY_RESP="$(curl -sS -X POST "$API/auth/apikey" \
  -H "Content-Type: application/json" \
  -H @- -d "$BODY" <<<"Authorization: Bearer $TOKEN")" || die "could not reach GFW"
unset TOKEN
GFW_API_KEY="$(json_field api_key <<<"$KEY_RESP")" || die "key creation failed"
echo "✅ Key created (ends in …${GFW_API_KEY: -4})"

# 3) Quick sanity check that the key actually works.
STATUS="$(curl -sS -o /dev/null -w '%{http_code}' -G \
  "$API/dataset/gadm__integrated_alerts__iso_daily_alerts/latest/query/json" \
  --data-urlencode "sql=SELECT iso FROM data LIMIT 1" \
  -H @- <<<"x-api-key: $GFW_API_KEY")"
if [[ "$STATUS" == "200" ]]; then
  echo "✅ Test query succeeded"
else
  echo "⚠️  Test query returned HTTP $STATUS. The key may take a minute to activate."
fi

# 4) Save it as the GitHub Actions secret.
if command -v gh >/dev/null; then
  read -r -p "Save as GitHub secret GFW_API_KEY? [Y/n] " ans
  if [[ ! "$ans" =~ ^[Nn] ]]; then
    printf '%s' "$GFW_API_KEY" | gh secret set GFW_API_KEY --repo "$(cd "$REPO_ROOT" && gh repo view --json nameWithOwner -q .nameWithOwner)"
    echo "✅ GitHub secret GFW_API_KEY saved"
  fi
else
  echo "ℹ️  gh CLI not found. Add GFW_API_KEY manually under Settings → Secrets → Actions."
fi

# 5) Optionally save it to the local .env for local ingestion runs.
read -r -p "Also save to local .env? [y/N] " ans
if [[ "$ans" =~ ^[Yy] ]]; then
  ENV_FILE="$REPO_ROOT/.env"
  touch "$ENV_FILE"
  chmod 600 "$ENV_FILE"  # also tighten a pre-existing, world-readable .env
  if grep -q '^GFW_API_KEY=' "$ENV_FILE"; then
    # Replace the existing line in place (BSD/GNU sed compatible via temp file).
    tmp="$(mktemp)"
    grep -v '^GFW_API_KEY=' "$ENV_FILE" >"$tmp"
    printf 'GFW_API_KEY=%s\n' "$GFW_API_KEY" >>"$tmp"
    cat "$tmp" >"$ENV_FILE" && rm -f "$tmp"
  else
    [[ -s "$ENV_FILE" && -n "$(tail -c1 "$ENV_FILE")" ]] && echo >>"$ENV_FILE"
    printf 'GFW_API_KEY=%s\n' "$GFW_API_KEY" >>"$ENV_FILE"
  fi
  echo "✅ Saved to .env (git-ignored)"
fi

unset GFW_API_KEY
echo "Done. Deforestation will ingest on the next run once PR #1 is merged."
