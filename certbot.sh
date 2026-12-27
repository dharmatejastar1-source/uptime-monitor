#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "Usage: $0 <email> <domain> [additional_domains...]"
  echo "Example: $0 admin@example.com example.com www.example.com"
  exit 1
fi

EMAIL="$1"
shift
DOMAINS=("$@")

# Build -d flags for certbot
DOMAIN_ARGS=()
for d in "${DOMAINS[@]}"; do
  DOMAIN_ARGS+=(-d "$d")
done

echo "[1/5] Checking Nginx configuration..."
sudo nginx -t
sudo systemctl enable --now nginx

echo "[2/5] Installing snapd and Certbot..."
sudo apt-get update -y
sudo apt-get install -y snapd
sudo snap install core
sudo snap refresh core

# Remove apt certbot if present to avoid conflicts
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
  sudo systemctl enable --now snap.certbot.renew.timer
elif systemctl list-timers --all | grep -q "certbot.timer"; then
  sudo systemctl enable --now certbot.timer
fi

sudo certbot renew --dry-run
sudo nginx -t
sudo systemctl reload nginx

echo "Done! SSL is active and auto-renewal dry-run succeeded."
