#!/usr/bin/env bash
set -Eeuo pipefail

PANEL_REPO="https://github.com/leapofaithfailed/panel.git"
DAEMON_REPO="https://github.com/skyport-team/skyportd.git"
INSTALL_ROOT="/opt/skyport"
PANEL_PORT=5001
DAEMON_PORT=8002
CURRENT_STEP="starting installer"

die() {
  printf '\nERROR: %s\nFailed during: %s\n' "$*" "$CURRENT_STEP" >&2
  exit 1
}

on_error() {
  local exit_code="$1" line="$2"
  trap - ERR
  printf '\nERROR: command failed during "%s" at line %s (exit %s).\n' \
    "$CURRENT_STEP" "$line" "$exit_code" >&2
  exit "$exit_code"
}
trap 'on_error "$?" "$LINENO"' ERR

step() {
  CURRENT_STEP="$1"
  printf '\n==> %s\n' "$CURRENT_STEP"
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
    install -d -m 0755 /var/lib/skyport-installer
    touch /var/lib/skyport-installer/created-user
    chmod 600 /var/lib/skyport-installer/created-user
  fi
}

install_panel() {
  local scheme="$1" hostname="$2" session_secret="$3"
  local panel_dir="$INSTALL_ROOT/panel"
  step "Cloning the Skyport Panel repository"
  clone_repository "$PANEL_REPO" "$panel_dir"

  step "Configuring the Panel"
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

  step "Installing Panel dependencies"
  chown -R skyport:skyport "$panel_dir"
  chmod 640 "$panel_dir/config.json"
  runuser -u skyport -- npm --prefix "$panel_dir" install --omit=dev

  step "Creating the Panel systemd service"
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

  step "Configuring the Nginx reverse proxy"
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
  step "Installing and connecting Cloudflare Tunnel"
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
  step "Cloning the Skyport Daemon repository"
  clone_repository "$DAEMON_REPO" "$daemon_dir"

  step "Configuring the Daemon"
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

  step "Installing Daemon dependencies"
  chown -R skyport:skyport "$daemon_dir"
  chmod 640 "$daemon_dir/config.json"
  runuser -u skyport -- npm --prefix "$daemon_dir" install --omit=dev
  usermod -aG docker skyport

  step "Creating the Daemon systemd service"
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

setup_admin_user() {
  local panel_dir="$INSTALL_ROOT/panel"
  local admin_username admin_email admin_password password_confirmation

  step "Seeding the initial image catalogue"
  runuser -u skyport -- npm --prefix "$panel_dir" run seed
  (
    cd "$panel_dir"
    runuser -u skyport -- node -e '
      const { db } = require("./handlers/db.js");
      db.get("images").then((images) => {
        if (!Array.isArray(images) || images.length === 0) {
          console.error("The image catalogue is empty.");
          process.exitCode = 1;
        }
      }).catch((error) => {
        console.error("Could not verify the image catalogue:", error.message);
        process.exitCode = 1;
      });
    '
  ) || die "Image catalogue setup failed."

  step "Setting up the initial Panel administrator"
  admin_username="$(prompt 'Admin username: ')"
  admin_email="$(prompt 'Admin email: ')"
  [[ "$admin_email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] ||
    die "Enter a valid email address."
  read -r -s -p 'Admin password: ' admin_password
  printf '\n'
  [[ -n "$admin_password" ]] || die "Admin password cannot be empty."
  read -r -s -p 'Confirm admin password: ' password_confirmation
  printf '\n'
  [[ "$admin_password" == "$password_confirmation" ]] || die "Admin passwords do not match."
  unset password_confirmation

  (
    cd "$panel_dir"
    printf '%s\n' "$admin_username" "$admin_email" "$admin_password" |
      runuser -u skyport -- node exec/createUser.js
  )
  unset admin_password

  (
    cd "$panel_dir"
    runuser -u skyport -- node -e '
      const { db } = require("./handlers/db.js");
      const [username, email] = process.argv.slice(1);
      db.get("users").then((users) => {
        const found = Array.isArray(users) && users.some(
          (user) => user.username === username && user.email === email && user.admin
        );
        if (!found) {
          console.error("The administrator account could not be verified.");
          process.exitCode = 1;
        }
      }).catch((error) => {
        console.error("Could not verify the administrator account:", error.message);
        process.exitCode = 1;
      });
    ' "$admin_username" "$admin_email"
  ) || die "Administrator account creation failed."
  printf 'Administrator account "%s" created and verified.\n' "$admin_username"
}

verify_panel_running() {
  local http_code=""

  step "Checking whether the Panel is running"
  for ((attempt = 1; attempt <= 30; attempt++)); do
    if systemctl is-active --quiet skyport-panel &&
      http_code="$(curl --silent --max-time 2 --output /dev/null \
        --write-out '%{http_code}' "http://127.0.0.1:$PANEL_PORT/")" &&
      [[ "$http_code" =~ ^[23][0-9][0-9]$ ]]; then
      printf 'Panel status: RUNNING (HTTP %s)\n' "$http_code"
      return
    fi
    printf '.'
    sleep 1
  done

  printf '\nPanel status: NOT RUNNING or not responding on port %s.\n' "$PANEL_PORT" >&2
  systemctl status --no-pager --full skyport-panel ||
    printf 'Could not retrieve the Panel service status.\n' >&2
  die "Panel health check failed."
}

verify_daemon_running() {
  step "Checking whether the Daemon is running"
  if systemctl is-active --quiet skyport-daemon; then
    printf 'Daemon status: RUNNING\n'
    return
  fi

  printf 'Daemon status: NOT RUNNING.\n' >&2
  systemctl status --no-pager --full skyport-daemon ||
    printf 'Could not retrieve the Daemon service status.\n' >&2
  die "Daemon health check failed."
}

report_unit_status() {
  local label="$1" unit="$2" state
  if [[ ! -f "/etc/systemd/system/$unit" ]]; then
    printf '%s: NOT INSTALLED\n' "$label"
    return
  fi

  if state="$(systemctl is-active "$unit" 2>/dev/null)"; then
    printf '%s: %s\n' "$label" "${state^^}"
  else
    printf '%s: %s\n' "$label" "${state:-INACTIVE}"
  fi
}

show_status() {
  step "Checking Skyport service status"
  report_unit_status "Panel" "skyport-panel.service"
  if systemctl is-active --quiet skyport-panel; then
    local http_code
    if command -v curl >/dev/null 2>&1 &&
      http_code="$(curl --silent --max-time 5 --output /dev/null \
        --write-out '%{http_code}' "http://127.0.0.1:$PANEL_PORT/")" &&
      [[ "$http_code" =~ ^[23][0-9][0-9]$ ]]; then
      printf 'Panel HTTP check: RESPONDING (HTTP %s)\n' "$http_code"
    else
      printf 'Panel HTTP check: NOT RESPONDING on port %s\n' "$PANEL_PORT"
    fi
  fi
  report_unit_status "Daemon" "skyport-daemon.service"
}

update_component() {
  local component="$1" directory="$2" unit="$3" repository="$4"
  [[ -d "$directory/.git" ]] || die "$component installation or Git repository was not found at $directory."

  step "Pulling $component updates from its configured GitHub repository"
  git -C "$directory" remote set-url origin "$repository"
  git -C "$directory" pull --ff-only

  step "Installing $component dependencies"
  runuser -u skyport -- npm --prefix "$directory" install --omit=dev

  step "Restarting the $component service"
  systemctl restart "$unit"
}

update_installed_components() {
  local panel_installed=false daemon_installed=false
  [[ -d "$INSTALL_ROOT/panel" ]] && panel_installed=true
  [[ -d "$INSTALL_ROOT/daemon" ]] && daemon_installed=true
  [[ "$panel_installed" == true || "$daemon_installed" == true ]] ||
    die "No Skyport Panel or Daemon installation was found under $INSTALL_ROOT."

  if [[ "$panel_installed" == true ]]; then
    update_component "Panel" "$INSTALL_ROOT/panel" "skyport-panel.service" "$PANEL_REPO"
    verify_panel_running
  fi
  if [[ "$daemon_installed" == true ]]; then
    update_component "Daemon" "$INSTALL_ROOT/daemon" "skyport-daemon.service" "$DAEMON_REPO"
    verify_daemon_running
  fi
  printf '\nAll installed Skyport components are updated.\n'
}

remove_service() {
  local unit="$1"
  if systemctl is-active --quiet "$unit"; then
    step "Stopping $unit"
    systemctl stop "$unit"
  fi
  if systemctl is-enabled --quiet "$unit"; then
    systemctl disable "$unit"
  fi
  rm -f -- "/etc/systemd/system/$unit"
}

remove_skyport_containers() {
  local volume_root="$INSTALL_ROOT/daemon/volumes"
  [[ -d "$INSTALL_ROOT/daemon" ]] || return 0
  command -v docker >/dev/null 2>&1 ||
    die "Docker is unavailable; Skyport server data was left intact."
  docker info >/dev/null 2>&1 ||
    die "Docker is not running; Skyport server data was left intact."

  step "Removing only Docker containers using Skyport's daemon volume directory"
  python3 - "$volume_root" <<'PY'
import json
import os
import subprocess
import sys

root = os.path.realpath(sys.argv[1])
container_ids = subprocess.run(
    ["docker", "ps", "-aq"], check=True, capture_output=True, text=True
).stdout.splitlines()
removed = 0

for container_id in container_ids:
    result = subprocess.run(
        ["docker", "inspect", container_id],
        check=True,
        capture_output=True,
        text=True,
    )
    info = json.loads(result.stdout)[0]
    mounts = info.get("Mounts", [])
    uses_skyport_data = False
    for mount in mounts:
        if mount.get("Type") != "bind" or not mount.get("Source"):
            continue
        source = os.path.realpath(mount["Source"])
        if os.path.commonpath((root, source)) == root:
            uses_skyport_data = True
            break
    if uses_skyport_data:
        print(f"Removing Skyport container {info.get('Name', container_id)}", flush=True)
        subprocess.run(["docker", "rm", "--force", container_id], check=True)
        removed += 1

if removed == 0:
    print("No Skyport-managed Docker containers were found.")
PY
}

uninstall_skyport() {
  printf '\nThis removes the Panel and Daemon files, configurations, databases, systemd services, and the Skyport Nginx site.\n'
  printf 'It also removes Skyport-managed containers and server files. Docker images, Docker itself, Cloudflare Tunnel, TLS certificates, and system packages are preserved.\n'
  printf 'This cannot be undone. Type UNINSTALL to confirm: '
  local confirmation
  read -r confirmation
  [[ "$confirmation" == "UNINSTALL" ]] || {
    printf 'Uninstall cancelled.\n'
    return
  }

  if [[ -d "$INSTALL_ROOT/daemon" ]]; then
    command -v docker >/dev/null 2>&1 ||
      die "Docker is unavailable; Skyport server data was left intact."
    docker info >/dev/null 2>&1 ||
      die "Docker is not running; Skyport server data was left intact."
  fi

  remove_service "skyport-panel.service"
  remove_service "skyport-daemon.service"
  remove_skyport_containers

  step "Removing Skyport application files and server data"
  rm -rf -- "$INSTALL_ROOT/panel" "$INSTALL_ROOT/daemon"

  step "Removing the Skyport Nginx site"
  rm -f -- /etc/nginx/sites-enabled/skyport-panel
  rm -f -- /etc/nginx/sites-available/skyport-panel
  systemctl daemon-reload
  if systemctl is-active --quiet nginx; then
    nginx -t
    systemctl reload nginx
  fi

  if [[ -f /var/lib/skyport-installer/created-user ]]; then
    step "Removing the service account created by this installer"
    userdel skyport
    rm -f -- /var/lib/skyport-installer/created-user
    rmdir /var/lib/skyport-installer
  else
    printf 'Preserving the skyport system account because this installer did not create it.\n'
  fi
  if [[ -d "$INSTALL_ROOT" ]] && ! rmdir -- "$INSTALL_ROOT"; then
    printf 'Preserving non-empty directory %s because it contains other files.\n' "$INSTALL_ROOT"
  fi
  printf '\nSkyport uninstall complete. Docker images and shared services were preserved.\n'
}

[[ "$EUID" -eq 0 ]] || die "Run this installer as root, for example: sudo bash install.sh"
command -v systemctl >/dev/null 2>&1 || die "systemd is required."
[[ "$(ps -p 1 -o comm= | tr -d ' ')" == "systemd" ]] || die "systemd must be running as PID 1."

printf '%s\n' "Skyport management" "" \
  "1) Install Skyport" \
  "2) Update installed component(s)" \
  "3) Show service status" \
  "4) Uninstall Skyport"
action_choice="$(prompt 'Choose an action [1-4]: ')"
case "$action_choice" in
  1) ;;
  2) update_installed_components; exit 0 ;;
  3) show_status; exit 0 ;;
  4) uninstall_skyport; exit 0 ;;
  *) die "Choose 1, 2, 3, or 4." ;;
esac

command -v apt-get >/dev/null 2>&1 || die "This installer currently supports Debian and Ubuntu."

printf '\n%s\n' "Choose components:" \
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

apt_packages=(ca-certificates curl git nodejs openssl python3 build-essential gpg)
if [[ "$install_panel_flag" == true ]]; then
  apt_packages+=(nginx)
fi
if [[ "$install_daemon_flag" == true ]]; then
  apt_packages+=(docker.io)
fi
if [[ "${mode:-}" == "https" ]]; then
  apt_packages+=(certbot python3-certbot-nginx)
fi

step "Refreshing package indexes"
apt-get update
step "Installing system dependencies"
DEBIAN_FRONTEND=noninteractive apt-get install -y "${apt_packages[@]}"
node_major="$(node -p 'process.versions.node.split(".")[0]')"
if (( node_major < 18 )); then
  if dpkg-query -W -f='${db:Status-Status}' npm 2>/dev/null | grep -qx installed; then
    DEBIAN_FRONTEND=noninteractive apt-get remove -y npm
  fi
  key_file="$(mktemp)"
  step "Installing a supported Node.js version"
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
if ! command -v npm >/dev/null 2>&1; then
  step "Installing npm"
  DEBIAN_FRONTEND=noninteractive apt-get install -y npm
fi

if [[ "$install_daemon_flag" == true ]]; then
  step "Starting Docker"
  systemctl enable --now docker
fi
step "Preparing the Skyport service account"
install_service_user

if [[ "$install_panel_flag" == true ]]; then
  step "Starting Nginx"
  systemctl enable --now nginx
  session_secret="$(openssl rand -hex 32)"
  install_panel "$scheme" "$hostname" "$session_secret"
  configure_panel_proxy "$mode" "$hostname"

  if [[ "$mode" == "https" ]]; then
    step "Requesting the HTTPS certificate"
    certbot --nginx --non-interactive --agree-tos --redirect -m "$email" -d "$hostname"
  elif [[ "$mode" == "cloudflare" && "$tunnel_connected" == false ]]; then
    install_cloudflare_tunnel "$tunnel_token"
    unset tunnel_token
  fi
  setup_admin_user
fi

if [[ "$install_daemon_flag" == true ]]; then
  daemon_key="$(openssl rand -hex 32)"
  install_daemon "$panel_url" "$daemon_key"
fi

step "Reloading systemd service definitions"
systemctl daemon-reload

if [[ "$install_panel_flag" == true ]]; then
  step "Starting the Panel service"
  systemctl enable --now skyport-panel
fi
if [[ "$install_daemon_flag" == true ]]; then
  step "Starting the Daemon service"
  systemctl enable --now skyport-daemon
fi

if [[ "$install_panel_flag" == true ]]; then
  printf 'Panel: %s\n' "$panel_url"
  verify_panel_running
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
  verify_daemon_running
  printf '%s\n' "Daemon: port $DAEMON_PORT (add/configure the node in the Panel admin UI)."
  printf '%s\n' "The daemon requires Docker access; membership in the docker group is effectively root access."
fi
printf '\nInstallation complete.\n'
