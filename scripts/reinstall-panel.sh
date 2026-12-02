#!/usr/bin/env bash
#
# gynx-panel — install / safe rebuild
#
# Re-clones the panel source from GitHub, reinstalls Composer + Yarn deps,
# rebuilds the React bundle, and re-runs migrations against the existing
# database. Preserves:
#   - MySQL database (all server/user/settings rows)
#   - .env (DB creds, APP_KEY, integrations)
#   - Wings + server volumes (/var/lib/pterodactyl/volumes/)
#   - Existing nginx site config
#
# On a fresh server (no .env in the target dir) it does a first install
# instead: generates APP_KEY, prompts for the environment + database
# settings, migrates and seeds, creates the first admin user, and sets up
# the pteroq queue worker and the scheduler cron. PHP, Composer, Node 22 +
# Yarn, MySQL/MariaDB, Redis and nginx must already be installed, and the
# panel database + user must already exist.
#
# Run as root on the panel VPS:
#   curl -fsSL https://raw.githubusercontent.com/gynxnick/gynx-panel-priv/main/scripts/reinstall-panel.sh | sudo bash
#
# Or, with the repo already on disk:
#   sudo bash /opt/gynx-panel/scripts/reinstall-panel.sh
#
# Flags:
#   --target-dir <path>   Panel source dir (default: /opt/gynx-panel)
#   --branch <name>       Git branch to deploy (default: main)
#   --remote <url>        Git remote (default: https://github.com/gynxnick/gynx-panel-priv.git)
#   --fresh-db            Drop + recreate the DB before migrating. DESTROYS
#                         every server, user, and setting. Don't use unless
#                         you actually want that.
#   --skip-services       Skip the systemctl restart at the end.
#   -y, --yes             Don't prompt for confirmation.
#

set -euo pipefail

# ---- defaults ---------------------------------------------------------------

TARGET_DIR="/opt/gynx-panel"
BRANCH="main"
REMOTE="https://github.com/gynxnick/gynx-panel-priv.git"
FRESH_DB=0
FRESH_INSTALL=0
SKIP_SERVICES=0
ASSUME_YES=0

# ---- arg parse --------------------------------------------------------------

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target-dir)   TARGET_DIR="$2"; shift 2 ;;
        --branch)       BRANCH="$2"; shift 2 ;;
        --remote)       REMOTE="$2"; shift 2 ;;
        --fresh-db)     FRESH_DB=1; shift ;;
        --skip-services) SKIP_SERVICES=1; shift ;;
        -y|--yes)       ASSUME_YES=1; shift ;;
        -h|--help)
            sed -n '2,30p' "$0" | sed 's/^# \?//'
            exit 0
            ;;
        *) echo "unknown flag: $1" >&2; exit 2 ;;
    esac
done

# ---- helpers ----------------------------------------------------------------

c_red()    { printf '\033[31m%s\033[0m\n' "$*"; }
c_green()  { printf '\033[32m%s\033[0m\n' "$*"; }
c_yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
c_blue()   { printf '\033[34m%s\033[0m\n' "$*"; }
step()     { c_blue "==> $*"; }
warn()     { c_yellow "WARN: $*"; }
die()      { c_red   "ERROR: $*"; exit 1; }

require_root() {
    [[ $EUID -eq 0 ]] || die "Run as root (sudo)."
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Missing command: $1. Install it first."
}

# When piped through `curl | sudo bash`, stdin is the script itself, so
# prompts have to read from the terminal instead.
confirm() {
    [[ $ASSUME_YES -eq 1 ]] && return 0
    read -r -p "$1 [y/N] " ans </dev/tty
    [[ "$ans" =~ ^[Yy] ]]
}

# Run an interactive artisan command against the terminal.
artisan_tty() {
    php artisan "$@" </dev/tty
}

# Read a key from a .env-style file the way Laravel does:
#   - Strip surrounding double or single quotes
#   - For double-quoted values, unescape \" and \\ (Laravel honors these)
#   - Single-quoted values are literal (no unescaping)
# Without the unescape pass, passwords containing a literal " character
# get truncated, which presents as a confusing 1045 access-denied later.
env_get() {
    local file=$1 key=$2
    local raw
    raw=$(grep -E "^${key}=" "$file" 2>/dev/null | tail -1 | cut -d= -f2-)
    if [[ "$raw" =~ ^\".*\"$ ]]; then
        raw="${raw#\"}"; raw="${raw%\"}"
        raw="${raw//\\\"/\"}"
        raw="${raw//\\\\/\\}"
    elif [[ "$raw" =~ ^\'.*\'$ ]]; then
        raw="${raw#\'}"; raw="${raw%\'}"
    fi
    printf '%s' "$raw"
}

# ---- preflight --------------------------------------------------------------

require_root
require_cmd git
require_cmd composer
require_cmd yarn
require_cmd php
require_cmd mysql

step "preflight"
echo "  target dir : $TARGET_DIR"
echo "  branch     : $BRANCH"
echo "  remote     : $REMOTE"
echo "  fresh db   : $FRESH_DB"
echo "  skip svc   : $SKIP_SERVICES"

# ---- backup DB + .env -------------------------------------------------------

BACKUP_DIR="/var/backups/gynx-panel/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

if [[ -f "$TARGET_DIR/.env" ]]; then
    step "backing up existing .env → $BACKUP_DIR/.env"
    cp "$TARGET_DIR/.env" "$BACKUP_DIR/.env"

    DB_HOST=$(env_get "$TARGET_DIR/.env" DB_HOST)
    DB_PORT=$(env_get "$TARGET_DIR/.env" DB_PORT)
    DB_DATABASE=$(env_get "$TARGET_DIR/.env" DB_DATABASE)
    DB_USERNAME=$(env_get "$TARGET_DIR/.env" DB_USERNAME)
    DB_PASSWORD=$(env_get "$TARGET_DIR/.env" DB_PASSWORD)

    if [[ -n "${DB_DATABASE:-}" && -n "${DB_USERNAME:-}" ]]; then
        step "dumping database $DB_DATABASE → $BACKUP_DIR/$DB_DATABASE.sql.gz"
        # Soft-fail: a backup is nice to have, but we don't want a missing
        # password / drifted creds to abort the whole rebuild. Try the .env
        # creds first; if those fail and we're root, fall back to a socket
        # auth attempt as `root` (works on most default MySQL/MariaDB
        # installs without a password).
        DUMP_OK=0
        if MYSQL_PWD="$DB_PASSWORD" mysqldump \
            -h "${DB_HOST:-127.0.0.1}" \
            -P "${DB_PORT:-3306}" \
            -u "$DB_USERNAME" \
            --single-transaction --quick --lock-tables=false \
            "$DB_DATABASE" 2>/tmp/mysqldump.err \
            | gzip > "$BACKUP_DIR/$DB_DATABASE.sql.gz"
        then
            DUMP_OK=1
        elif sudo -n true 2>/dev/null && mysqldump --defaults-file=/etc/mysql/debian.cnf \
            --single-transaction --quick --lock-tables=false \
            "$DB_DATABASE" 2>/tmp/mysqldump.err \
            | gzip > "$BACKUP_DIR/$DB_DATABASE.sql.gz"
        then
            DUMP_OK=1
            warn "(used /etc/mysql/debian.cnf root creds — .env creds didn't work)"
        fi

        if [[ $DUMP_OK -eq 1 ]]; then
            c_green "  $(du -h "$BACKUP_DIR/$DB_DATABASE.sql.gz" | cut -f1) saved"
        else
            warn "mysqldump failed — continuing without a DB backup."
            warn "  reason: $(head -1 /tmp/mysqldump.err 2>/dev/null || echo 'unknown')"
            warn "  to back up manually:  mysqldump -u root -p $DB_DATABASE > backup.sql"
            rm -f "$BACKUP_DIR/$DB_DATABASE.sql.gz"
            if ! confirm "Proceed without a DB backup?"; then
                die "aborted by user"
            fi
        fi
    else
        warn "couldn't read DB creds from .env — skipping mysqldump"
    fi
else
    warn "no existing .env at $TARGET_DIR/.env — treating as fresh install"
    FRESH_INSTALL=1
    [[ $FRESH_DB -eq 0 ]] || die "--fresh-db needs an existing .env; leave it off for a first install"
    { : </dev/tty; } 2>/dev/null || die "a first install asks for settings; run it from an interactive terminal"
fi

# ---- confirmation -----------------------------------------------------------

if [[ $FRESH_INSTALL -eq 1 ]]; then
cat <<EOF

About to do a FIRST INSTALL:
  1. git clone $REMOTE ($BRANCH) into $TARGET_DIR
  2. create .env from .env.example + generate APP_KEY
  3. composer install --no-dev && yarn install && yarn build:production
  4. prompt for environment + database settings (p:environment:setup / :database)
  5. php artisan migrate --seed --force
  6. prompt for the first admin user (p:user:make)
  7. fix permissions (www-data:www-data)
  8. install pteroq.service + scheduler cron, restart php-fpm + nginx + pteroq

EOF
else
cat <<EOF

About to:
  1. mv  $TARGET_DIR  →  ${TARGET_DIR}.old.$(date +%s)
  2. git clone $REMOTE ($BRANCH) into $TARGET_DIR
  3. cp the backed-up .env into the new clone
  4. composer install --no-dev && yarn install && yarn build:production
  5. php artisan migrate --force$( [[ $FRESH_DB -eq 1 ]] && echo "  (after dropping + re-creating $DB_DATABASE)" )
  6. fix permissions (www-data:www-data)
  7. restart php-fpm + nginx + pteroq

Backups in: $BACKUP_DIR
EOF
fi

if ! confirm "Proceed?"; then
    c_yellow "aborted."
    exit 0
fi

# ---- optional: fresh DB -----------------------------------------------------

if [[ $FRESH_DB -eq 1 ]]; then
    [[ -n "${DB_DATABASE:-}" ]] || die "Can't --fresh-db without DB creds in .env"
    step "DROPPING + recreating database $DB_DATABASE"
    MYSQL_PWD="$DB_PASSWORD" mysql -h "${DB_HOST:-127.0.0.1}" -P "${DB_PORT:-3306}" -u "$DB_USERNAME" <<SQL
DROP DATABASE IF EXISTS \`$DB_DATABASE\`;
CREATE DATABASE \`$DB_DATABASE\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
SQL
fi

# ---- move old, clone fresh --------------------------------------------------

if [[ -d "$TARGET_DIR" ]]; then
    OLD="${TARGET_DIR}.old.$(date +%s)"
    step "moving existing source aside → $OLD"
    mv "$TARGET_DIR" "$OLD"
fi

step "cloning $REMOTE ($BRANCH) → $TARGET_DIR"
git clone --branch "$BRANCH" --depth 1 "$REMOTE" "$TARGET_DIR"

# Mark this dir as safe so root can run git in it later (we'll chown to
# www-data below, which would otherwise trip "dubious ownership").
git config --global --add safe.directory "$TARGET_DIR" || true

# ---- restore .env -----------------------------------------------------------

if [[ -f "$BACKUP_DIR/.env" ]]; then
    step "restoring .env"
    cp "$BACKUP_DIR/.env" "$TARGET_DIR/.env"
else
    step "creating .env from .env.example"
    cp "$TARGET_DIR/.env.example" "$TARGET_DIR/.env"
fi

# ---- composer + yarn --------------------------------------------------------

cd "$TARGET_DIR"

step "composer install --no-dev --optimize-autoloader"
composer install --no-dev --optimize-autoloader --no-interaction

step "yarn install --frozen-lockfile"
yarn install --frozen-lockfile

step "yarn build:production"
yarn build:production

# ---- first install: environment ---------------------------------------------

if [[ $FRESH_INSTALL -eq 1 ]]; then
    step "php artisan key:generate"
    php artisan key:generate --force

    step "environment settings (p:environment:setup)"
    artisan_tty p:environment:setup

    step "database settings (p:environment:database)"
    artisan_tty p:environment:database
fi

# ---- artisan: migrate + clear caches ---------------------------------------

if [[ $FRESH_INSTALL -eq 1 ]]; then
    step "php artisan migrate --seed --force"
    php artisan migrate --seed --force

    step "first admin user (p:user:make)"
    artisan_tty p:user:make
else
    step "php artisan migrate --force"
    php artisan migrate --force
fi

step "clearing config / view / route caches"
php artisan config:clear
php artisan view:clear
php artisan route:clear

# ---- permissions ------------------------------------------------------------

step "fixing permissions (www-data:www-data)"
chown -R www-data:www-data "$TARGET_DIR"
chmod -R 755 "$TARGET_DIR/storage" "$TARGET_DIR/bootstrap/cache" || true

# ---- first install: queue worker + scheduler ---------------------------------

if [[ $FRESH_INSTALL -eq 1 ]]; then
    if [[ ! -f /etc/systemd/system/pteroq.service ]]; then
        step "installing pteroq.service"
        cat > /etc/systemd/system/pteroq.service <<EOF
[Unit]
Description=Pterodactyl Queue Worker
After=redis-server.service

[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php $TARGET_DIR/artisan queue:work --queue=high,standard,low --sleep=3 --tries=3
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now pteroq.service
    fi

    CRON_LINE="* * * * * php $TARGET_DIR/artisan schedule:run >> /dev/null 2>&1"
    if ! crontab -l 2>/dev/null | grep -qF "$TARGET_DIR/artisan schedule:run"; then
        step "adding scheduler cron"
        { crontab -l 2>/dev/null || true; echo "$CRON_LINE"; } | crontab -
    fi
fi

# ---- restart services -------------------------------------------------------

if [[ $SKIP_SERVICES -eq 0 ]]; then
    step "restarting services"
    for svc in nginx pteroq php8.1-fpm php8.2-fpm php8.3-fpm php8.4-fpm; do
        if systemctl list-unit-files | grep -q "^${svc}\.service"; then
            systemctl restart "$svc" 2>/dev/null && c_green "  restarted $svc" || warn "  $svc restart failed"
        fi
    done
fi

# ---- done -------------------------------------------------------------------

c_green ""
c_green "================================================================"
c_green "  gynx-panel rebuild complete"
c_green "================================================================"
echo ""
echo "  Source:   $TARGET_DIR"
echo "  Backups:  $BACKUP_DIR"
echo "  Branch:   $BRANCH @ $(cd "$TARGET_DIR" && git rev-parse --short HEAD)"
echo ""
echo "  Hard-refresh the panel in your browser to load the new bundle."
echo ""
if [[ $FRESH_INSTALL -eq 1 ]]; then
    warn "nginx isn't configured by this script. Point your site's root at"
    warn "  $TARGET_DIR/public  (see pterodactyl.io/panel/1.0/webserver_configuration.html)"
    echo ""
fi
