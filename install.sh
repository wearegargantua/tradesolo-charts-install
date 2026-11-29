#!/usr/bin/env bash
# Tradesolo Charts installer: sets up your own server to run Tradesolo Charts.
#
#   curl -fsSL https://raw.githubusercontent.com/wearegargantua/tradesolo-charts-install/main/install.sh | sudo bash
#
# It checks the server, installs Docker, signs in to the private image registry with your tradesolo key,
# starts the app with your password set (nothing is reachable before that), and puts it behind HTTPS on
# your domain (Caddy, with free automatic certificates). Run it again any time to repair or update an
# install; your data is kept.
#
# Supported servers: Ubuntu 22.04, 24.04 or 26.04 (LTS), x86-64, at least 2 CPUs, 4 GB RAM and 40 GB disk.
# Answers can come from the environment instead of the prompts (for automated installs):
#   TRADESOLO_KEY, CHARTS_DOMAIN, CHARTS_PASSWORD, CHARTS_EMAIL (optional, for certificate notices).
set -euo pipefail

# the API on its own domain (the website's domain can move; this one doesn't)
TRADESOLO_API="${TRADESOLO_API:-https://v2-api.tradesolo.io}"
DIR=/opt/tradesolo-charts
CADDY_IMAGE=caddy:2.8.4
MIN_CPUS=2
MIN_MEM_MB=3700   # "4 GB" servers report a little under 4096
MIN_DISK_GB=30

bold=$'\e[1m'; dim=$'\e[2m'; green=$'\e[32m'; yellow=$'\e[33m'; red=$'\e[31m'; reset=$'\e[0m'
step() { printf '\n%s==>%s %s%s%s\n' "$green" "$reset" "$bold" "$*" "$reset"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '%s    ! %s%s\n' "$yellow" "$*" "$reset"; }
die() { printf '\n%s✗ %s%s\n' "$red" "$*" "$reset" >&2; exit 1; }
# prompts read the terminal: the script itself arrives on stdin through the pipe
ask() { local var=$1 prompt=$2 secret=${3:-}; local v
  if [ -n "$secret" ]; then read -r -s -p "    $prompt" v < /dev/tty; echo > /dev/tty; else read -r -p "    $prompt" v < /dev/tty; fi
  printf -v "$var" '%s' "$v"; }

printf '%s\n' "${bold}Tradesolo Charts${reset} ${dim}· installer${reset}"

# ---- the server ----------------------------------------------------------------------------------------
step "Checking this server"
[ "$(id -u)" -eq 0 ] || die "Run it as root: curl -fsSL … | sudo bash"
. /etc/os-release 2>/dev/null || die "Can't tell which OS this is (no /etc/os-release)"
[ "${ID:-}" = "ubuntu" ] && [[ "${VERSION_ID:-}" =~ ^(22\.04|24\.04|26\.04)$ ]] \
  || die "Ubuntu 22.04, 24.04 or 26.04 is required (this is ${PRETTY_NAME:-unknown})"
[ "$(uname -m)" = "x86_64" ] || die "An x86-64 server is required (this one is $(uname -m))"
cpus=$(nproc); mem=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo); disk=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
[ "$cpus" -ge "$MIN_CPUS" ] || die "At least $MIN_CPUS CPUs are required (this server has $cpus)"
[ "$mem" -ge "$MIN_MEM_MB" ] || die "At least 4 GB of RAM is required (this server has ${mem} MB)"
[ "$disk" -ge "$MIN_DISK_GB" ] || die "At least ${MIN_DISK_GB} GB of free disk is required (this server has ${disk} GB)"
info "$PRETTY_NAME · $cpus CPUs · $((mem / 1024)) GB RAM · ${disk} GB free"

existing=""
[ -f "$DIR/compose.yml" ] && existing=1 && info "An existing install was found in $DIR: it'll be updated, its data kept"

# ---- answers -------------------------------------------------------------------------------------------
step "Your details"
KEY="${TRADESOLO_KEY:-}"
[ -z "$KEY" ] && [ -f "$DIR/tradesolo.key" ] && KEY=$(cat "$DIR/tradesolo.key")
while [ -z "$KEY" ]; do ask KEY "tradesolo key (from tradesolo.io → Tradesolo Charts): " secret; done

DOMAIN="${CHARTS_DOMAIN:-}"
[ -z "$DOMAIN" ] && [ -f "$DIR/Caddyfile" ] && DOMAIN=$(awk 'NF && $1 !~ /^[{#}]/ && $2 == "{" {print $1; exit}' "$DIR/Caddyfile")
while [ -z "$DOMAIN" ]; do
  info "The address you'll open it at, e.g. charts.yourname.com. Point its DNS A record at this server first."
  ask DOMAIN "Domain: "
done
DOMAIN=${DOMAIN#https://}; DOMAIN=${DOMAIN#http://}; DOMAIN=${DOMAIN%%/*}
EMAIL="${CHARTS_EMAIL:-}"

ip=$(curl -fsS --max-time 5 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]' || true)
resolved=$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1; exit}' || true)
if [ -n "$ip" ] && [ "$resolved" != "$ip" ]; then
  warn "$DOMAIN points to '${resolved:-nothing}', but this server is $ip."
  warn "HTTPS certificates are issued only once it points here. You can carry on and fix the DNS after."
fi

# ---- Docker --------------------------------------------------------------------------------------------
step "Docker"
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  info "Already installed: $(docker --version)"
else
  info "Installing from Docker's own package repository"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl >/dev/null
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  # Docker publishes for a new Ubuntu release a little after it ships: until then, its 24.04 (noble) packages
  codename=$VERSION_CODENAME
  curl -fsI "https://download.docker.com/linux/ubuntu/dists/$codename/Release" >/dev/null 2>&1 || codename=noble
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $codename stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
  systemctl enable --now docker >/dev/null 2>&1
  info "Installed: $(docker --version)"
fi

# ---- the image -----------------------------------------------------------------------------------------
step "Getting Tradesolo Charts"
resp=$(curl -fsS --max-time 30 -X POST -H "Authorization: Bearer $KEY" "$TRADESOLO_API/api/charts/registry-token" 2>/dev/null) \
  || die "tradesolo didn't accept that key (or couldn't be reached). Check it at tradesolo.io → Tradesolo Charts."
field() { printf '%s' "$resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['$1'])"; }
registry=$(field registry); image=$(field image); user=$(field username)
field password | docker login --username "$user" --password-stdin "$registry" >/dev/null 2>&1 || die "Couldn't sign in to the image registry"
docker pull -q "$image" >/dev/null || die "Couldn't download the image"
docker logout "$registry" >/dev/null 2>&1 || true   # the pull token is short-lived; don't keep it around
info "$(docker image inspect "$image" --format '{{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null || echo latest)"

# ---- files ---------------------------------------------------------------------------------------------
install -d -m 0700 "$DIR"
umask 077
printf '%s\n' "$KEY" > "$DIR/tradesolo.key"   # root-only: updates use it
printf 'CHARTS_IMAGE=%s\n' "$image" > "$DIR/.env"
cat > "$DIR/compose.yml" <<'YAML'
# Tradesolo Charts (written by the installer: re-run it rather than editing this)
name: tradesolo-charts
services:
  charts:
    image: ${CHARTS_IMAGE}
    container_name: tradesolo-charts
    restart: unless-stopped
    volumes: [charts-data:/data]
    networks: [internal]
  caddy:
    image: CADDY_IMAGE
    container_name: tradesolo-charts-caddy
    restart: unless-stopped
    ports: ["80:80", "443:443", "443:443/udp"]
    volumes: [./Caddyfile:/etc/caddy/Caddyfile:ro, caddy-data:/data, caddy-config:/config]
    networks: [internal]
    depends_on: [charts]
volumes: {charts-data: {}, caddy-data: {}, caddy-config: {}}
networks: {internal: {}}
YAML
sed -i "s|CADDY_IMAGE|$CADDY_IMAGE|" "$DIR/compose.yml"
{
  [ -n "$EMAIL" ] && printf '{\n\temail %s\n}\n\n' "$EMAIL"
  printf '%s {\n\tencode zstd gzip\n\treverse_proxy charts:8000\n}\n' "$DOMAIN"
} > "$DIR/Caddyfile"
umask 022
chmod 644 "$DIR/Caddyfile" "$DIR/compose.yml"
cd "$DIR"

# ---- start: the app first, private, until it has a password -----------------------------------------
step "Starting"
docker compose up -d --remove-orphans charts >/dev/null
for _ in $(seq 1 60); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' tradesolo-charts 2>/dev/null)" = "healthy" ] && break; sleep 2
done
[ "$(docker inspect -f '{{.State.Health.Status}}' tradesolo-charts 2>/dev/null)" = "healthy" ] || {
  docker logs --tail 30 tradesolo-charts >&2; die "The app didn't start"; }

has_password=$(docker exec tradesolo-charts /app/backend/.venv/bin/python -c \
  "import json,urllib.request; print(json.load(urllib.request.urlopen('http://127.0.0.1:8000/api/session'))['required'])")
if [ "$has_password" != "True" ]; then
  step "Your password"
  info "It signs you in on every device. At least 8 characters."
  PW="${CHARTS_PASSWORD:-}"
  while [ -z "$PW" ]; do
    ask a "Password: " secret; ask b "Again: " secret
    if [ "${#a}" -lt 8 ]; then warn "At least 8 characters"; elif [ "$a" != "$b" ]; then warn "Those don't match"; else PW=$a; fi
  done
  printf '%s\n' "$PW" | docker exec -i tradesolo-charts /app/admin set-password >/dev/null || die "Couldn't set the password"
  unset PW a b
  info "Set"
else
  info "Password already set (forgot it? docker exec -it tradesolo-charts /app/admin reset-password)"
fi

# only now is it reachable, behind HTTPS
docker compose up -d caddy >/dev/null
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow 80/tcp >/dev/null; ufw allow 443 >/dev/null; info "Opened ports 80 and 443 in the firewall"
fi

step "Done"
info "Open ${bold}https://$DOMAIN${reset} and sign in with your password."
info "Next it asks for your Massive key (market data), then you're charting."
[ -n "$existing" ] && info "Updated in place: your watchlist, drawings and settings are as they were."
info "${dim}Files: $DIR · logs: docker logs -f tradesolo-charts · help: docker exec tradesolo-charts /app/admin help${reset}"
