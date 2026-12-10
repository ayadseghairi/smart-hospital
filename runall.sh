#!/usr/bin/env bash
set -Eeuo pipefail

REPOSITORY_URL="https://github.com/ayadseghairi/smart-hospital.git"
INSTALL_DIR="/opt/delin"
APP_USER="delin"
DATABASE_NAME="delin_smart_care"
DATABASE_USER="delin"
SYSTEM_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
PUBLIC_DOMAIN_DEFAULT="app.univ-khenchela.dz"
FRONTEND_PUBLIC_PORT_DEFAULT="5000"
API_PUBLIC_PORT_DEFAULT="5001"
FRONTEND_APP_PORT="15000"
API_APP_PORT="15001"
ACME_WEBROOT="/var/www/letsencrypt"
PUBLIC_SETTINGS_FILE="/etc/delin/deployment.conf"
SERVICES=(delin-backend delin-worker delin-frontend)

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }

if [[ "$EUID" -ne 0 ]]; then
  fail "Run this script as root: sudo ./runall.sh"
fi

for command in systemctl runuser; do
  command -v "$command" >/dev/null 2>&1 || fail "Required command is missing: $command"
done

# shellcheck disable=SC1091
source /etc/os-release
DISTRO_ID="${ID,,}"
DISTRO_LIKE=" ${ID_LIKE:-} "
DISTRO_LIKE="${DISTRO_LIKE,,}"

install_packages() {
  case "$DISTRO_ID" in
    ubuntu|debian)
      apt-get update
      apt-get install -y ca-certificates curl git iproute2 openssl nginx certbot \
        postgresql postgresql-contrib build-essential python3 pkg-config
      if [[ ! -x /usr/bin/node || ! -x /usr/bin/npm ]] ||
        ! /usr/bin/node -e 'process.exit(+process.versions.node.split(".")[0] >= 20 ? 0 : 1)'; then
        curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
        apt-get install -y nodejs
      fi
      ;;
    fedora)
      dnf install -y ca-certificates curl git iproute openssl nginx certbot \
        postgresql-server postgresql-contrib gcc-c++ make python3 pkgconf-pkg-config \
        policycoreutils-python-utils
      if [[ ! -x /usr/bin/node || ! -x /usr/bin/npm ]] ||
        ! /usr/bin/node -e 'process.exit(+process.versions.node.split(".")[0] >= 20 ? 0 : 1)'; then
        curl -fsSL https://rpm.nodesource.com/setup_20.x | bash -
        dnf install -y nodejs
      fi
      ;;
    arch)
      pacman -Syu --noconfirm --needed ca-certificates curl git iproute2 \
        openssl nginx certbot postgresql base-devel nodejs npm
      ;;
    *)
      if [[ "$DISTRO_LIKE" == *" debian "* ]]; then
        fail "Debian-derived distribution is not supported automatically: $DISTRO_ID"
      fi
      fail "Unsupported distribution: $DISTRO_ID (Ubuntu/Debian, Fedora, or Arch required)"
      ;;
  esac

  command -v git >/dev/null 2>&1 || fail "Git installation failed"
  command -v openssl >/dev/null 2>&1 || fail "OpenSSL installation failed"
  command -v nginx >/dev/null 2>&1 || fail "Nginx installation failed"
  command -v certbot >/dev/null 2>&1 || fail "Certbot installation failed"
  [[ -x /usr/bin/npm ]] || fail "npm was not installed at /usr/bin/npm"
  [[ -x /usr/bin/node ]] || fail "Node.js was not installed at /usr/bin/node"
  /usr/bin/node -e 'process.exit(+process.versions.node.split(".")[0] >= 20 ? 0 : 1)' ||
    fail "This application requires Node.js 20 or newer"
}

port_is_valid() {
  local port="$1"
  [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] &&
    (( port <= 65535 )) &&
    (( port == 443 || port >= 1024 )) &&
    (( port != 80 && port != 5432 && port != FRONTEND_APP_PORT && port != API_APP_PORT ))
}

public_url() {
  local port="$1"
  if [[ "$port" == "443" ]]; then
    printf 'https://%s' "$PUBLIC_DOMAIN"
  else
    printf 'https://%s:%s' "$PUBLIC_DOMAIN" "$port"
  fi
}

read_saved_setting() {
  local key="$1"
  [[ -f "$PUBLIC_SETTINGS_FILE" ]] || return 0
  awk -F= -v key="$key" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$PUBLIC_SETTINGS_FILE"
}

prompt_public_settings() {
  local input
  local frontend_port api_port

  PUBLIC_DOMAIN_DEFAULT="$(read_saved_setting PUBLIC_DOMAIN)"
  PUBLIC_DOMAIN_DEFAULT="${PUBLIC_DOMAIN_DEFAULT:-app.univ-khenchela.dz}"
  FRONTEND_PUBLIC_PORT_DEFAULT="$(read_saved_setting FRONTEND_PUBLIC_PORT)"
  FRONTEND_PUBLIC_PORT_DEFAULT="${FRONTEND_PUBLIC_PORT_DEFAULT:-5000}"
  API_PUBLIC_PORT_DEFAULT="$(read_saved_setting API_PUBLIC_PORT)"
  API_PUBLIC_PORT_DEFAULT="${API_PUBLIC_PORT_DEFAULT:-5001}"
  TLS_EMAIL_DEFAULT="$(read_saved_setting TLS_EMAIL)"

  printf 'Public DNS hostname [%s]: ' "$PUBLIC_DOMAIN_DEFAULT"
  read -r input
  PUBLIC_DOMAIN="${input:-$PUBLIC_DOMAIN_DEFAULT}"
  [[ "$PUBLIC_DOMAIN" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] ||
    fail "Enter a valid DNS hostname without a URL scheme or port"

  printf 'Public HTTPS frontend port [%s]: ' "$FRONTEND_PUBLIC_PORT_DEFAULT"
  read -r frontend_port
  FRONTEND_PUBLIC_PORT="${frontend_port:-$FRONTEND_PUBLIC_PORT_DEFAULT}"
  port_is_valid "$FRONTEND_PUBLIC_PORT" ||
    fail "The frontend port must be 443 or between 1024 and 65535, and cannot be 80 or an internal port"

  printf 'Public HTTPS API port [%s]: ' "$API_PUBLIC_PORT_DEFAULT"
  read -r api_port
  API_PUBLIC_PORT="${api_port:-$API_PUBLIC_PORT_DEFAULT}"
  port_is_valid "$API_PUBLIC_PORT" ||
    fail "The API port must be 443 or between 1024 and 65535, and cannot be 80 or an internal port"
  [[ "$API_PUBLIC_PORT" != "$FRONTEND_PUBLIC_PORT" ]] ||
    fail "The frontend and API public ports must be different"

  printf 'Email for TLS certificate notifications [%s]: ' "${TLS_EMAIL_DEFAULT:-}"
  read -r input
  TLS_EMAIL="${input:-$TLS_EMAIL_DEFAULT}"
  [[ "$TLS_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] ||
    fail "Enter a valid email address for certificate notifications"

  FRONTEND_URL="$(public_url "$FRONTEND_PUBLIC_PORT")"
  API_ORIGIN="$(public_url "$API_PUBLIC_PORT")"
  API_BASE_URL="${API_ORIGIN}/api/v1"

  install -d -m 0755 "$(dirname "$PUBLIC_SETTINGS_FILE")"
  printf 'PUBLIC_DOMAIN=%s\nFRONTEND_PUBLIC_PORT=%s\nAPI_PUBLIC_PORT=%s\nTLS_EMAIL=%s\n' \
    "$PUBLIC_DOMAIN" "$FRONTEND_PUBLIC_PORT" "$API_PUBLIC_PORT" "$TLS_EMAIL" \
    > "$PUBLIC_SETTINGS_FILE"
  chmod 0600 "$PUBLIC_SETTINGS_FILE"
}

open_public_firewall_ports() {
  local port
  local ports=(80 "$FRONTEND_PUBLIC_PORT" "$API_PUBLIC_PORT")

  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    local zone
    zone="$(firewall-cmd --get-active-zones | awk 'NR == 1 { print $1 }')"
    zone="${zone:-$(firewall-cmd --get-default-zone)}"
    for port in "${ports[@]}"; do
      firewall-cmd --permanent --zone="$zone" --add-port="${port}/tcp" >/dev/null
    done
    firewall-cmd --reload
    log "Opened TCP ports ${ports[*]} in firewalld"
  elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    for port in "${ports[@]}"; do
      ufw allow "${port}/tcp" >/dev/null
    done
    log "Opened TCP ports ${ports[*]} in UFW"
  else
    log "No active UFW or firewalld detected; ensure the host/provider firewall allows TCP ports ${ports[*]}"
  fi
}

configure_selinux_for_nginx() {
  local port
  local port_mapping
  local port_type
  local port_scope
  local ports=(80 "$FRONTEND_PUBLIC_PORT" "$API_PUBLIC_PORT")

  if ! command -v getenforce >/dev/null 2>&1 || [[ "$(getenforce)" != "Enforcing" ]]; then
    return
  fi

  command -v semanage >/dev/null 2>&1 || fail "Install semanage to configure SELinux for Nginx"
  command -v setsebool >/dev/null 2>&1 || fail "Install setsebool to configure SELinux for Nginx"
  setsebool -P httpd_can_network_connect 1

  for port in "${ports[@]}"; do
    port_mapping="$(semanage port -l | awk -v wanted="$port" '
      $2 == "tcp" {
        values = ""
        for (i = 3; i <= NF; i++) values = values $i
        gsub(/,/, " ", values)
        count = split(values, items, /[[:space:]]+/)
        for (i = 1; i <= count; i++) {
          if (items[i] == "") continue
          parts = split(items[i], bounds, "-")
          low = bounds[1] + 0
          high = (parts > 1 ? bounds[2] + 0 : low)
          if (wanted >= low && wanted <= high) {
            if (parts == 1) exact = $1
            else range = $1
          }
        }
      }
      END {
        if (exact != "") print exact "|exact"
        else if (range != "") print range "|range"
      }
    ')"
    port_type="${port_mapping%%|*}"
    port_scope="${port_mapping##*|}"
    if [[ "$port_type" == "http_port_t" ]]; then
      continue
    elif [[ "$port_scope" == "exact" ]]; then
      log "Assigning TCP port $port from SELinux type $port_type to http_port_t for Nginx"
      semanage port -m -t http_port_t -p tcp "$port"
    else
      semanage port -a -t http_port_t -p tcp "$port"
    fi
  done
}

configure_nginx_and_tls() {
  local nginx_dir="/etc/nginx/conf.d"
  local config_file="${nginx_dir}/delin.conf"
  local acme_config="${nginx_dir}/delin-acme.conf"
  local certificate_dir="/etc/letsencrypt/live/${PUBLIC_DOMAIN}"
  local certbot_bin
  local renewal_timer=""

  configure_selinux_for_nginx
  install -d -m 0755 "$ACME_WEBROOT/.well-known/acme-challenge" "$nginx_dir"
  if [[ ! -f "$config_file" ]] || ! grep -Fq "server_name ${PUBLIC_DOMAIN};" "$config_file"; then
    cat > "$acme_config" <<NGINX
server {
    listen 80;
    server_name ${PUBLIC_DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_WEBROOT};
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        return 404;
    }
}
NGINX
    nginx -t || fail "Nginx configuration is invalid before certificate issuance"
    systemctl enable --now nginx
    systemctl reload nginx
  else
    nginx -t || fail "Existing Nginx configuration is invalid"
    systemctl enable --now nginx
    systemctl reload nginx
  fi

  certbot_bin="$(command -v certbot)"
  "$certbot_bin" certonly --non-interactive --agree-tos \
    --email "$TLS_EMAIL" --webroot -w "$ACME_WEBROOT" \
    -d "$PUBLIC_DOMAIN" --keep-until-expiring

  cat > "$config_file" <<NGINX
server {
    listen 80;
    server_name ${PUBLIC_DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_WEBROOT};
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        return 404;
    }
}

server {
    listen ${FRONTEND_PUBLIC_PORT} ssl;
    server_name ${PUBLIC_DOMAIN};

    ssl_certificate ${certificate_dir}/fullchain.pem;
    ssl_certificate_key ${certificate_dir}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    add_header Strict-Transport-Security "max-age=31536000" always;

    location / {
        proxy_pass http://127.0.0.1:${FRONTEND_APP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }
}

server {
    listen ${API_PUBLIC_PORT} ssl;
    server_name ${PUBLIC_DOMAIN};

    ssl_certificate ${certificate_dir}/fullchain.pem;
    ssl_certificate_key ${certificate_dir}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    location / {
        proxy_pass http://127.0.0.1:${API_APP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }
}
NGINX
  rm -f "$acme_config"
  nginx -t || fail "Final Nginx configuration is invalid"
  systemctl reload nginx

  install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
  cat > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx <<'HOOK'
#!/bin/sh
/usr/bin/systemctl reload nginx
HOOK
  chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/reload-nginx

  if systemctl cat certbot.timer >/dev/null 2>&1; then
    renewal_timer="certbot.timer"
  elif systemctl cat certbot-renew.timer >/dev/null 2>&1; then
    renewal_timer="certbot-renew.timer"
  else
    cat > /etc/systemd/system/delin-certbot-renew.service <<SYSTEMD
[Unit]
Description=Renew Delin TLS certificate

[Service]
Type=oneshot
ExecStart=${certbot_bin} renew --quiet
SYSTEMD
    cat > /etc/systemd/system/delin-certbot-renew.timer <<'SYSTEMD'
[Unit]
Description=Daily renewal check for Delin TLS certificate

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
SYSTEMD
    renewal_timer="delin-certbot-renew.timer"
  fi

  systemctl daemon-reload
  systemctl enable --now "$renewal_timer"
  log "Certificate renewal is enabled with ${renewal_timer}"
}

setup_postgres() {
  case "$DISTRO_ID" in
    fedora)
      if [[ ! -f /var/lib/pgsql/data/PG_VERSION ]]; then
        postgresql-setup --initdb
      fi
      ;;
    arch)
      if [[ ! -f /var/lib/postgres/data/PG_VERSION ]]; then
        install -d -o postgres -g postgres /var/lib/postgres/data
        runuser -u postgres -- initdb -D /var/lib/postgres/data
      fi
      ;;
  esac
  systemctl enable --now postgresql
}

clone_or_update() {
  if [[ -d "$INSTALL_DIR/.git" ]]; then
    local remote
    remote="$(git -C "$INSTALL_DIR" remote get-url origin)"
    [[ "$remote" == "$REPOSITORY_URL" ]] ||
      fail "$INSTALL_DIR exists but is not a clone of the expected repository"
    git -C "$INSTALL_DIR" fetch --depth 1 origin main
    git -C "$INSTALL_DIR" merge --ff-only FETCH_HEAD
  elif [[ -e "$INSTALL_DIR" ]]; then
    fail "$INSTALL_DIR exists but is not a Git repository; move it or remove it manually and retry"
  else
    git clone --depth 1 --branch main "$REPOSITORY_URL" "$INSTALL_DIR"
  fi
}

prompt_configuration() {
  local admin_password confirm_password local_part

  if [[ ! -f "$INSTALL_DIR/server/.env" ]]; then
    printf 'Super-admin email address: '
    read -r ADMIN_EMAIL
    [[ "$ADMIN_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] ||
      fail "Invalid email address"

    printf 'Super-admin full name: '
    read -r ADMIN_FULL_NAME
    [[ -n "$ADMIN_FULL_NAME" ]] || fail "The super-admin name is required"
    [[ "$ADMIN_FULL_NAME" != *'"'* && "$ADMIN_FULL_NAME" != *\\* ]] ||
      fail "Do not use a double quote or backslash in the name"

    while true; do
      printf 'Temporary super-admin password (16 to 128 characters): '
      read -r -s admin_password
      printf '\nConfirm password: '
      read -r -s confirm_password
      printf '\n'
      [[ "$admin_password" == "$confirm_password" ]] || {
        printf 'Passwords do not match. Try again.\n'
        continue
      }
      [[ "${#admin_password}" -ge 16 && "${#admin_password}" -le 128 ]] || {
        printf 'Password must be between 16 and 128 characters.\n'
        continue
      }
      [[ "$admin_password" != *'"'* && "$admin_password" != *\\* ]] || {
        printf 'Do not use a double quote or backslash in the password.\n'
        continue
      }
      local_part="${ADMIN_EMAIL%@*}"
      if [[ "${#local_part}" -ge 4 && "${admin_password,,}" == *"${local_part,,}"* ]]; then
        printf 'Password must not contain the email username.\n'
        continue
      fi
      break
    done
    ADMIN_PASSWORD="$admin_password"
    unset admin_password confirm_password
  fi
}

create_environment() {
  local database_password jwt_access jwt_refresh mfa_key
  if [[ ! -f "$INSTALL_DIR/server/.env" ]]; then
    database_password="$(openssl rand -hex 32)"
    jwt_access="$(openssl rand -hex 64)"
    jwt_refresh="$(openssl rand -hex 64)"
    mfa_key="$(openssl rand -hex 32)"

    if runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='${DATABASE_USER}'" | grep -q 1; then
      runuser -u postgres -- psql -v ON_ERROR_STOP=1 \
        -c "ALTER ROLE ${DATABASE_USER} WITH LOGIN PASSWORD '${database_password}'"
    else
      runuser -u postgres -- psql -v ON_ERROR_STOP=1 \
        -c "CREATE ROLE ${DATABASE_USER} WITH LOGIN PASSWORD '${database_password}'"
    fi
    if ! runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_database WHERE datname='${DATABASE_NAME}'" | grep -q 1; then
      runuser -u postgres -- createdb --owner="$DATABASE_USER" "$DATABASE_NAME"
    else
      runuser -u postgres -- psql -v ON_ERROR_STOP=1 \
        -c "ALTER DATABASE ${DATABASE_NAME} OWNER TO ${DATABASE_USER}"
    fi

    OUTPUT_PATH="$INSTALL_DIR/server/.env" \
    DATABASE_URL="postgresql://${DATABASE_USER}:${database_password}@127.0.0.1:5432/${DATABASE_NAME}?schema=public" \
    JWT_ACCESS_SECRET="$jwt_access" JWT_REFRESH_SECRET="$jwt_refresh" \
    MFA_ENCRYPTION_KEY="$mfa_key" APP_BASE_URL="$FRONTEND_URL" \
    API_BASE_URL="${API_BASE_URL%/api/v1}" CORS_ORIGIN="$FRONTEND_URL" \
    SUPER_ADMIN_EMAIL="$ADMIN_EMAIL" SUPER_ADMIN_FULL_NAME="$ADMIN_FULL_NAME" \
    SUPER_ADMIN_INITIAL_PASSWORD="$ADMIN_PASSWORD" \
    API_APP_PORT="$API_APP_PORT" /usr/bin/node <<'NODE'
const fs = require("node:fs")
const value = (name) => JSON.stringify(process.env[name] ?? "")
const lines = [
  `DATABASE_URL=${value("DATABASE_URL")}`,
  `JWT_ACCESS_SECRET=${value("JWT_ACCESS_SECRET")}`,
  `JWT_REFRESH_SECRET=${value("JWT_REFRESH_SECRET")}`,
  "JWT_ACCESS_EXPIRES_IN=15m",
  "JWT_REFRESH_EXPIRES_IN=30d",
  'APP_NAME="Delin Smart Care"',
  `APP_BASE_URL=${value("APP_BASE_URL")}`,
  `API_BASE_URL=${value("API_BASE_URL")}`,
  `CORS_ORIGIN=${value("CORS_ORIGIN")}`,
  `PORT=${process.env.API_APP_PORT}`,
  "HOST=127.0.0.1",
  "NODE_ENV=production",
  "TZ=Africa/Algiers",
  "MAIL_ENABLED=false",
  "SMTP_PORT=587",
  "SMTP_SECURE=false",
  `SUPER_ADMIN_EMAIL=${value("SUPER_ADMIN_EMAIL")}`,
  `SUPER_ADMIN_FULL_NAME=${value("SUPER_ADMIN_FULL_NAME")}`,
  `SUPER_ADMIN_INITIAL_PASSWORD=${value("SUPER_ADMIN_INITIAL_PASSWORD")}`,
  `MFA_ENCRYPTION_KEY=${value("MFA_ENCRYPTION_KEY")}`,
]
fs.writeFileSync(process.env.OUTPUT_PATH, `${lines.join("\n")}\n`, { mode: 0o600 })
NODE
    unset ADMIN_PASSWORD
  else
    sed -i \
      -e "s|^APP_BASE_URL=.*|APP_BASE_URL=${FRONTEND_URL}|" \
      -e "s|^API_BASE_URL=.*|API_BASE_URL=${API_BASE_URL%/api/v1}|" \
      -e "s|^CORS_ORIGIN=.*|CORS_ORIGIN=${FRONTEND_URL}|" \
      -e "s|^PORT=.*|PORT=${API_APP_PORT}|" \
      -e 's|^HOST=.*|HOST=127.0.0.1|' \
      -e 's|^NODE_ENV=.*|NODE_ENV=production|' \
      "$INSTALL_DIR/server/.env"
    if ! grep -q '^HOST=' "$INSTALL_DIR/server/.env"; then
      printf '\nHOST=127.0.0.1\n' >> "$INSTALL_DIR/server/.env"
    fi
  fi

  printf 'VITE_API_BASE_URL=%s\n' "$API_BASE_URL" > "$INSTALL_DIR/.env.local"
  chmod 600 "$INSTALL_DIR/server/.env" "$INSTALL_DIR/.env.local"
  chown "$APP_USER:$APP_USER" "$INSTALL_DIR/server/.env" "$INSTALL_DIR/.env.local"
}

run_as_app() {
  local working_dir="$1"
  shift
  # shellcheck disable=SC2016
  runuser -u "$APP_USER" -- env HOME="$INSTALL_DIR" PATH="$SYSTEM_PATH" \
    bash -c 'cd "$1"; shift; exec "$@"' _ "$working_dir" "$@"
}

verify_loopback_listener() {
  local port="$1"
  ss -ltnH "sport = :$port" | awk '{print $4}' | grep -Fxq "127.0.0.1:$port" ||
    fail "The application is not listening on 127.0.0.1:$port"
}

verify_public_listener() {
  local port="$1"
  ss -ltnH "sport = :$port" | grep -q . ||
    fail "Nginx is not listening on public port $port"
}

verify_public_endpoint() {
  local url="$1"
  local port="$2"
  curl --fail --silent --show-error --noproxy '*' \
    --resolve "${PUBLIC_DOMAIN}:${port}:127.0.0.1" "$url" >/dev/null ||
    fail "The public HTTPS endpoint is not responding: $url"
}

main() {
  prompt_public_settings

  log "Installing prerequisites for $DISTRO_ID"
  install_packages
  setup_postgres

  log "Cloning or updating the repository"
  clone_or_update

  if ! id "$APP_USER" >/dev/null 2>&1; then
    useradd --system --user-group --home-dir "$INSTALL_DIR" --shell /bin/false "$APP_USER"
  fi
  chown -R "$APP_USER:$APP_USER" "$INSTALL_DIR"

  prompt_configuration
  create_environment

  log "Installing dependencies and building the production frontend and backend"
  run_as_app "$INSTALL_DIR" npm ci --no-audit --no-fund
  run_as_app "$INSTALL_DIR" env VITE_API_BASE_URL="$API_BASE_URL" npm run build
  run_as_app "$INSTALL_DIR/server" npm ci --no-audit --no-fund
  run_as_app "$INSTALL_DIR/server" npm run db:generate
  run_as_app "$INSTALL_DIR/server" npm run build
  # shellcheck disable=SC2016
  run_as_app "$INSTALL_DIR/server" node -e '
    require("dotenv").config()
    const { checkBootstrapPassword } = require("./dist/lib/passwordPolicy")
    const result = checkBootstrapPassword(
      process.env.SUPER_ADMIN_INITIAL_PASSWORD ?? "",
      process.env.SUPER_ADMIN_EMAIL
    )
    if (process.env.SUPER_ADMIN_INITIAL_PASSWORD && !result.ok) {
      console.error(`Super-admin password is not accepted: ${result.reason}`)
      process.exit(1)
    }
  '
  run_as_app "$INSTALL_DIR/server" npm run db:migrate:deploy
  run_as_app "$INSTALL_DIR/server" npm run seed
  run_as_app "$INSTALL_DIR/server" npm prune --omit=dev --no-audit --no-fund

  log "Installing systemd services"
  for service in "${SERVICES[@]}"; do
    install -m 0644 "$INSTALL_DIR/systemd/${service}.service" "/etc/systemd/system/${service}.service"
  done
  systemctl daemon-reload
  systemctl enable delin-backend delin-worker delin-frontend
  systemctl restart delin-backend

  log "Waiting for the API to become ready"
  local ready=false
  for _ in {1..30}; do
    if curl --fail --silent "http://127.0.0.1:${API_APP_PORT}/health" >/dev/null; then
      ready=true
      break
    fi
    sleep 2
  done
  [[ "$ready" == true ]] || {
    systemctl status delin-backend --no-pager -l || true
    journalctl -u delin-backend -n 80 --no-pager || true
    fail "The backend did not start. Review the logs above."
  }

  if grep -q '^SUPER_ADMIN_INITIAL_PASSWORD=' "$INSTALL_DIR/server/.env"; then
    sed -i '/^SUPER_ADMIN_INITIAL_PASSWORD=/d' "$INSTALL_DIR/server/.env"
    chmod 600 "$INSTALL_DIR/server/.env"
    log "Removed the temporary password from the environment file after admin bootstrap."
  fi

  systemctl restart delin-worker delin-frontend

  log "Opening firewall ports and configuring public HTTPS"
  open_public_firewall_ports
  configure_nginx_and_tls

  verify_public_endpoint "${FRONTEND_URL}/" "$FRONTEND_PUBLIC_PORT"
  verify_public_endpoint "${API_ORIGIN}/health" "$API_PUBLIC_PORT"
  verify_loopback_listener "$FRONTEND_APP_PORT"
  verify_loopback_listener "$API_APP_PORT"
  verify_public_listener "$FRONTEND_PUBLIC_PORT"
  verify_public_listener "$API_PUBLIC_PORT"
  log "Installation complete. Frontend: $FRONTEND_URL"
  log "Backend API: ${API_BASE_URL}"
  log "Check services: systemctl status nginx delin-backend delin-worker delin-frontend"
  log "Follow logs: journalctl -u nginx -u delin-backend -u delin-worker -u delin-frontend -f"
  log "Change the admin password at first login, then enroll in two-factor authentication."
  log "Certbot certificate renewal is enabled with a systemd timer."
  log "Port 80 is used only for TLS certificate validation; the website is served on the selected HTTPS frontend port."
}

main "$@"
