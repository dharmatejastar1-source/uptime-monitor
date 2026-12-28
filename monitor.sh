#!/usr/bin/env bash
# Simple website monitor (no frameworks)
# Checks sites from sites.txt, saves results to results.tsv,
# rebuilds public/index.html, and alerts Discord ONLY on state changes.

set -u

BASE_DIR="/home/ubuntu/uptime-monitor"
SITES_FILE="${BASE_DIR}/sites.txt"
STATE_DIR="${BASE_DIR}/state"
RESULTS_FILE="${BASE_DIR}/results.tsv"
HTML_FILE="${BASE_DIR}/public/index.html"
SECRETS_FILE="/etc/monitor/secrets.env"

mkdir -p "$STATE_DIR" "$(dirname "$RESULTS_FILE")" "$(dirname "$HTML_FILE")"

# Load DISCORD_WEBHOOK_URL (kept out of Git via .gitignore)
if [[ -f "$SECRETS_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$SECRETS_FILE"
fi

send_discord_alert() {
    local message="$1"
    [[ -z "${DISCORD_WEBHOOK_URL:-}" ]] && return 0

    curl -fsS -m 10 -X POST \
        -H "Content-Type: application/json" \
        -d "{\"content\": $(printf '%s' "$message" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
        "$DISCORD_WEBHOOK_URL" >/dev/null || true
}

TMP_RESULTS="$(mktemp)"
TIMESTAMP="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"

while IFS= read -r site || [[ -n "$site" ]]; do
    # Strip comments and whitespace
    site="${site%%#*}"
    site="$(echo "$site" | xargs)"
    [[ -z "$site" ]] && continue

    # Measure HTTP status code and response time (seconds)
    metrics="$(curl -Ls -o /dev/null -m 10 \
        -w '%{http_code} %{time_total}' \
        "https://${site}" 2>/dev/null || echo "000 0")"

    code="${metrics%% *}"
    latency="${metrics#* }"

    if [[ "$code" =~ ^[23][0-9]{2}$ ]]; then
        status="UP"
    else
        status="DOWN"
    fi

    printf '%s\t%s\t%s\t%s\n' "$site" "$status" "$code" "$latency" >> "$TMP_RESULTS"

    # Alert only on UP/DOWN transitions
    state_file="${STATE_DIR}/$(echo "$site" | tr -c 'A-Za-z0-9._-' '_')"
    prev_status=""
    [[ -f "$state_file" ]] && prev_status="$(<"$state_file")"

    if [[ "$status" != "$prev_status" ]]; then
        printf '%s\n' "$status" > "$state_file"
        if [[ -n "$prev_status" ]]; then
            send_discord_alert "Monitor: **${site}** changed from **${prev_status}** to **${status}** (HTTP ${code}, ${latency}s)"
        else
            send_discord_alert "Monitor: **${site}** initial state is **${status}** (HTTP ${code}, ${latency}s)"
        fi
    fi
done < "$SITES_FILE"

mv "$TMP_RESULTS" "$RESULTS_FILE"

# Rebuild static HTML page from results.tsv
{
    cat <<EOF
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Site Monitor</title>
  <style>
    body { font-family: system-ui, sans-serif; margin: 2rem; }
    table { border-collapse: collapse; width: 100%; max-width: 720px; }
    th, td { border: 1px solid #ddd; padding: 8px 12px; text-align: left; }
    .UP { color: #137333; font-weight: 600; }
    .DOWN { color: #c5221f; font-weight: 600; }
  </style>
</head>
<body>
  <h1>Site Monitor</h1>
  <p>Last updated: ${TIMESTAMP}</p>
  <table>
    <thead><tr><th>Site</th><th>Status</th><th>HTTP</th><th>Time (s)</th></tr></thead>
    <tbody>
EOF

    while IFS=$'\t' read -r site status code latency; do
        printf '      <tr><td>%s</td><td class="%s">%s</td><td>%s</td><td>%s</td></tr>\n' \
            "$site" "$status" "$status" "$code" "$latency"
    done < "$RESULTS_FILE"

    cat <<'EOF'
    </tbody>
  </table>
</body>
</html>
EOF
} > "${HTML_FILE}.tmp" && mv "${HTML_FILE}.tmp" "$HTML_FILE"
