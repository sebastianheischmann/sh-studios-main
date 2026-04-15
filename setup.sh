#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════════════
# HKstudios – Production Setup Script for Debian 12 (Bookworm)
# ═══════════════════════════════════════════════════════════════════════════════
set -e

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

echo -e "${CYAN}"
echo "  _   _ _  __     _             _ _"
echo " | | | | |/ /    | |           | (_)"
echo " | |_| | ' / ___ | |_ _   _  __| |_  ___  ___"
echo " |  _  |  < / __|| __| | | |/ _\` | |/ _ \/ __|"
echo " | | | | . \\ \\__ \\| |_| |_| | (_| | | (_) \\__ \\"
echo " |_| |_|_|\\_\\___/ \\__|\\__,_|\\__,_|_|\\___/|___/"
echo -e "${NC}"
echo -e "${GREEN}HKstudios – Production Setup for Debian 12${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# ── 1. System dependencies ──────────────────────────────────────────────────
echo -e "\n${CYAN}[1/7] Installing system dependencies...${NC}"
sudo apt-get update -qq
sudo apt-get install -y curl wget git build-essential nginx

# ── 2. Node.js 20 LTS ───────────────────────────────────────────────────────
echo -e "\n${CYAN}[2/7] Installing Node.js 20 LTS...${NC}"
if ! command -v node &>/dev/null || [[ "$(node -v)" != v20* ]]; then
  curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
  sudo apt-get install -y nodejs
fi
echo -e "${GREEN}Node.js $(node -v) ready${NC}"
echo -e "${GREEN}npm $(npm -v) ready${NC}"

# ── 3. Environment file ──────────────────────────────────────────────────────
echo -e "\n${CYAN}[3/7] Setting up environment...${NC}"
if [ ! -f .env ]; then
  cp .env.example .env
  # Generate a random 64-char SESSION_SECRET
  SECRET=$(node -e "console.log(require('crypto').randomBytes(32).toString('hex'))")
  if [[ "$OSTYPE" == "darwin"* ]]; then
    sed -i '' "s/change-this-to-a-long-random-secret-string-minimum-32-chars/${SECRET}/" .env
  else
    sed -i "s/change-this-to-a-long-random-secret-string-minimum-32-chars/${SECRET}/" .env
  fi
  echo -e "${GREEN}.env created with random SESSION_SECRET${NC}"
  echo -e "${YELLOW}IMPORTANT: Edit .env and set your ADMIN_PASSWORD before starting!${NC}"
else
  echo -e "${GREEN}.env already exists, skipping${NC}"
fi

# ── 4. npm install ───────────────────────────────────────────────────────────
echo -e "\n${CYAN}[4/7] Installing Node.js dependencies...${NC}"
npm ci --prefer-offline 2>/dev/null || npm install

# ── 5. Database setup ────────────────────────────────────────────────────────
echo -e "\n${CYAN}[5/7] Setting up SQLite database...${NC}"
# Ensure uploads directory exists
mkdir -p public/uploads

# Generate Prisma client
npx prisma generate

# Push schema to DB (creates tables)
npx prisma db push --skip-generate

# Seed initial data
npx ts-node --compiler-options '{"module":"CommonJS"}' prisma/seed.ts

echo -e "${GREEN}Database initialized and seeded${NC}"

# ── 6. Production build ──────────────────────────────────────────────────────
echo -e "\n${CYAN}[6/7] Building for production...${NC}"
NODE_ENV=production npm run build
echo -e "${GREEN}Build complete${NC}"

# ── 7. Systemd service ───────────────────────────────────────────────────────
echo -e "\n${CYAN}[7/7] Creating systemd service...${NC}"
APP_DIR=$(pwd)
APP_USER=$(whoami)

sudo tee /etc/systemd/system/hkstudios.service > /dev/null << EOF
[Unit]
Description=HKstudios Next.js Application
After=network.target

[Service]
Type=simple
User=${APP_USER}
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/node_modules/.bin/next start -p 3000
Restart=always
RestartSec=5
Environment=NODE_ENV=production
EnvironmentFile=${APP_DIR}/.env
StandardOutput=syslog
StandardError=syslog
SyslogIdentifier=hkstudios

[Install]
WantedBy=multi-user.target
EOF

# Fix the ExecStart path
NEXT_BIN=$(which next 2>/dev/null || echo "${APP_DIR}/node_modules/.bin/next")
sudo sed -i "s|/usr/bin/node_modules/.bin/next|${NEXT_BIN}|" /etc/systemd/system/hkstudios.service

sudo systemctl daemon-reload
sudo systemctl enable hkstudios
sudo systemctl start hkstudios

echo -e "${GREEN}Systemd service 'hkstudios' started${NC}"

# ── Nginx configuration ──────────────────────────────────────────────────────
echo -e "\n${CYAN}Setting up Nginx reverse proxy...${NC}"

# Detect domain/IP
DOMAIN="${DOMAIN:-localhost}"

sudo tee /etc/nginx/sites-available/hkstudios > /dev/null << EOF
server {
    listen 80;
    server_name ${DOMAIN};

    # Security headers
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-XSS-Protection "1; mode=block" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    # Max upload size for images
    client_max_body_size 15M;

    # Gzip
    gzip on;
    gzip_vary on;
    gzip_min_length 256;
    gzip_types text/plain text/css application/json application/javascript text/xml application/xml application/xml+rss text/javascript;

    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection 'upgrade';
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_cache_bypass \$http_upgrade;
    }

    # Serve uploaded files directly via Nginx for performance
    location /uploads/ {
        alias ${APP_DIR}/public/uploads/;
        expires 30d;
        add_header Cache-Control "public, immutable";
    }

    # Static Next.js assets with long cache
    location /_next/static/ {
        proxy_pass http://127.0.0.1:3000;
        expires 1y;
        add_header Cache-Control "public, immutable";
    }
}
EOF

sudo ln -sf /etc/nginx/sites-available/hkstudios /etc/nginx/sites-enabled/hkstudios
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t && sudo systemctl restart nginx

# ── Done ─────────────────────────────────────────────────────────────────────
echo ""
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}✅  HKstudios is running!${NC}"
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
echo -e "  Website:      ${CYAN}http://${DOMAIN}${NC}"
echo -e "  Admin Panel:  ${CYAN}http://${DOMAIN}/admin/login${NC}"
echo -e "  Password:     ${YELLOW}Set in .env → ADMIN_PASSWORD${NC}"
echo ""
echo -e "  Useful commands:"
echo -e "  ${CYAN}sudo systemctl status hkstudios${NC}   – Check service status"
echo -e "  ${CYAN}sudo journalctl -u hkstudios -f${NC}   – View live logs"
echo -e "  ${CYAN}sudo systemctl restart hkstudios${NC}  – Restart app"
echo ""
echo -e "${YELLOW}Optional: For HTTPS, install Certbot:${NC}"
echo -e "  sudo apt install certbot python3-certbot-nginx"
echo -e "  sudo certbot --nginx -d yourdomain.com"
echo ""
