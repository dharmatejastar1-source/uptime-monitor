#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "Usage: $0 <email> <domain> [additional_domains...]"
  echo "Example: $0 admin@example.com uptime-monitor.mdtdevops.online"
  exit 1
fi

EMAIL="$1"
shift

# Filter out raw IPv4/IPv6 addresses (Let's Encrypt rejects IP addresses)
DOMAINS=()
for arg in "$@"; do
  clean="${arg#http://}"
  clean="${clean#https://}"
  clean="${clean%%/*}"
  clean="${clean%;}"
  if [[ "$clean" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "Skipping IP address '$clean' (Let's Encrypt requires a domain name)."
    continue
  fi
  [ -n "$clean" ] && DOMAINS+=("$clean")
done

if [ "${#DOMAINS[@]}" -eq 0 ]; then
  echo "Error: No valid domain names provided."
  exit 1
fi

PRIMARY_DOMAIN="${DOMAINS[0]}"
SERVER_NAMES="${DOMAINS[*]}"

DOMAIN_ARGS=()
for d in "${DOMAINS[@]}"; do
  DOMAIN_ARGS+=(-d "$d")
done

echo "[1/5] Checking DNS and Nginx..."
if command -v dig >/dev/null 2>&1; then
  RESOLVED_IP="$(dig +short A "$PRIMARY_DOMAIN" | tail -n1 || true)"
  echo "DNS A record for $PRIMARY_DOMAIN -> ${RESOLVED_IP:-<none>}"
fi

# Ensure an Nginx site config exists with server_name for the domain
SITE_CONF="/etc/nginx/sites-available/${PRIMARY_DOMAIN}"
if [ -d /etc/nginx/sites-available ] && [ ! -f "$SITE_CONF" ]; then
  sudo tee "$SITE_CONF" >/dev/null <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${SERVER_NAMES};

    root /var/www/html;
    index index.html index.nginx-debian.html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
  sudo ln -sf "$SITE_CONF" "/etc/nginx/sites-enabled/${PRIMARY_DOMAIN}"
fi

sudo nginx -t
sudo systemctl enable --now nginx

echo "[2/5] Installing snapd and Certbot..."
sudo apt-get update -y
sudo apt-get install -y snapd
sudo snap wait system seed.loaded || true
sudo snap install core
sudo snap refresh core

if dpkg -l | grep -qE '^ii\s+certbot\s'; then
  sudo apt-get remove -y certbot python3-certbot-nginx || true
fi

sudo snap install --classic certbot
sudo ln -sf /snap/bin/certbot /usr/bin/certbot

echo "[3/5] Opening UFW ports 80/443 if UFW is active..."
if command -v ufw >/dev/null 2>&1 && sudo ufw status | grep -q "Status: active"; then
  sudo ufw allow "Nginx Full"
fi

echo "[4/5] Requesting and installing Let's Encrypt certificate..."
sudo certbot --nginx \
  --non-interactive \
  --agree-tos \
  --email "$EMAIL" \
  --redirect \
  "${DOMAIN_ARGS[@]}"

echo "[5/5] Verifying automatic renewal..."
if systemctl list-timers --all | grep -q "snap.certbot.renew.timer"; then
  sudo systemctl enable --now snap.certbot.renew.timer || true
elif systemctl list-timers --all | grep -q "certbot.timer"; then
  sudo systemctl enable --now certbot.timer || true
fi

sudo certbot renew --dry-run
sudo nginx -t
sudo systemctl reload nginx

echo "Done! SSL is active for: ${SERVER_NAMES}"
