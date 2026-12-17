#!/usr/bin/env bash
set -Eeuo pipefail

PANEL_REPO="https://github.com/skyport-team/panel.git"
DAEMON_REPO="https://github.com/skyport-team/skyportd.git"
INSTALL_ROOT="/opt/skyport"
PANEL_PORT=5001
DAEMON_PORT=8002

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

prompt() {
  local message="$1" answer
  while true; do
    read -r -p "$message" answer
    if [[ -n "$answer" ]]; then
      printf '%s' "$answer"
      return
    fi
    printf 'A value is required.\n' >&2
  done
}

validate_hostname() {
  [[ "$1" =~ ^[A-Za-z0-9.-]+$ ]] || die "Enter a hostname or IPv4 address without a scheme or port."
}

clone_repository() {
  local repo="$1" destination="$2"
  [[ ! -e "$destination" ]] || die "$destination already exists; move it or choose a clean installation path."
  git clone --depth 1 "$repo" "$destination"
}

install_service_user() {
  if ! id skyport >/dev/null 2>&1; then
    useradd --system --user-group --create-home --home-dir "$INSTALL_ROOT" --shell /usr/sbin/nologin skyport
  fi
}

install_panel() {
  local scheme="$1" hostname="$2" session_secret="$3"
  local panel_dir="$INSTALL_ROOT/panel"
  clone_repository "$PANEL_REPO" "$panel_dir"

  [[ -f "$panel_dir/example_config.json" ]] || die "Panel example_config.json is missing."
  cp "$panel_dir/example_config.json" "$panel_dir/config.json"
  python3 - "$panel_dir/config.json" "$scheme" "$hostname" "$PANEL_PORT" "$session_secret" <<'PY'
import json
import sys

path, scheme, hostname, port, secret = sys.argv[1:]
with open(path, encoding="utf-8") as file:
    config = json.load(file)
config["baseUri"] = f"{scheme}://{hostname}"
config["domain"] = hostname
config["host"] = "127.0.0.1"
config["port"] = int(port)
config["session_secret"] = secret
with open(path, "w", encoding="utf-8") as file:
    json.dump(config, file, indent=2)
    file.write("\n")
PY

  chown -R skyport:skyport "$panel_dir"
  chmod 640 "$panel_dir/config.json"
  runuser -u skyport -- npm --prefix "$panel_dir" install --omit=dev

  cat > /etc/systemd/system/skyport-panel.service <<EOF
[Unit]
Description=Skyport Panel
After=network.target

[Service]
Type=simple
User=skyport
Group=skyport
WorkingDirectory=$panel_dir
ExecStart=$(command -v node) index.js
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

configure_panel_proxy() {
  local mode="$1" hostname="$2"
  local listen="listen 80;"
  if [[ "$mode" == "cloudflare" ]]; then
    listen="listen 127.0.0.1:8080;"
  fi

  cat > /etc/nginx/sites-available/skyport-panel <<EOF
server {
    $listen
    server_name $hostname;

    location / {
        proxy_pass http://127.0.0.1:$PANEL_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF

  ln -sfn /etc/nginx/sites-available/skyport-panel /etc/nginx/sites-enabled/skyport-panel
  nginx -t
  systemctl reload nginx
}

install_cloudflare_tunnel() {
  local tunnel_token="$1"
  if ! command -v cloudflared >/dev/null 2>&1; then
    local arch package_url package_file
    arch="$(dpkg --print-architecture)"
    case "$arch" in
      amd64) arch="amd64" ;;
      arm64) arch="arm64" ;;
      armhf) arch="arm" ;;
      *) die "Cloudflare Tunnel installation is not supported on architecture $arch." ;;
    esac
    package_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$arch.deb"
    package_file="$(mktemp)"
    curl --fail --location --silent --show-error "$package_url" -o "$package_file"
    apt-get install -y "$package_file"
    rm -f "$package_file"
  fi

  cloudflared service install "$tunnel_token"
  systemctl enable --now cloudflared
}

install_daemon() {
  local panel_url="$1"
  local daemon_dir="$INSTALL_ROOT/daemon"
  clone_repository "$DAEMON_REPO" "$daemon_dir"

  [[ -f "$daemon_dir/example_config.json" ]] || die "Daemon example_config.json is missing."
  cp "$daemon_dir/example_config.json" "$daemon_dir/config.json"
  python3 - "$daemon_dir/config.json" "$panel_url" "$DAEMON_PORT" "$2" <<'PY'
import json
import sys

path, panel_url, port, key = sys.argv[1:]
with open(path, encoding="utf-8") as file:
    config = json.load(file)
config["remote"] = panel_url
config["port"] = int(port)
config["key"] = key
with open(path, "w", encoding="utf-8") as file:
    json.dump(config, file, indent=2)
    file.write("\n")
PY

  chown -R skyport:skyport "$daemon_dir"
  chmod 640 "$daemon_dir/config.json"
  runuser -u skyport -- npm --prefix "$daemon_dir" install --omit=dev
  usermod -aG docker skyport

  cat > /etc/systemd/system/skyport-daemon.service <<EOF
[Unit]
Description=Skyport Daemon
After=network.target docker.service
Requires=docker.service

[Service]
Type=simple
User=skyport
Group=skyport
SupplementaryGroups=docker
WorkingDirectory=$daemon_dir
ExecStart=$(command -v node) index.js
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

[[ "$EUID" -eq 0 ]] || die "Run this installer as root, for example: sudo bash install.sh"
command -v apt-get >/dev/null 2>&1 || die "This installer currently supports Debian and Ubuntu."
command -v systemctl >/dev/null 2>&1 || die "systemd is required."
[[ "$(ps -p 1 -o comm= | tr -d ' ')" == "systemd" ]] || die "systemd must be running as PID 1."

printf '%s\n' "Skyport installer" "" \
  "1) Panel only" \
  "2) Daemon only" \
  "3) Panel and daemon"
component_choice="$(prompt 'Choose components [1-3]: ')"
[[ "$component_choice" =~ ^[1-3]$ ]] || die "Choose 1, 2, or 3."

install_panel_flag=false
install_daemon_flag=false
case "$component_choice" in
  1) install_panel_flag=true ;;
  2) install_daemon_flag=true ;;
  3) install_panel_flag=true; install_daemon_flag=true ;;
esac

mode=""
hostname=""
panel_url=""
tunnel_token=""
tunnel_connected=false
if [[ "$install_panel_flag" == true ]]; then
  printf '\nPanel access method:\n1) HTTP\n2) HTTPS (Let'\''s Encrypt)\n3) Cloudflare Tunnel\n'
  mode_choice="$(prompt 'Choose access method [1-3]: ')"
  case "$mode_choice" in
    1) mode="http"; scheme="http" ;;
    2) mode="https"; scheme="https" ;;
    3) mode="cloudflare"; scheme="https" ;;
    *) die "Choose 1, 2, or 3." ;;
  esac

  hostname="$(prompt 'Panel hostname or IPv4 address: ')"
  validate_hostname "$hostname"
  panel_url="$scheme://$hostname"
  if [[ "$mode" == "https" ]]; then
    email="$(prompt 'Email for Let'\''s Encrypt: ')"
    [[ "$email" == *@* ]] || die "Enter a valid email address."
  elif [[ "$mode" == "cloudflare" ]]; then
    while true; do
      read -r -p 'Do you already have a Cloudflare Tunnel connected to this server? [y/N] ' tunnel_answer
      case "${tunnel_answer,,}" in
        y|yes)
          tunnel_connected=true
          break
          ;;
        ""|n|no)
          break
          ;;
        *)
          printf 'Please answer yes or no.\n' >&2
          ;;
      esac
    done
    if [[ "$tunnel_connected" == false ]]; then
      printf '%s\n' "Create a Cloudflare Tunnel token and configure its public hostname to route to http://127.0.0.1:8080."
      read -r -s -p 'Cloudflare Tunnel token: ' tunnel_token
      printf '\n'
      [[ -n "$tunnel_token" ]] || die "A tunnel token is required."
    fi
  fi
elif [[ "$install_daemon_flag" == true ]]; then
  panel_url="$(prompt 'Panel URL, including http:// or https://: ')"
  [[ "$panel_url" =~ ^https?://[^/]+/?$ ]] || die "Enter a valid panel URL, such as https://panel.example.com."
  panel_url="${panel_url%/}"
fi

apt_packages=(ca-certificates curl git nodejs npm openssl python3 build-essential gpg)
if [[ "$install_panel_flag" == true ]]; then
  apt_packages+=(nginx)
fi
if [[ "$install_daemon_flag" == true ]]; then
  apt_packages+=(docker.io)
fi
if [[ "${mode:-}" == "https" ]]; then
  apt_packages+=(certbot python3-certbot-nginx)
fi

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y "${apt_packages[@]}"
node_major="$(node -p 'process.versions.node.split(".")[0]')"
if (( node_major < 18 )); then
  key_file="$(mktemp)"
  curl --fail --location --silent --show-error https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key -o "$key_file"
  install -d -m 0755 /etc/apt/keyrings
  gpg --dearmor --yes --output /etc/apt/keyrings/nodesource.gpg "$key_file"
  rm -f "$key_file"
  printf '%s\n' "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs
  node_major="$(node -p 'process.versions.node.split(".")[0]')"
  (( node_major >= 18 )) || die "Node.js 18 or newer could not be installed."
fi

if [[ "$install_daemon_flag" == true ]]; then
  systemctl enable --now docker
fi
install_service_user

if [[ "$install_panel_flag" == true ]]; then
  systemctl enable --now nginx
  session_secret="$(openssl rand -hex 32)"
  install_panel "$scheme" "$hostname" "$session_secret"
  configure_panel_proxy "$mode" "$hostname"

  if [[ "$mode" == "https" ]]; then
    certbot --nginx --non-interactive --agree-tos --redirect -m "$email" -d "$hostname"
  elif [[ "$mode" == "cloudflare" && "$tunnel_connected" == false ]]; then
    install_cloudflare_tunnel "$tunnel_token"
    unset tunnel_token
  fi
fi

if [[ "$install_daemon_flag" == true ]]; then
  daemon_key="$(openssl rand -hex 32)"
  install_daemon "$panel_url" "$daemon_key"
fi

systemctl daemon-reload

if [[ "$install_panel_flag" == true ]]; then
  systemctl enable --now skyport-panel
fi
if [[ "$install_daemon_flag" == true ]]; then
  systemctl enable --now skyport-daemon
fi

printf '\nInstallation complete.\n'
if [[ "$install_panel_flag" == true ]]; then
  printf 'Panel: %s\n' "$panel_url"
  if [[ "$mode" == "http" ]]; then
    printf '%s\n' "Warning: HTTP is unencrypted. Prefer HTTPS or Cloudflare Tunnel for public access."
  elif [[ "$mode" == "https" ]]; then
    printf '%s\n' "Ensure inbound ports 80 and 443 are reachable for Nginx and certificate renewal."
  elif [[ "$tunnel_connected" == true ]]; then
    printf '%s\n' "Using your existing Cloudflare Tunnel; route its public hostname to http://127.0.0.1:8080."
  else
    printf '%s\n' "Configure the Cloudflare Tunnel's public hostname to route to http://127.0.0.1:8080."
  fi
fi
if [[ "$install_daemon_flag" == true ]]; then
  printf '%s\n' "Daemon: port $DAEMON_PORT (add/configure the node in the Panel admin UI)."
  printf '%s\n' "The daemon requires Docker access; membership in the docker group is effectively root access."
fi
