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
#   TRADESOLO_KEY, CHARTS_DOMAIN, CHARTS_PASSWORD, CHARTS_EMAIL (optional, for certificate notices),
#   CHARTS_SKIP_DNS_WAIT=1 (carry on without waiting for the domain's DNS record to show up).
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
  if [ -n "$secret" ]; then hidden=1; read -r -s -p "    $prompt" v < /dev/tty; hidden=""; echo > /dev/tty; else read -r -p "    $prompt" v < /dev/tty; fi
  printf -v "$var" '%s' "$v"; }

# Cancelling is safe at any point: every question comes before anything changes, the app is never reachable
# from outside until it has a password, and running the installer again picks up where it stopped.
# a hidden prompt cancelled half-way leaves echo off: turn it back on, only then (under sudo the script isn't
# the terminal's foreground job, so changing the terminal at other times would stop it with SIGTTOU), and
# ignoring SIGTTOU so it can't hang
hidden=""
restore_tty() { [ -n "$hidden" ] || return 0; hidden=""; ( trap '' TTOU; stty echo < /dev/tty ) 2>/dev/null || true; }
cancelled() {
  restore_tty
  printf '\n\n%s    Cancelled.%s Nothing is reachable from outside until the install finishes with a password set.\n' "$yellow" "$reset" >&2
  printf '    Run the same command again to carry on where it left off.\n' >&2
  exit 130
}
trap cancelled INT TERM
trap restore_tty EXIT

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
ip=$(curl -fsS --max-time 5 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]' || true)
info "$PRETTY_NAME · $cpus CPUs · $(awk -v m="$mem" 'BEGIN {printf "%.1f", m/1024}') GB RAM · ${disk} GB free · IP ${ip:-unknown}"

existing=""
[ -f "$DIR/compose.yml" ] && existing=1 && info "Found an earlier install in $DIR: it'll be finished or updated, its data kept"

# ---- answers: all of them before anything changes -----------------------------------------------------
step "Your details"

# the tradesolo key, checked right away (it's swapped for the registry login later)
resp_file=$(mktemp); trap 'rm -f "$resp_file"; restore_tty' EXIT
KEY="${TRADESOLO_KEY:-}"; key_from=env
[ -z "$KEY" ] && [ -f "$DIR/tradesolo.key" ] && KEY=$(cat "$DIR/tradesolo.key") && key_from=saved
while :; do
  if [ -z "$KEY" ]; then key_from=typed; ask KEY "tradesolo key (from tradesolo.io → Tradesolo Charts): " secret; continue; fi
  code=$(curl -s -o "$resp_file" -w '%{http_code}' --max-time 30 -X POST -H "Authorization: Bearer $KEY" \
    "$TRADESOLO_API/api/charts/registry-token" || true)
  case "$code" in
    200)
      info "Key accepted"
      install -d -m 0700 "$DIR" && (umask 077; printf '%s\n' "$KEY" > "$DIR/tradesolo.key")   # kept: a re-run won't ask again
      break ;;
    401|403)
      [ "$key_from" = env ] && die "tradesolo didn't accept TRADESOLO_KEY. Check it at tradesolo.io → Tradesolo Charts."
      [ "$key_from" = saved ] && warn "The key saved from last time no longer works: paste a new one" || warn "tradesolo didn't accept that key: check it and paste it again"
      KEY="" ;;
    *) die "Couldn't reach tradesolo to check the key (HTTP ${code:-none}). Check this server's internet connection and run the installer again." ;;
  esac
done

# the domain, with the DNS record it needs
DOMAIN="${CHARTS_DOMAIN:-}"; domain_from=env
[ -z "$DOMAIN" ] && [ -f "$DIR/domain" ] && DOMAIN=$(cat "$DIR/domain") && domain_from=saved
[ -z "$DOMAIN" ] && [ -f "$DIR/Caddyfile" ] && DOMAIN=$(awk 'NF && $1 !~ /^[{#}]/ && $2 == "{" {print $1; exit}' "$DIR/Caddyfile") && domain_from=saved
[ "$domain_from" = saved ] && info "Domain: $DOMAIN (from last time)"
if [ -z "$DOMAIN" ]; then
  domain_from=typed
  info "Pick the address you'll open it at, e.g. ${bold}charts.yourname.com${reset}."
  target=${ip:-"the public IPv4 address of this server"}
  info "At your domain's DNS provider, add an ${bold}A record${reset} for it pointing to ${bold}${target}${reset}."
fi
while :; do
  while [ -z "$DOMAIN" ]; do ask DOMAIN "Domain: "; done
  DOMAIN=${DOMAIN#https://}; DOMAIN=${DOMAIN#http://}; DOMAIN=${DOMAIN%%/*}; DOMAIN=$(printf '%s' "$DOMAIN" | tr 'A-Z' 'a-z' | tr -d '[:space:]')
  domain_re='^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'
  [[ "$DOMAIN" =~ $domain_re ]] && break
  [ "$domain_from" = env ] && die "CHARTS_DOMAIN isn't a domain: '$DOMAIN'"
  warn "'$DOMAIN' doesn't look like a domain (e.g. charts.yourname.com)"; DOMAIN=""
done
# where the domain points, as the rest of the internet sees it: a public resolver (Cloudflare, over HTTPS),
# since this server's own resolver can cache "no such record" for a while, and the certificate authority
# looks it up publicly too. Falls back to the local resolver.
resolve() {
  local doh
  doh=$(curl -fsS --max-time 5 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=$DOMAIN&type=A" 2>/dev/null \
    | python3 -c "import json,sys; print(' '.join(a['data'] for a in json.load(sys.stdin).get('Answer', []) if a.get('type') == 1))" 2>/dev/null || true)
  [ -n "$doh" ] && { printf '%s' "$doh"; return; }
  getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd' ' - || true
}
points_here() { [ -n "$ip" ] && [[ " $1 " == *" $ip "* ]]; }
resolved=$(resolve)
if [ -z "$ip" ]; then
  warn "Couldn't find this server's public IP, so the DNS record isn't checked: make sure $DOMAIN points here"
elif points_here "$resolved"; then
  info "$DOMAIN points to this server ($ip)"
elif [ -n "${CHARTS_SKIP_DNS_WAIT:-}" ]; then
  warn "$DOMAIN points to ${resolved:-nothing}, not this server ($ip): HTTPS starts working once it does"
else
  printf '\n'
  info "${bold}Waiting for $DOMAIN to point to $ip${reset}"
  info "Make sure the A record is saved at your DNS provider: $DOMAIN → $ip"
  info "New records usually show up within a few minutes, but it can take an hour or more. Nothing's wrong if it's slow."
  info "Leave this running: it carries on by itself the moment the record is in."
  info "${dim}(Ctrl-C is safe: your answers are saved, and running the installer again picks up here.)${reset}"
  waited=0
  until points_here "$resolved"; do
    printf '\r    %s… still waiting (%dm %02ds) · %s currently points to %s%s\e[K' "$dim" $((waited / 60)) $((waited % 60)) "$DOMAIN" "${resolved:-nothing}" "$reset"
    sleep 10; waited=$((waited + 10))
    resolved=$(resolve)
  done
  printf '\r\e[K'
  info "${green}✓${reset} $DOMAIN now points to this server ($ip) after $((waited / 60))m $((waited % 60))s"
fi
printf '%s\n' "$DOMAIN" > "$DIR/domain"   # kept: a re-run won't ask again
EMAIL="${CHARTS_EMAIL:-}"

# the password: asked now unless this server's app already has one
running_password() {
  docker exec tradesolo-charts /app/backend/.venv/bin/python -c \
    "import json,urllib.request; print(json.load(urllib.request.urlopen('http://127.0.0.1:8000/api/session'))['required'])" 2>/dev/null || true
}
PW="${CHARTS_PASSWORD:-}"
ask_password() {
  info "Your password signs you in on every device. At least 8 characters."
  while [ -z "$PW" ]; do
    ask a "Password: " secret; ask b "Again: " secret
    if [ "${#a}" -lt 8 ]; then warn "At least 8 characters"; elif [ "$a" != "$b" ]; then warn "Those don't match"; else PW=$a; fi
  done
  unset a b
}
if [ -z "$PW" ]; then
  if command -v docker >/dev/null 2>&1 && [ "$(running_password)" = "True" ]; then
    info "Password: already set (forgot it? docker exec -it tradesolo-charts /app/admin reset-password)"
  else
    ask_password
  fi
fi

# ---- Docker --------------------------------------------------------------------------------------------
step "Docker"
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  info "Already installed: $(docker --version)"
else
  info "Installing from Docker's own package repository"
  export DEBIAN_FRONTEND=noninteractive
  dpkg --configure -a >/dev/null 2>&1 || true   # finish anything a cancelled earlier run left half-installed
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
field() { python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$resp_file" "$1"; }
registry=$(field registry); image=$(field image); user=$(field username)
field password | docker login --username "$user" --password-stdin "$registry" >/dev/null 2>&1 || die "Couldn't sign in to the image registry"
docker pull -q "$image" >/dev/null || die "Couldn't download the image (check the connection and run the installer again)"
docker logout "$registry" >/dev/null 2>&1 || true   # the pull token is short-lived; don't keep it around
rm -f "$resp_file"
info "Version $(docker image inspect "$image" --format '{{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null || echo latest)"

# ---- files ---------------------------------------------------------------------------------------------
install -d -m 0700 "$DIR"
umask 077
printf '%s\n' "$KEY" > "$DIR/tradesolo.key"   # root-only: updates use it (saved again in case it changed)
# root-only, read by compose: the image, and the key the app checks for updates with
keep=$(grep -E '^(IBKR_GATEWAY_IMAGE|IBKR_FEED_IMAGE|COMPOSE_PROFILES)=' "$DIR/.env" 2>/dev/null || true)   # the plugin, if installed
{ printf 'CHARTS_IMAGE=%s\nTRADESOLO_KEY=%s\nTRADESOLO_API=%s\n' "$image" "$KEY" "$TRADESOLO_API"; [ -n "$keep" ] && printf '%s\n' "$keep"; } > "$DIR/.env"
cat > "$DIR/compose.yml" <<'YAML'
# Tradesolo Charts (written by the installer: re-run it rather than editing this)
name: tradesolo-charts
services:
  charts:
    image: ${CHARTS_IMAGE}
    container_name: tradesolo-charts
    restart: unless-stopped
    environment: [TRADESOLO_KEY, TRADESOLO_API]
    # the app asks for updates here (the host's updater does them: the app has no access to Docker)
    volumes: [charts-data:/data, ./control:/control, ./plugins:/plugins]
    networks: [internal]
  # The IBKR plugin (Settings → Data installs it: the host updater turns the "ibkr" profile on). Its login
  # and switches come from plugins/ibkr/ibkr.json, which the app writes and only these can read.
  ibkr-gateway:
    image: ${IBKR_GATEWAY_IMAGE:-tradesolo/ibkr-gateway:none}
    container_name: tradesolo-charts-ibkr-gateway
    profiles: [ibkr]
    restart: unless-stopped
    group_add: ["10001"]
    environment: {TZ: America/New_York}
    volumes: [ibkr-gateway-settings:/home/ibgw/Jts, ./plugins/ibkr:/config:ro]
    networks: [internal]
    stop_grace_period: 30s
    logging: {driver: json-file, options: {max-size: "20m", max-file: "5"}}
  ibkr-feed:
    image: ${IBKR_FEED_IMAGE:-tradesolo/ibkr-feed:none}
    container_name: tradesolo-charts-ibkr-feed
    profiles: [ibkr]
    restart: unless-stopped
    group_add: ["10001"]
    depends_on: [ibkr-gateway]
    environment: {FEED_IB_HOST: ibkr-gateway, FEED_IB_PORT: "4003", FEED_IBC_COMMAND_HOST: ibkr-gateway, FEED_IBC_COMMAND_PORT: "7463"}
    volumes: [ibkr-feed-data:/data, ./plugins/ibkr:/config:ro]
    networks: [internal]
    logging: {driver: json-file, options: {max-size: "20m", max-file: "5"}}
  caddy:
    image: CADDY_IMAGE
    container_name: tradesolo-charts-caddy
    restart: unless-stopped
    ports: ["80:80", "443:443", "443:443/udp"]
    volumes: [./Caddyfile:/etc/caddy/Caddyfile:ro, caddy-data:/data, caddy-config:/config]
    networks: [internal]
    depends_on: [charts]
volumes: {charts-data: {}, caddy-data: {}, caddy-config: {}, ibkr-gateway-settings: {}, ibkr-feed-data: {}}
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

# ---- one-click updates: the app asks (a file in control/), the host does it ------------------------------
# The app's container has no access to Docker. It writes control/update-request; systemd sees it and runs
# update.sh as root, which pulls the newest release with a fresh token, recreates the app (back to the old
# image if the new one doesn't come up healthy) and reports progress in control/status.json.
install -d -m 0755 -o 10001 -g 10001 "$DIR/control"   # the app's user in the image
rm -f "$DIR/control/update-request" "$DIR/control/request"
# plugins/ibkr: the app writes the plugin's config here; setgid, so its files keep group 10001, which the
# plugin's containers join (group_add) to read them; no one else can
install -d -m 0755 "$DIR/plugins"
install -d -m 2750 -o 10001 -g 10001 "$DIR/plugins/ibkr"
[ -f "$DIR/control/status.json" ] || printf '{"state": "idle"}\n' > "$DIR/control/status.json"
ibkr_on=false; grep -q '^COMPOSE_PROFILES=.*ibkr' "$DIR/.env" && ibkr_on=true
printf '{"ibkr": {"installed": %s}}\n' "$ibkr_on" > "$DIR/control/plugins.json"
chmod 644 "$DIR/control/status.json" "$DIR/control/plugins.json"
cat > "$DIR/update.sh" <<'UPDATER'
#!/usr/bin/env bash
# Tradesolo Charts updater (written by the installer: re-run it rather than editing this). systemd runs it
# when the app asks; it can also be run by hand (update.sh [update|install-ibkr|uninstall-ibkr]). The app
# asks with control/update-request (contents never read) or control/request, whose first word must be one
# of those three: all the app can ask for is updating, or installing / removing the IBKR plugin.
set -uo pipefail
DIR=/opt/tradesolo-charts
C=$DIR/control
API=$(sed -n 's/^TRADESOLO_API=//p' "$DIR/.env"); API=${API:-https://v2-api.tradesolo.io}

# progress for the app; written to a fresh file and renamed into place (control/ belongs to the app's user,
# so never write through a name it could have planted)
status() {
  local tmp; tmp=$(mktemp "$C/.status.XXXXXX") || return
  python3 -c 'import json,sys,time; print(json.dumps({"state": sys.argv[1], "message": sys.argv[2], "at": time.time()}))' "$1" "${2:-}" > "$tmp"
  chmod 644 "$tmp"; mv -f "$tmp" "$C/status.json"
}
fail() { status failed "$1"; echo "update failed: $1" >&2; exit 1; }
healthy() {
  for _ in $(seq 1 90); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' tradesolo-charts 2>/dev/null)" = "healthy" ] && return 0; sleep 2
  done
  return 1
}

# what's asked: an argument, else the app's request (one allowed word), else an update
action=${1:-}
if [ -z "$action" ]; then
  if [ -f "$C/request" ]; then action=$(head -c 32 "$C/request" | tr -dc 'a-z-'); else action=update; fi
fi
case "$action" in update|install-ibkr|uninstall-ibkr) ;; *) rm -f "$C/request"; status failed "Unknown request"; exit 1 ;; esac
cd "$DIR" || fail "The install folder is missing"
envset() {   # NAME VALUE (empty VALUE removes it) in .env
  local tmp; tmp=$(mktemp "$DIR/.env.XXXXXX"); grep -v "^$1=" "$DIR/.env" > "$tmp" || true
  [ -n "${2:-}" ] && printf '%s=%s\n' "$1" "$2" >> "$tmp"
  chmod 600 "$tmp"; mv -f "$tmp" "$DIR/.env"
}
plugins() {  # what's installed, for the app
  local tmp; tmp=$(mktemp "$C/.plugins.XXXXXX") || return
  local on=false; grep -q '^COMPOSE_PROFILES=.*ibkr' "$DIR/.env" && on=true
  printf '{"ibkr": {"installed": %s}}\n' "$on" > "$tmp"; chmod 644 "$tmp"; mv -f "$tmp" "$C/plugins.json"
}

if [ "$action" = uninstall-ibkr ]; then
  status working "Removing the IBKR plugin"
  rm -f "$C/request" "$C/update-request"
  docker compose --profile ibkr rm -sf ibkr-gateway ibkr-feed >/dev/null 2>&1 || true
  docker volume rm -f tradesolo-charts_ibkr-gateway-settings tradesolo-charts_ibkr-feed-data >/dev/null 2>&1 || true
  rm -f "$DIR/plugins/ibkr/ibkr.json"   # its login goes with it
  for v in IBKR_GATEWAY_IMAGE IBKR_FEED_IMAGE; do
    img=$(sed -n "s/^$v=//p" "$DIR/.env"); [ -n "$img" ] && docker rmi "$img" >/dev/null 2>&1 || true; envset "$v" ""
  done
  envset COMPOSE_PROFILES ""
  plugins; status done "The IBKR plugin is removed"; exit 0
fi

status pulling "$([ "$action" = install-ibkr ] && echo "Downloading the IBKR plugin" || echo "Downloading the newest version")"
rm -f "$C/update-request" "$C/request"   # after the status, so the app never sees an earlier run's result in between
resp=$(mktemp); trap 'rm -f "$resp"' EXIT
code=$(curl -s -o "$resp" -w '%{http_code}' --max-time 30 -X POST \
  -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$DIR/tradesolo.key")") "$API/api/charts/registry-token" || true)
case "$code" in
  200) ;;
  401|403) fail "tradesolo didn't accept this server's key. Get a new one at tradesolo.io and re-run the installer." ;;
  *) fail "Couldn't reach tradesolo (HTTP ${code:-none}). Try again in a minute." ;;
esac
field() { python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$resp" "$1"; }
registry=$(field registry); image=$(sed -n 's/^CHARTS_IMAGE=//p' "$DIR/.env")
field password | docker login --username "$(field username)" --password-stdin "$registry" >/dev/null 2>&1 || fail "Couldn't sign in to the image registry"

if [ "$action" = install-ibkr ]; then
  gw="$registry/tradesolo/ibkr-gateway:latest"; feed="$registry/tradesolo/ibkr-feed:latest"
  docker pull -q "$gw" >/dev/null 2>&1 && docker pull -q "$feed" >/dev/null 2>&1; pulled=$?
  docker logout "$registry" >/dev/null 2>&1 || true
  [ "$pulled" -eq 0 ] || fail "Couldn't download the IBKR plugin. Try again in a minute."
  install -d -m 2750 -o 10001 -g 10001 "$DIR/plugins/ibkr"
  envset IBKR_GATEWAY_IMAGE "$gw"; envset IBKR_FEED_IMAGE "$feed"; envset COMPOSE_PROFILES ibkr
  status restarting "Starting the IBKR plugin"
  docker compose up -d ibkr-gateway ibkr-feed >/dev/null 2>&1 || fail "Couldn't start the IBKR plugin. Logs: docker logs tradesolo-charts-ibkr-feed"
  plugins; status done "The IBKR plugin is installed"; exit 0
fi

docker pull -q "$image" >/dev/null 2>&1; pulled=$?
# the plugin's images too, when it's installed (the same registry token reads them)
plugin_images=$(sed -n 's/^IBKR_\(GATEWAY\|FEED\)_IMAGE=//p' "$DIR/.env")
for img in $plugin_images; do docker pull -q "$img" >/dev/null 2>&1 || pulled=1; done
docker logout "$registry" >/dev/null 2>&1 || true
[ "$pulled" -eq 0 ] || fail "Couldn't download the new version. Try again in a minute."
# the plugin restarts only if its images changed (compose leaves unchanged containers alone)
[ -n "$plugin_images" ] && { docker compose up -d ibkr-gateway ibkr-feed >/dev/null 2>&1 || true; }

old=$(docker inspect -f '{{.Image}}' tradesolo-charts 2>/dev/null || true)
new=$(docker image inspect -f '{{.Id}}' "$image")
if [ "$old" = "$new" ]; then status done "Already up to date"; exit 0; fi

status restarting "Restarting on the new version"
docker compose up -d charts >/dev/null 2>&1 || fail "Couldn't start the new version"
if ! healthy; then
  # back to the version that worked
  if [ -n "$old" ] && docker tag "$old" "$image" && docker compose up -d charts >/dev/null 2>&1 && healthy; then
    fail "The new version didn't start, so it's back on the previous one. Logs: docker logs tradesolo-charts"
  fi
  fail "The new version didn't start, and going back didn't work either: re-run the installer. Logs: docker logs tradesolo-charts"
fi
docker image prune -f >/dev/null 2>&1 || true
plugins
status done "Updated to $(docker image inspect "$image" --format '{{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null)"
UPDATER
chmod 700 "$DIR/update.sh"
cat > /etc/systemd/system/tradesolo-charts-update.path <<UNIT
[Unit]
Description=Tradesolo Charts: watch for update requests from the app

[Path]
PathExists=$DIR/control/update-request
PathExists=$DIR/control/request
Unit=tradesolo-charts-update.service

[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/tradesolo-charts-update.service <<UNIT
[Unit]
Description=Tradesolo Charts: update, or install / remove the IBKR plugin
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=$DIR/update.sh
TimeoutStartSec=900
UNIT
systemctl daemon-reload
systemctl enable --now tradesolo-charts-update.path >/dev/null 2>&1 || warn "Couldn't turn on one-click updates (re-running the installer still updates)"

# ---- start: the app first, private, until it has a password -----------------------------------------
step "Starting"
docker compose up -d --remove-orphans charts >/dev/null
for _ in $(seq 1 60); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' tradesolo-charts 2>/dev/null)" = "healthy" ] && break; sleep 2
done
[ "$(docker inspect -f '{{.State.Health.Status}}' tradesolo-charts 2>/dev/null)" = "healthy" ] || {
  docker logs --tail 30 tradesolo-charts >&2; die "The app didn't start"; }

if [ "$(running_password)" != "True" ]; then
  step "Setting your password"
  [ -z "$PW" ] && ask_password   # thought it was set, but it isn't (e.g. a reset in between)
  printf '%s\n' "$PW" | docker exec -i tradesolo-charts /app/admin set-password >/dev/null || die "Couldn't set the password"
  info "Set"
fi
unset PW

# only now is it reachable, behind HTTPS
docker compose up -d caddy >/dev/null
# the IBKR plugin, if it's installed (Settings → Data)
if grep -q '^COMPOSE_PROFILES=.*ibkr' "$DIR/.env"; then
  docker compose up -d ibkr-gateway ibkr-feed >/dev/null 2>&1 && info "IBKR plugin running" || warn "The IBKR plugin didn't start: docker logs tradesolo-charts-ibkr-feed"
fi
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow 80/tcp >/dev/null; ufw allow 443 >/dev/null; info "Opened ports 80 and 443 in the firewall"
fi

step "Done"
info "Open ${bold}https://$DOMAIN${reset} and sign in with your password."
info "Next it asks for your Massive key (market data), then you're charting."
[ -n "$existing" ] && info "Updated in place: your watchlist, drawings and settings are as they were."
info "${dim}Files: $DIR · logs: docker logs -f tradesolo-charts · help: docker exec tradesolo-charts /app/admin help${reset}"
