#!/usr/bin/env bash
# Website uptime monitor with automatic Nginx setup, HTML dashboard rebuild,
# and Discord alerts on state changes.

set -u

BASE_DIR="/home/ubuntu/uptime-monitor"
SITES_FILE="${BASE_DIR}/sites.txt"
STATE_DIR="${BASE_DIR}/state"
RESULTS_FILE="${BASE_DIR}/results.tsv"
PUBLIC_DIR="${BASE_DIR}/public"
HTML_FILE="${PUBLIC_DIR}/index.html"
SECRETS_FILE="/etc/monitor/secrets.env"
NGINX_SITE="/etc/nginx/sites-available/monitor"

mkdir -p "$STATE_DIR" "$PUBLIC_DIR"

# 1. One-time Nginx installation & virtual host setup (for ALB/ACM -> Port 80)
if [[ ! -f "$NGINX_SITE" ]]; then
    if ! command -v nginx >/dev/null 2>&1; then
        sudo apt-get update -qq && sudo apt-get install -y -qq nginx
    fi

    # Allow Nginx (www-data) to traverse /home/ubuntu to reach public/index.html
    chmod o+x /home/ubuntu "$BASE_DIR" "$PUBLIC_DIR"

    sudo tee "$NGINX_SITE" > /dev/null <<EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;

    root ${PUBLIC_DIR};
    index index.html;

    server_name _;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

    sudo rm -f /etc/nginx/sites-enabled/default
    sudo ln -sf "$NGINX_SITE" /etc/nginx/sites-enabled/monitor
    sudo nginx -t && sudo systemctl enable --now nginx && sudo systemctl reload nginx
fi

# 2. Load DISCORD_WEBHOOK_URL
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

# 3. Check each site
while IFS= read -r site || [[ -n "$site" ]]; do
    site="${site%%#*}"
    site="$(echo "$site" | xargs)"
    [[ -z "$site" ]] && continue

    response="$(curl -Ls --http2 --compressed -m 10 \
        -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" \
        -H "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -H "Sec-Fetch-Dest: document" \
        -H "Sec-Fetch-Mode: navigate" \
        -H "Sec-Fetch-Site: none" \
        -w '\n%{http_code} %{time_total}' \
        "https://${site}" 2>/dev/null || printf '\n000 0')"

    metrics="$(echo "$response" | tail -n 1)"
    body="$(echo "$response" | sed '$d')"
    code="${metrics%% *}"
    latency="${metrics#* }"

    if [[ "$code" =~ ^[23][0-9]{2}$ ]]; then
        status="UP"
    elif [[ "$code" == "403" || "$code" == "503" ]] && echo "$body" | grep -qiE "<html|<title|amazon|cloudflare|akamai"; then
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

# 4. Rebuild static HTML frontend (auto-refreshes every 60s in browser)
{
    cat <<EOF
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta http-equiv="refresh" content="60">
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
