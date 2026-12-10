#!/usr/bin/env bash
set -Eeuo pipefail

REPOSITORY_URL="https://github.com/ayadseghairi/smart-hospital.git"
INSTALL_DIR="/opt/delin"
APP_USER="delin"
DATABASE_NAME="delin_smart_care"
DATABASE_USER="delin"
SYSTEM_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
SERVICES=(delin-backend delin-worker delin-frontend)

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }

if [[ "$EUID" -ne 0 ]]; then
  fail "Run this script as root: sudo ./runall.sh"
fi

for command in systemctl runuser; do
  command -v "$command" >/dev/null 2>&1 || fail "Required command is missing: $command"
done

source /etc/os-release
DISTRO_ID="${ID,,}"
DISTRO_LIKE=" ${ID_LIKE:-} "
DISTRO_LIKE="${DISTRO_LIKE,,}"

install_packages() {
  case "$DISTRO_ID" in
    ubuntu|debian)
      apt-get update
      apt-get install -y ca-certificates curl git iproute2 openssl \
        postgresql postgresql-contrib build-essential python3 pkg-config
      if [[ ! -x /usr/bin/node || ! -x /usr/bin/npm ]] ||
        ! /usr/bin/node -e 'process.exit(+process.versions.node.split(".")[0] >= 20 ? 0 : 1)'; then
        curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
        apt-get install -y nodejs
      fi
      ;;
    fedora)
      dnf install -y ca-certificates curl git iproute openssl \
        postgresql-server postgresql-contrib gcc-c++ make python3 pkgconf-pkg-config
      if [[ ! -x /usr/bin/node || ! -x /usr/bin/npm ]] ||
        ! /usr/bin/node -e 'process.exit(+process.versions.node.split(".")[0] >= 20 ? 0 : 1)'; then
        curl -fsSL https://rpm.nodesource.com/setup_20.x | bash -
        dnf install -y nodejs
      fi
      ;;
    arch)
      pacman -Syu --noconfirm --needed ca-certificates curl git iproute2 \
        openssl postgresql base-devel nodejs npm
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
  [[ -x /usr/bin/npm ]] || fail "npm was not installed at /usr/bin/npm"
  [[ -x /usr/bin/node ]] || fail "Node.js was not installed at /usr/bin/node"
  /usr/bin/node -e 'process.exit(+process.versions.node.split(".")[0] >= 20 ? 0 : 1)' ||
    fail "This application requires Node.js 20 or newer"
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
  FRONTEND_URL="http://localhost:5000"
  API_BASE_URL="http://localhost:5001/api/v1"

  if [[ ! -f "$INSTALL_DIR/server/.env" ]]; then
    printf 'Super-admin email address: '
    read -r ADMIN_EMAIL
    [[ "$ADMIN_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] ||
      fail "Invalid email address"

    printf 'Super-admin full name: '
    read -r ADMIN_FULL_NAME
    [[ -n "$ADMIN_FULL_NAME" ]] || fail "The super-admin name is required"
    [[ "$ADMIN_FULL_NAME" != *'"'* && "$ADMIN_FULL_NAME" != *'\'* ]] ||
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
      [[ "$admin_password" != *'"'* && "$admin_password" != *'\'* ]] || {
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
    /usr/bin/node <<'NODE'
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
  "PORT=5001",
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
      -e 's|^PORT=.*|PORT=5001|' \
      -e 's|^HOST=.*|HOST=127.0.0.1|' \
      -e 's|^NODE_ENV=.*|NODE_ENV=production|' \
      "$INSTALL_DIR/server/.env"
    if ! grep -q '^HOST=' "$INSTALL_DIR/server/.env"; then
      printf '\nHOST=127.0.0.1\n' >> "$INSTALL_DIR/server/.env"
    fi
  fi

  printf 'VITE_API_BASE_URL=%s\n' "$API_BASE_URL" > "$INSTALL_DIR/.env.local"
  chmod 600 "$INSTALL_DIR/server/.env" "$INSTALL_DIR/.env.local"
}

run_as_app() {
  local working_dir="$1"
  shift
  runuser -u "$APP_USER" -- env HOME="$INSTALL_DIR" PATH="$SYSTEM_PATH" \
    bash -c 'cd "$1"; shift; exec "$@"' _ "$working_dir" "$@"
}

verify_loopback_listener() {
  local port="$1"
  ss -ltnH "sport = :$port" | awk '{print $4}' | grep -Fxq "127.0.0.1:$port" ||
    fail "The application is not listening on 127.0.0.1:$port"
}

main() {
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
    if curl --fail --silent http://127.0.0.1:5001/health >/dev/null; then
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

  curl --fail --silent http://127.0.0.1:5000/ >/dev/null ||
    fail "The frontend is not responding on port 5000"
  verify_loopback_listener 5000
  verify_loopback_listener 5001
  log "Installation complete. Frontend: $FRONTEND_URL"
  log "Backend API: ${API_BASE_URL}"
  log "Check services: systemctl status delin-backend delin-worker delin-frontend"
  log "Follow logs: journalctl -u delin-backend -u delin-worker -u delin-frontend -f"
  log "Change the admin password at first login, then enroll in two-factor authentication."
  log "Security mode: both services are bound to loopback; public firewall ports were not opened."
  log "Use an SSH tunnel for private access. Configure a trusted HTTPS reverse proxy before public use."
}

main "$@"
