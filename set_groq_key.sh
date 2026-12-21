#!/usr/bin/env bash
# set_groq_key.sh — paste a Groq API key into .env without it showing on screen
# or landing in shell history, then check that Groq accepts it.
set -euo pipefail
ENV_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.env"

printf "Paste your Groq API key (it won't be shown), then press Enter: "
read -rs key
echo
key="$(printf '%s' "$key" | tr -d '[:space:]')"
if [ -z "$key" ]; then
    echo "No key entered — nothing changed."
    exit 1
fi

touch "$ENV_FILE"
chmod 600 "$ENV_FILE"
# Replace an existing GROQ_API_KEY line, or add one.
tmp="$(mktemp)"
grep -v '^GROQ_API_KEY=' "$ENV_FILE" > "$tmp" || true
printf 'GROQ_API_KEY=%s\n' "$key" >> "$tmp"
mv "$tmp" "$ENV_FILE"
chmod 600 "$ENV_FILE"
echo "Saved to $ENV_FILE"

code="$(curl -s -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer $key" -H "User-Agent: Echo/1.0" \
    https://api.groq.com/openai/v1/models)"
if [ "$code" = "200" ]; then
    echo "Groq accepted the key. Echo will use it from the next dictation."
else
    echo "Groq answered HTTP $code — the key may be wrong or inactive. Run this script again to replace it."
fi
