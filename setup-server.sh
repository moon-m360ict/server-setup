#!/usr/bin/env bash
# ==============================================================================
# Complete Ubuntu / Debian Server Automated Setup Script
# For: Node.js (TypeScript) + PostgreSQL + Redis + Nginx + SSL + PM2 + Firewall
# ==============================================================================

set -eo pipefail

# Text colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Color

log_info() { echo -e "${BLUE}${BOLD}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}${BOLD}[SUCCESS]${NC} $1"; }
log_warn() { echo -e "${YELLOW}${BOLD}[WARNING]${NC} $1"; }
log_error() { echo -e "${RED}${BOLD}[ERROR]${NC} $1"; }

# Check root privilege
if [ "$EUID" -ne 0 ]; then
  log_error "Please run this script as root or with sudo:"
  log_error "  curl -fsSL https://raw.githubusercontent.com/moon-m360ict/server-setup/main/setup-server.sh | sudo bash"
  exit 1
fi

# ------------------------------------------------------------------------------
# Terminal Input Stream Setup (File Descriptor 3)
# ------------------------------------------------------------------------------
# When executed via pipe (e.g. curl ... | sudo bash), stdin (fd 0) is the pipe
# feeding the script code to bash. Attempting to 'read' from stdin directly would
# consume lines of the script itself, causing the script to exit prematurely.
# We redirect fd 3 from /dev/tty (the controlling terminal) so all interactive
# prompts read user input properly from the keyboard.
if [ -e /dev/tty ] && exec 3</dev/tty 2>/dev/null; then
  : # fd 3 attached to controlling terminal
else
  exec 3<&0
fi

# ------------------------------------------------------------------------------
# Resource Tracking & Error Rollback Cleanup Trap
# ------------------------------------------------------------------------------
TRACK_SWAP_CREATED=false
TRACK_PG_DB_CREATED=false
TRACK_PG_USER_CREATED=false
TRACK_MYSQL_DB_CREATED=false
TRACK_MYSQL_USER_CREATED=false
TRACK_APP_DIR_CREATED=false
TRACK_PM2_STARTED=false
TRACK_NGINX_CONF_CREATED=false

cleanup_and_exit() {
  local exit_code="${1:-1}"

  # Disable trap to avoid recursive loops
  trap - EXIT INT TERM ERR

  # If exit code is 0, normal successful exit
  if [ "$exit_code" -eq 0 ]; then
    return 0
  fi

  echo ""
  echo -e "${RED}${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo -e "${RED}${BOLD}  ⚠️  INSTALLATION STOPPED OR ENCOUNTERED AN ERROR (Exit code: ${exit_code})${NC}"
  echo -e "${RED}${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"

  # Check if any resources were created
  local any_created=false
  if [ "$TRACK_SWAP_CREATED" = true ] || \
     [ "$TRACK_PG_DB_CREATED" = true ] || \
     [ "$TRACK_PG_USER_CREATED" = true ] || \
     [ "$TRACK_MYSQL_DB_CREATED" = true ] || \
     [ "$TRACK_MYSQL_USER_CREATED" = true ] || \
     [ "$TRACK_APP_DIR_CREATED" = true ] || \
     [ "$TRACK_PM2_STARTED" = true ] || \
     [ "$TRACK_NGINX_CONF_CREATED" = true ]; then
    any_created=true
  fi

  if [ "$any_created" = false ]; then
    log_info "No application resources were created yet. Exiting cleanly."
    exit "$exit_code"
  fi

  echo -e "The following resources were created before the script stopped:"
  [ "$TRACK_APP_DIR_CREATED" = true ] && echo -e "  • Application Directory:  ${CYAN}$APP_DIR${NC}"
  [ "$TRACK_PG_DB_CREATED" = true ] && echo -e "  • PostgreSQL Database:    ${CYAN}$DB_NAME${NC}"
  [ "$TRACK_PG_USER_CREATED" = true ] && echo -e "  • PostgreSQL User:        ${CYAN}$DB_USER${NC}"
  [ "$TRACK_MYSQL_DB_CREATED" = true ] && echo -e "  • MySQL Database:         ${CYAN}$DB_NAME${NC}"
  [ "$TRACK_MYSQL_USER_CREATED" = true ] && echo -e "  • MySQL User:             ${CYAN}$DB_USER${NC}"
  [ "$TRACK_PM2_STARTED" = true ] && echo -e "  • PM2 Process:            ${CYAN}server${NC}"
  [ "$TRACK_NGINX_CONF_CREATED" = true ] && echo -e "  • Nginx Site Config:      ${CYAN}/etc/nginx/sites-available/$DOMAIN_NAME${NC}"
  [ "$TRACK_SWAP_CREATED" = true ] && echo -e "  • Swapfile (2GB):         ${CYAN}/swapfile${NC}"
  echo ""

  _prompt_read ROLLBACK_CONFIRM "👉 Do you want to clean up (rollback) these newly created resources? [y/N]: "
  ROLLBACK_CONFIRM="${ROLLBACK_CONFIRM:-N}"

  if [[ "$ROLLBACK_CONFIRM" =~ ^[Yy]$ ]]; then
    echo ""
    log_info "Initiating automatic rollback..."

    if [ "$TRACK_PM2_STARTED" = true ]; then
      log_info "Stopping and deleting PM2 process 'server'..."
      sudo -u "$CURRENT_USER" env PATH="${NODE_BIN_DIR:-/usr/local/bin}:$PATH" pm2 delete server 2>/dev/null || true
      sudo -u "$CURRENT_USER" env PATH="${NODE_BIN_DIR:-/usr/local/bin}:$PATH" pm2 save 2>/dev/null || true
    fi

    if [ "$TRACK_NGINX_CONF_CREATED" = true ]; then
      log_info "Removing Nginx configuration for $DOMAIN_NAME..."
      rm -f "/etc/nginx/sites-enabled/$DOMAIN_NAME" "/etc/nginx/sites-available/$DOMAIN_NAME"
      nginx -t 2>/dev/null && systemctl reload nginx 2>/dev/null || true
    fi

    if [ "$TRACK_PG_DB_CREATED" = true ]; then
      log_info "Dropping PostgreSQL database '$DB_NAME'..."
      sudo -u postgres psql -c "DROP DATABASE IF EXISTS \"$DB_NAME\";" 2>/dev/null || true
    fi

    if [ "$TRACK_PG_USER_CREATED" = true ]; then
      log_info "Dropping PostgreSQL user '$DB_USER'..."
      sudo -u postgres psql -c "DROP USER IF EXISTS \"$DB_USER\";" 2>/dev/null || true
    fi

    if [ "$TRACK_MYSQL_DB_CREATED" = true ]; then
      log_info "Dropping MySQL database '$DB_NAME'..."
      mysql -e "DROP DATABASE IF EXISTS \`$DB_NAME\`;" 2>/dev/null || true
    fi

    if [ "$TRACK_MYSQL_USER_CREATED" = true ]; then
      log_info "Dropping MySQL user '$DB_USER'..."
      mysql -e "DROP USER IF EXISTS '$DB_USER'@'localhost'; DROP USER IF EXISTS '$DB_USER'@'%';" 2>/dev/null || true
    fi

    if [ "$TRACK_APP_DIR_CREATED" = true ] && [ -d "$APP_DIR" ]; then
      log_info "Removing application directory $APP_DIR..."
      rm -rf "$APP_DIR"
    fi

    if [ "$TRACK_SWAP_CREATED" = true ]; then
      log_info "Removing created Swapfile..."
      swapoff /swapfile 2>/dev/null || true
      rm -f /swapfile
      sed -i '/\/swapfile/d' /etc/fstab 2>/dev/null || true
    fi

    log_success "Rollback complete. Server state cleaned up."
  else
    log_info "Resources retained for debugging. You can inspect logs or re-run the setup."
  fi

  exit "$exit_code"
}

handle_sigint() {
  echo ""
  echo -e "${RED}${BOLD}⚠️  Ctrl+C pressed — Installation cancelled by user.${NC}"
  cleanup_and_exit 130
}

handle_error() {
  local exit_code=$?
  local line_no="${1:-unknown}"
  log_error "Installation encountered an error at line $line_no (exit status: $exit_code)."
  cleanup_and_exit "$exit_code"
}

trap handle_sigint INT
trap 'handle_error $LINENO' ERR
trap 'cleanup_and_exit $?' EXIT

CURRENT_USER="${SUDO_USER:-$(whoami)}"
USER_HOME=$(eval echo "~$CURRENT_USER")

clear 2>/dev/null || true
echo -e "${CYAN}${BOLD}"
echo "======================================================================"
echo "          🚀 FULL LINUX SERVER PRODUCTION SETUP SCRIPT                "
echo "  Node.js | PostgreSQL | Redis | Nginx | Let's Encrypt | PM2 | UFW    "
echo "======================================================================"
echo -e "${NC}"

# ==============================================================================
# STEP 1: INTERACTIVE CONFIGURATION GATHERING
# ==============================================================================

print_step_banner() {
  local num="$1"
  local total="$2"
  local title="$3"
  echo ""
  echo -e "${CYAN}${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo -e "${YELLOW}${BOLD}  Step [${num}/${total}]: ${title}${NC}"
  echo -e "${CYAN}${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}

print_info_field() {
  echo -e "  ${BLUE}${BOLD}▸ What it is:${NC} $1"
}

print_hint_field() {
  echo -e "  ${YELLOW}${BOLD}▸ Note:${NC}       $1"
}

print_example_field() {
  echo -e "  ${CYAN}${BOLD}▸ Example:${NC}    $1"
}

print_default_field() {
  echo -e "  ${GREEN}${BOLD}▸ Default:${NC}    $1"
}

# Navigation hint shown at every step
print_nav_hint() {
  echo -e "  ${BOLD}▸ Tip:${NC}        Type ${CYAN}back${NC} to go back  |  Type ${CYAN}exit${NC} to quit setup."
}

print_nav_hint_skip() {
  echo -e "  ${BOLD}▸ Tip:${NC}        Type ${CYAN}back${NC} to go back  |  Type ${CYAN}skip${NC} to skip this step  |  Type ${CYAN}exit${NC} to quit."
}

# Prints prompt visibly (even when stdin is piped via curl | bash) and reads with readline (-e)
_prompt_read() {
  local _var="$1"
  local _prompt="$2"
  printf "%s" "$_prompt" >/dev/tty 2>/dev/null || printf "%s" "$_prompt" >&2
  IFS= read -er "$_var" <&3
}

# Shared nav-word resolver — call after every read
# Sets global _NAV_ACTION: "back", "skip", "exit", or ""
_resolve_nav() {
  local _t
  _t=$(echo "$1" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  case "$_t" in
    back) _NAV_ACTION="back" ;;
    skip) _NAV_ACTION="skip" ;;
    exit|quit)
      echo ""
      log_warn "Setup cancelled by user (exit)."
      trap - EXIT INT TERM ERR
      exit 0
      ;;
    *) _NAV_ACTION="" ;;
  esac
}

# ------------------------------------------------------------------------------
# Interactive Configuration: Step Navigation Loop
# CURRENT_STEP drives which step renders; typing "back" decrements it.
# Ctrl+C exits immediately (no confirmation) via handle_sigint.
# ------------------------------------------------------------------------------
CURRENT_STEP=1
TOTAL_STEPS=5

# Initialise all config vars so "back" from step 2+ shows prior answers
DOMAIN_NAME=""
SSL_EMAIL="moon.m360ict@gmai.com"
GIT_REPO_URL=""
GIT_BRANCH=""
APP_DIR=""
APP_PORT=""
NODE_VERSION="lts/*"
REPO_NAME=""
CLEAN_APP_NAME=""
DB_TYPE="postgresql"
DB_PORT="5432"
DB_NAME=""
DB_USER=""
DB_PASS=""
ALLOW_PG_REMOTE=""
PG_CLIENT_IP="0.0.0.0/0"
SPECIFIC_IP=""
REDIS_PORT=""
REDIS_PASS=""
EXTRA_ENV_CONTENT=""
NEED_EXTRA_ENV=false
# skip flags (set to true when user types 'skip')
SKIP_REPO=false
SKIP_POSTGRES=false
SKIP_REDIS=false

while [ "$CURRENT_STEP" -le "$TOTAL_STEPS" ]; do

# ==============================================================================
# STEP 1: Domain & SSL
# ==============================================================================
if [ "$CURRENT_STEP" -eq 1 ]; then
  print_step_banner "1" "$TOTAL_STEPS" "Domain & SSL Certificate Configuration"
  print_nav_hint
  print_info_field "The public domain or subdomain where your API / backend will be hosted."
  print_hint_field "Ensure your DNS 'A' record points to this server IP before continuing."
  print_example_field "api.yourdomain.com  (Do not include http:// or https://)"
  echo ""

  while true; do
    _prompt_read RAW_DOMAIN "👉 Enter Domain Name [${DOMAIN_NAME:-required}]: "
    _resolve_nav "$RAW_DOMAIN"
    [[ "$_NAV_ACTION" == "back" ]] && { log_warn "Already at step 1 — cannot go back further."; continue; }
    [[ "$_NAV_ACTION" == "skip" ]] && { log_warn "Domain name is required and cannot be skipped."; continue; }
    RAW_DOMAIN="${RAW_DOMAIN:-$DOMAIN_NAME}"
    TMP=$(echo "$RAW_DOMAIN" | tr -d "[:space:]")
    TMP="${TMP#http://}"; TMP="${TMP#https://}"; TMP="${TMP%%/*}"
    [ -z "$TMP" ] && { log_warn "Domain name cannot be empty! (e.g. api.yourdomain.com)"; continue; }
    DOMAIN_NAME="$TMP"; break
  done
  echo -e "   ${GREEN}✓ Configured Domain:${NC} ${BOLD}$DOMAIN_NAME${NC}"
  echo ""

  print_info_field "Admin email address for automated Let's Encrypt SSL certificate issuance."
  print_hint_field "Used by Let's Encrypt for renewal reminders and urgent security notices."
  print_example_field "admin@yourdomain.com"
  print_default_field "${SSL_EMAIL} (press Enter to accept default)"
  echo ""

  while true; do
    _prompt_read _IN "👉 Enter Admin Email for SSL [default: ${SSL_EMAIL:-required}]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { log_warn "Already at step 1 — cannot go back further."; continue; }
    [[ "$_NAV_ACTION" == "skip" ]] && { log_warn "SSL email is required and cannot be skipped."; continue; }
    _IN="${_IN:-$SSL_EMAIL}"
    _IN=$(echo "$_IN" | tr -d "[:space:]")
    [[ -z "$_IN" || ! "$_IN" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] && {
      log_warn "Please enter a valid email address (e.g. admin@yourdomain.com)!"; continue; }
    SSL_EMAIL="$_IN"; break
  done
  echo -e "   ${GREEN}✓ Configured SSL Email:${NC} ${BOLD}$SSL_EMAIL${NC}"

  CURRENT_STEP=2
  continue
fi

# ==============================================================================
# STEP 2: GitHub Repository & Application Setup
# ==============================================================================
if [ "$CURRENT_STEP" -eq 2 ]; then
  print_step_banner "2" "$TOTAL_STEPS" "GitHub Repository & Application Setup"
  print_nav_hint_skip
  print_info_field "The Git repository URL for your Node.js / TypeScript application codebase."
  print_hint_field "Public repos:  https://github.com/username/project.git"
  print_hint_field "Private repos: https://<github_token>@github.com/username/project.git or SSH: git@github.com:username/project.git"
  print_example_field "https://github.com/your-org/backend-app.git"
  echo ""

  SKIP_REPO=false
  while true; do
    _prompt_read _IN "👉 Enter GitHub Repository URL [${GIT_REPO_URL:-required}]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=1; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && {
      SKIP_REPO=true
      REPO_NAME="${REPO_NAME:-app}"
      CLEAN_APP_NAME="${CLEAN_APP_NAME:-app}"
      log_warn "Git clone skipped — you will still set App Directory & Port for Nginx/PM2."
      break
    }
    _IN="${_IN:-$GIT_REPO_URL}"
    _IN=$(echo "$_IN" | tr -d "[:space:]")
    _IN="${_IN%/}"
    if [ -z "$_IN" ]; then
      log_warn "GitHub repository URL cannot be empty! (or type 'skip' to skip cloning)"
      continue
    fi
    # Reject obvious GitHub 3-segment path typos (e.g. github.com/user/org/repo.git)
    if [[ "$_IN" =~ ^https?://([^@]+@)?github\.com/[^/]+/[^/]+/.+ ]]; then
      log_warn "Invalid GitHub URL: GitHub only allows <owner>/<repo> (2 path segments), e.g. https://<token>@github.com/ontheway-queen/alamin-erp-server.git"
      continue
    fi
    # Accept any valid https:// or git@ SSH repository URL (including tokens & nested paths)
    if [[ "$_IN" =~ ^https?://[^/]+/.+ ]] || [[ "$_IN" =~ ^git@[^:]+:.+ ]]; then
      GIT_REPO_URL="$_IN"
    else
      log_warn "Repository URL format looks invalid. Expected https://... or git@host:path/repo.git"
      continue
    fi
    REPO_NAME=$(basename -s .git "$GIT_REPO_URL")
    CLEAN_APP_NAME=$(echo "$REPO_NAME" | tr '-' '_' | tr '.' '_' | tr -dc 'a-zA-Z0-9_')
    CLEAN_APP_NAME="${CLEAN_APP_NAME:-app}"
    echo -e "   ${GREEN}✓ Configured Repository:${NC} ${BOLD}$GIT_REPO_URL${NC}"
    break
  done
  [ "$CURRENT_STEP" -ne 2 ] && continue
  echo ""

  if [ "$SKIP_REPO" = false ]; then
    print_info_field "Git branch to clone and deploy."
    print_default_field "${GIT_BRANCH:-main} (press Enter to accept default)"
    while true; do
      _prompt_read _IN "👉 Enter Git Branch [default: ${GIT_BRANCH:-main}]: "
      _resolve_nav "$_IN"
      [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=1; break; }
      [[ "$_NAV_ACTION" == "skip" ]] && { SKIP_REPO=true; log_warn "Git clone skipped."; break; }
      GIT_BRANCH="${_IN:-${GIT_BRANCH:-main}}"
      echo -e "   ${GREEN}✓ Configured Branch:${NC} ${BOLD}$GIT_BRANCH${NC}"
      break
    done
    [ "$CURRENT_STEP" -ne 2 ] && continue
    echo ""
  fi

  DEFAULT_APP_DIR="$USER_HOME/$REPO_NAME"
  _DEFAULT_DIR="${APP_DIR:-$DEFAULT_APP_DIR}"
  print_info_field "Directory path on this server where the application resides."
  print_default_field "$_DEFAULT_DIR (press Enter to accept default)"
  while true; do
    _prompt_read _IN "👉 Enter Installation Directory [default: $_DEFAULT_DIR]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=1; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && { log_warn "App directory is needed for .env/Nginx. Accepting default or enter a path."; continue; }
    APP_DIR="${_IN:-$_DEFAULT_DIR}"
    echo -e "   ${GREEN}✓ Configured Directory:${NC} ${BOLD}$APP_DIR${NC}"
    break
  done
  [ "$CURRENT_STEP" -ne 2 ] && continue
  echo ""

  print_info_field "Internal port where your Node.js application listens (process.env.PORT)."
  print_hint_field "Nginx will receive external HTTPS traffic and proxy it to this internal port."
  print_default_field "${APP_PORT:-5000} (press Enter to accept default)"
  while true; do
    _prompt_read _IN "👉 Enter Node.js App Port [default: ${APP_PORT:-5000}]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=1; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && { log_warn "App port is needed for Nginx proxy. Accepting default or enter a port."; continue; }
    _IN="${_IN:-${APP_PORT:-5000}}"
    [[ ! "$_IN" =~ ^[0-9]+$ ]] || [ "$_IN" -lt 1 ] || [ "$_IN" -gt 65535 ] && {
      log_warn "Invalid port! Please enter a number between 1 and 65535."; continue; }
    APP_PORT="$_IN"
    echo -e "   ${GREEN}✓ Configured Port:${NC} ${BOLD}$APP_PORT${NC}"
    break
  done
  [ "$CURRENT_STEP" -ne 2 ] && continue
  echo ""

  print_info_field "Node.js version to install and activate via NVM (Node Version Manager)."
  print_example_field "lts/* (Latest LTS Stable), 22, 20, 22.14.0"
  print_default_field "${NODE_VERSION:-lts/*} (press Enter for Latest LTS Stable)"
  while true; do
    _prompt_read _IN "👉 Enter Node.js Version [default: ${NODE_VERSION:-lts/*}]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=1; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && { log_warn "Node.js version is required. Press Enter to accept default (${NODE_VERSION:-lts/*})."; continue; }
    _IN="${_IN:-${NODE_VERSION:-lts/*}}"
    _IN=$(echo "$_IN" | tr -d "[:space:]")
    if [[ ! "$_IN" =~ ^(lts/\*|lts/[a-zA-Z0-9_-]+|v?[0-9]+(\.[0-9]+){0,2}|node|stable)$ ]]; then
      log_warn "Invalid Node.js version '$_IN'. Use e.g. lts/*, 22, 20, or 22.14.0."
      continue
    fi
    NODE_VERSION="$_IN"
    echo -e "   ${GREEN}✓ Configured Node.js Version (NVM):${NC} ${BOLD}$NODE_VERSION${NC}"
    break
  done
  [ "$CURRENT_STEP" -ne 2 ] && continue

  CURRENT_STEP=3
  continue
fi

# ==============================================================================
# STEP 3: Database Configuration (PostgreSQL / MySQL)
# ==============================================================================
if [ "$CURRENT_STEP" -eq 3 ]; then
  print_step_banner "3" "$TOTAL_STEPS" "Database Configuration (PostgreSQL / MySQL)"
  print_nav_hint_skip
  print_info_field "Choose your database engine (PostgreSQL or MySQL), or type 'skip' to skip DB setup."
  echo -e "    ${CYAN}1)${NC} PostgreSQL ${GREEN}(default)${NC}"
  echo -e "    ${CYAN}2)${NC} MySQL"
  echo ""

  SKIP_POSTGRES=false
  while true; do
    _prompt_read _IN "👉 Select Database [1=PostgreSQL, 2=MySQL, skip/back/exit] [default: 1]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=2; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && {
      SKIP_POSTGRES=true
      DB_TYPE="skip"
      log_warn "Database step skipped. No database will be installed or configured."
      CURRENT_STEP=4; break
    }
    _IN=$(echo "${_IN:-1}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    case "$_IN" in
      1|pg|postgres|postgresql)
        DB_TYPE="postgresql"
        DB_PORT="5432"
        DB_LABEL="PostgreSQL"
        echo -e "   ${GREEN}✓ Selected Database:${NC} ${BOLD}PostgreSQL (Port 5432)${NC}"
        break
        ;;
      2|mysql|my)
        DB_TYPE="mysql"
        DB_PORT="3306"
        DB_LABEL="MySQL"
        echo -e "   ${GREEN}✓ Selected Database:${NC} ${BOLD}MySQL (Port 3306)${NC}"
        break
        ;;
      *)
        log_warn "Invalid selection '$_IN'. Enter 1 (PostgreSQL), 2 (MySQL), 'skip', 'back', or 'exit'."
        ;;
    esac
  done
  [ "$CURRENT_STEP" -ne 3 ] && continue
  echo ""

  print_example_field "${CLEAN_APP_NAME}_db"
  while true; do
    _prompt_read _IN "👉 Enter ${DB_LABEL} Database Name [${DB_NAME:-required}] (or 'skip'/'back'/'exit'): "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=2; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && {
      SKIP_POSTGRES=true
      DB_TYPE="skip"
      log_warn "Database step skipped. No database will be installed or configured."
      CURRENT_STEP=4; break
    }
    _IN="${_IN:-$DB_NAME}"
    _IN=$(echo "$_IN" | tr -d "[:space:]")
    if [ -z "$_IN" ]; then
      log_warn "Database name cannot be empty. Please provide a name (or type 'skip')."
      continue
    fi
    DB_NAME="$_IN"
    echo -e "   ${GREEN}✓ Database Name:${NC} ${BOLD}$DB_NAME${NC}"
    break
  done
  [ "$CURRENT_STEP" -ne 3 ] && continue
  echo ""

  print_example_field "${CLEAN_APP_NAME}_user"
  while true; do
    _prompt_read _IN "👉 Enter ${DB_LABEL} Username [${DB_USER:-required}] (or 'skip'/'back'/'exit'): "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=2; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && {
      SKIP_POSTGRES=true
      DB_TYPE="skip"
      log_warn "Database step skipped. No database will be installed or configured."
      CURRENT_STEP=4; break
    }
    _IN="${_IN:-$DB_USER}"
    _IN=$(echo "$_IN" | tr -d "[:space:]")
    if [ -z "$_IN" ]; then
      log_warn "Database username cannot be empty. Please provide a username (or type 'skip')."
      continue
    fi
    DB_USER="$_IN"
    echo -e "   ${GREEN}✓ Database User:${NC} ${BOLD}$DB_USER${NC}"
    break
  done
  [ "$CURRENT_STEP" -ne 3 ] && continue
  echo ""

  print_info_field "Password for this ${DB_LABEL} user."
  print_hint_field "Type a custom password, or press Enter to auto-generate a secure random 16-char password."
  while true; do
    _prompt_read _IN "👉 Enter ${DB_LABEL} Password (press Enter to auto-generate) [back/skip]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=2; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && {
      SKIP_POSTGRES=true
      DB_TYPE="skip"
      log_warn "Database step skipped."
      CURRENT_STEP=4; break
    }
    if [ -z "$_IN" ]; then
      DB_PASS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
      log_info "Auto-generated Database Password: ${GREEN}${BOLD}${DB_PASS}${NC}"
    else
      DB_PASS="$_IN"
      echo -e "   ${GREEN}✓ Custom Database Password set.${NC}"
    fi
    break
  done
  [ "$CURRENT_STEP" -ne 3 ] && continue
  echo ""

  print_info_field "Allow external ${DB_LABEL} connections from your local PC (DBeaver, TablePlus, Workbench/pgAdmin)?"
  print_hint_field "Opens port ${DB_PORT} in firewall and configures remote bind/access."
  print_default_field "${ALLOW_PG_REMOTE:-Y} (press Enter to allow, or 'n' to keep localhost-only)"
  while true; do
    _prompt_read _IN "👉 Enable remote ${DB_LABEL} access? [Y/n/back/skip]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=2; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && {
      SKIP_POSTGRES=true
      DB_TYPE="skip"
      log_warn "Database step skipped."
      CURRENT_STEP=4; break
    }
    _IN="${_IN:-${ALLOW_PG_REMOTE:-Y}}"
    if [[ "$_IN" =~ ^[Yy]([Ee][Ss])?$ ]]; then
      ALLOW_PG_REMOTE="Y"; break
    elif [[ "$_IN" =~ ^[Nn]([Oo])?$ ]]; then
      ALLOW_PG_REMOTE="N"; break
    else
      log_warn "Please enter 'y' or 'n' (or 'back' / 'skip')."
    fi
  done
  [ "$CURRENT_STEP" -ne 3 ] && continue

  PG_CLIENT_IP="0.0.0.0/0"
  SPECIFIC_IP=""
  if [ "$SKIP_POSTGRES" = false ] && [[ "$ALLOW_PG_REMOTE" =~ ^[Yy]$ ]]; then
    print_info_field "IP Whitelist for remote ${DB_LABEL} access."
    print_hint_field "For high security, enter your computer's public IP (from https://ipinfo.io/ip)."
    print_hint_field "Press Enter to allow connections from any IP address (0.0.0.0/0)."
    while true; do
      _prompt_read _IN "👉 Enter your Local Public IP [press Enter for 0.0.0.0/0]: "
      _resolve_nav "$_IN"
      [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=2; break; }
      [[ "$_NAV_ACTION" == "skip" ]] && {
        SKIP_POSTGRES=true
        DB_TYPE="skip"
        log_warn "Database step skipped."
        CURRENT_STEP=4; break
      }
      SPECIFIC_IP=$(echo "$_IN" | tr -d "[:space:]")
      if [ -n "$SPECIFIC_IP" ]; then
        PG_CLIENT_IP="${SPECIFIC_IP}/32"
        echo -e "   ${GREEN}✓ Remote access allowed only from:${NC} ${BOLD}$PG_CLIENT_IP${NC}"
      else
        echo -e "   ${GREEN}✓ Remote access allowed from anywhere:${NC} ${BOLD}0.0.0.0/0${NC}"
      fi
      break
    done
    [ "$CURRENT_STEP" -ne 3 ] && continue
  else
    echo -e "   ${YELLOW}✓ Remote access disabled (${DB_LABEL} will only be accessible locally).${NC}"
  fi

  CURRENT_STEP=4
  continue
fi

# ==============================================================================
# STEP 4: Redis Cache Configuration
# ==============================================================================
if [ "$CURRENT_STEP" -eq 4 ]; then
  print_step_banner "4" "$TOTAL_STEPS" "Redis Cache Configuration"
  print_nav_hint
  print_info_field "In-memory key-value cache and background job queue store (BullMQ, Redis client)."
  print_default_field "Y (press Enter to install Redis, or 'n' to skip Redis)"
  echo ""

  SKIP_REDIS=false
  while true; do
    _prompt_read _IN "👉 Do you want to install & configure Redis? [Y/n/back/exit]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=3; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && {
      SKIP_REDIS=true
      log_warn "Redis installation skipped. Redis will not be installed or configured."
      CURRENT_STEP=5; break
    }
    _IN="${_IN:-Y}"
    if [[ "$_IN" =~ ^[Yy]([Ee][Ss])?$ ]]; then
      SKIP_REDIS=false; break
    elif [[ "$_IN" =~ ^[Nn]([Oo])?$ ]]; then
      SKIP_REDIS=true
      log_warn "Redis installation skipped. Redis will not be installed or configured."
      CURRENT_STEP=5; break
    else
      log_warn "Please enter 'y' to install Redis, 'n' to skip, or 'back'."
    fi
  done
  [ "$CURRENT_STEP" -ne 4 ] && continue
  echo ""

  print_default_field "${REDIS_PORT:-6379} (press Enter to accept default, or type 'skip' to skip Redis)"
  while true; do
    _prompt_read _IN "👉 Enter Redis Port [default: ${REDIS_PORT:-6379}]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=3; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && {
      SKIP_REDIS=true
      log_warn "Redis step skipped. Redis will not be installed or configured."
      CURRENT_STEP=5; break
    }
    _IN="${_IN:-${REDIS_PORT:-6379}}"
    [[ ! "$_IN" =~ ^[0-9]+$ ]] || [ "$_IN" -lt 1 ] || [ "$_IN" -gt 65535 ] && {
      log_warn "Invalid port! Please enter a number between 1 and 65535."; continue; }
    REDIS_PORT="$_IN"
    echo -e "   ${GREEN}✓ Configured Redis Port:${NC} ${BOLD}$REDIS_PORT${NC}"
    break
  done
  [ "$CURRENT_STEP" -ne 4 ] && continue
  echo ""

  print_info_field "Optional password authentication for Redis."
  print_hint_field "Redis is bound to localhost (127.0.0.1) only, so a password is optional."
  print_default_field "None (press Enter for no password)"
  while true; do
    _prompt_read _IN "👉 Enter Redis Password (optional, press Enter for none) [back/skip]: "
    _resolve_nav "$_IN"
    [[ "$_NAV_ACTION" == "back" ]] && { CURRENT_STEP=3; break; }
    [[ "$_NAV_ACTION" == "skip" ]] && {
      SKIP_REDIS=true
      log_warn "Redis step skipped."
      CURRENT_STEP=5; break
    }
    REDIS_PASS="$_IN"
    if [ -n "$REDIS_PASS" ]; then
      echo -e "   ${GREEN}✓ Redis password configured.${NC}"
    else
      echo -e "   ${GREEN}✓ No password set (localhost internal access only).${NC}"
    fi
    break
  done
  [ "$CURRENT_STEP" -ne 4 ] && continue

  CURRENT_STEP=5
  continue
fi

# ==============================================================================
# STEP 5: Environment Variables (.env) Setup
# ==============================================================================
if [ "$CURRENT_STEP" -eq 5 ]; then
  print_step_banner "5" "$TOTAL_STEPS" "Environment Variables (.env) Setup"
  print_nav_hint
  print_info_field "Application environment configuration (.env file) for your Node.js app."
  echo ""
  echo -e "  ${BOLD}💡 The following default system variables will be generated automatically:${NC}"
  echo -e "  ┌────────────────────────────────────────────────────────────────────────┐"
  echo -e "  │ ${CYAN}PORT${NC}=${GREEN}$APP_PORT${NC}"
  echo -e "  │ ${CYAN}NODE_ENV${NC}=${GREEN}\"PROD\"${NC}"
  if [ "$SKIP_POSTGRES" = false ]; then
    echo -e "  │ ${CYAN}DB_HOST${NC}=${GREEN}\"localhost\"${NC}"
    echo -e "  │ ${CYAN}DB_PORT${NC}=${GREEN}$DB_PORT${NC}"
    echo -e "  │ ${CYAN}DB_NAME${NC}=${GREEN}\"$DB_NAME\"${NC}"
    echo -e "  │ ${CYAN}DB_USER${NC}=${GREEN}\"$DB_USER\"${NC}"
    echo -e "  │ ${CYAN}DB_PASS${NC}=${GREEN}\"$DB_PASS\"${NC}"
  fi
  if [ "$SKIP_REDIS" = false ]; then
    echo -e "  │ ${CYAN}REDIS_HOST${NC}=${GREEN}\"127.0.0.1\"${NC}"
    echo -e "  │ ${CYAN}REDIS_PORT${NC}=${GREEN}\"$REDIS_PORT\"${NC}"
  fi
  echo -e "  └────────────────────────────────────────────────────────────────────────┘"
  echo ""
  print_hint_field "You can paste additional environment variables (JWT_SECRET, API_KEYS, etc.)"
  print_hint_field "now, and they will be automatically appended to your .env file."
  print_hint_field "Press Enter (N) if you don't have extra variables right now."
  echo ""

  EXTRA_ENV_CONTENT=""
  NEED_EXTRA_ENV=false
  _BACK_FROM_ENV=false

  while true; do
    if ! _prompt_read HAS_EXTRA_ENV "👉 Do you want to paste additional .env variables now? [y/N/back/exit]: "; then
      HAS_EXTRA_ENV="n"
    fi
    HAS_EXTRA_ENV="${HAS_EXTRA_ENV%$'\r'}"
    HAS_EXTRA_ENV="${HAS_EXTRA_ENV//$'\e[200~'/}"
    HAS_EXTRA_ENV="${HAS_EXTRA_ENV//$'\e[201~'/}"
    HAS_EXTRA_ENV_TRIMMED="${HAS_EXTRA_ENV#"${HAS_EXTRA_ENV%%[![:space:]]*}"}"
    HAS_EXTRA_ENV_TRIMMED="${HAS_EXTRA_ENV_TRIMMED%"${HAS_EXTRA_ENV_TRIMMED##*[![:space:]]}"}"

    _resolve_nav "$HAS_EXTRA_ENV_TRIMMED"
    if [[ "$_NAV_ACTION" == "back" ]]; then
      CURRENT_STEP=4; _BACK_FROM_ENV=true; break
    elif [[ "$HAS_EXTRA_ENV_TRIMMED" =~ ^[Yy]$ ]]; then
      NEED_EXTRA_ENV=true; break
    elif [[ -z "$HAS_EXTRA_ENV_TRIMMED" || "$HAS_EXTRA_ENV_TRIMMED" =~ ^[Nn]$ ]]; then
      NEED_EXTRA_ENV=false; break
    elif [[ "$HAS_EXTRA_ENV" == *"="* || "$HAS_EXTRA_ENV_TRIMMED" == \#* ]]; then
      log_info "Detected pasted .env line! Entering paste mode automatically..."
      EXTRA_ENV_CONTENT+="$HAS_EXTRA_ENV"$'\n'
      NEED_EXTRA_ENV=true; break
    else
      log_warn "Invalid choice '$HAS_EXTRA_ENV_TRIMMED'. Enter 'y', 'n', 'back', or 'exit'."
    fi
  done
  [ "$_BACK_FROM_ENV" = true ] && continue

  if [ "$NEED_EXTRA_ENV" = true ]; then
    echo ""
    echo -e "${CYAN}${BOLD}Type or paste your additional .env variables below.${NC}"
    echo -e "${YELLOW}${BOLD}👉 When finished, type 'done' (or 'END_OF_ENV') on a new line and press Enter, or press Ctrl+D:${NC}"
    while IFS= read -r line <&3 || [ -n "$line" ]; do
      line="${line%$'\r'}"
      line="${line//$'\e[200~'/}"
      line="${line//$'\e[201~'/}"
      trimmed_line=$(echo "$line" | tr -d '[:space:]')
      case "$trimmed_line" in
        done|DONE|end|END|END_OF_ENV|end_of_env|EOF|eof) break ;;
      esac
      EXTRA_ENV_CONTENT+="$line"$'\n'
    done
    log_success "Additional .env variables captured."
  else
    log_info "Default system variables will be generated. You can add more later at $APP_DIR/.env."
  fi

  # ------------------------------------------------------------------------------
  # REVIEW & CONFIRMATION
  # ------------------------------------------------------------------------------
  echo ""
  echo -e "${CYAN}${BOLD}======================================================================${NC}"
  echo -e "${CYAN}${BOLD}                     📋 CONFIGURATION SUMMARY                         ${NC}"
  echo -e "${CYAN}${BOLD}======================================================================${NC}"
  echo -e "  ${BOLD}🌐 Domain URL:${NC}            ${GREEN}https://$DOMAIN_NAME${NC}"
  echo -e "  ${BOLD}🔒 SSL Admin Email:${NC}       ${GREEN}$SSL_EMAIL${NC}"
  if [ "$SKIP_REPO" = true ]; then
    echo -e "  ${BOLD}📦 Git Repository:${NC}        ${YELLOW}SKIPPED${NC}"
  else
    echo -e "  ${BOLD}📦 Git Repository:${NC}        ${GREEN}$GIT_REPO_URL${NC} (Branch: ${GREEN}$GIT_BRANCH${NC})"
  fi
  echo -e "  ${BOLD}📁 Installation Dir:${NC}      ${GREEN}$APP_DIR${NC}"
  echo -e "  ${BOLD}🟢 Node.js (NVM):${NC}         ${GREEN}$NODE_VERSION${NC}"
  echo -e "  ${BOLD}🔌 Node.js Internal Port:${NC} ${GREEN}$APP_PORT${NC} (Nginx proxies 80/443 -> $APP_PORT)"
  if [ "$SKIP_POSTGRES" = true ]; then
    echo -e "  ${BOLD}🗄️ Database:${NC}              ${YELLOW}SKIPPED${NC}"
  else
    echo -e "  ${BOLD}🗄️ Database Engine:${NC}       ${GREEN}${DB_LABEL:-PostgreSQL} (Port: $DB_PORT)${NC}"
    echo -e "  ${BOLD}🗄️ Database Name:${NC}         ${GREEN}$DB_NAME${NC}"
    echo -e "  ${BOLD}👤 Database User:${NC}         ${GREEN}$DB_USER${NC}"
    echo -e "  ${BOLD}🔑 Database Password:${NC}     ${YELLOW}$DB_PASS${NC}"
    echo -e "  ${BOLD}🌍 Database Remote:${NC}       ${GREEN}${ALLOW_PG_REMOTE:-Y}${NC} (Allowed: ${GREEN}$PG_CLIENT_IP${NC})"
  fi
  if [ "$SKIP_REDIS" = true ]; then
    echo -e "  ${BOLD}⚡ Redis:${NC}                 ${YELLOW}SKIPPED${NC}"
  else
    echo -e "  ${BOLD}⚡ Redis Port:${NC}            ${GREEN}$REDIS_PORT${NC}$([ -n "$REDIS_PASS" ] && echo " (Password protected)" || echo " (No password)")"
  fi
  if [ -n "$EXTRA_ENV_CONTENT" ]; then
    echo -e "  ${BOLD}📄 .env Configuration:${NC}    ${GREEN}System variables + custom variables${NC}"
  else
    echo -e "  ${BOLD}📄 .env Configuration:${NC}    ${GREEN}System variables generated${NC}"
  fi
  echo -e "${CYAN}${BOLD}======================================================================${NC}"
  echo -e "  ${YELLOW}${BOLD}▸ Tip:${NC} Type ${CYAN}back${NC} to return to Step 5, or ${CYAN}n${NC} / ${CYAN}exit${NC} to abort."
  echo ""

  while true; do
    if ! _prompt_read CONFIRM "👉 Are you ready to proceed with the automated installation? [Y/n/back]: "; then
      echo ""
      log_warn "Input stream closed (EOF). Installation aborted."
      trap - EXIT INT TERM ERR
      exit 0
    fi
    CONFIRM="${CONFIRM%$'\r'}"
    CONFIRM=$(echo "$CONFIRM" | tr -d '[:space:]')
    _resolve_nav "$CONFIRM"
    CONFIRM="${CONFIRM:-Y}"
    if [[ "$_NAV_ACTION" == "back" ]]; then
      CURRENT_STEP=5; break
    elif [[ "$CONFIRM" =~ ^[Yy]$ ]]; then
      CURRENT_STEP=$(( TOTAL_STEPS + 1 ))   # exit the config loop
      break
    elif [[ "$CONFIRM" =~ ^[Nn]$ ]]; then
      log_warn "Installation aborted by user."
      trap - EXIT INT TERM ERR
      exit 0
    else
      log_warn "Invalid input '$CONFIRM'. Please enter 'y' to proceed, 'n' to abort, or 'back'."
    fi
  done
  continue
fi

done   # end of CURRENT_STEP navigation loop

START_TIME=$(date +%s)

# Detect OS codename (noble, jammy, focal, bookworm, bullseye, etc.)
OS_CODENAME=$(lsb_release -cs 2>/dev/null || (. /etc/os-release && echo "$VERSION_CODENAME"))

# ==============================================================================
# STEP 2: SYSTEM UPDATE & ESSENTIAL PACKAGES
# ==============================================================================
log_info "Step 1/8: Checking essential system packages..."
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

REQUIRED_PKGS=(
  curl wget git build-essential ufw fail2ban htop jq unzip
  software-properties-common apt-transport-https ca-certificates
  gnupg lsb-release certbot python3-certbot-nginx nginx
)
MISSING_PKGS=()
for pkg in "${REQUIRED_PKGS[@]}"; do
  if ! dpkg -s "$pkg" >/dev/null 2>&1; then
    MISSING_PKGS+=("$pkg")
  fi
done

if [ "${#MISSING_PKGS[@]}" -eq 0 ]; then
  log_info "All essential system packages are already installed. Skipping package installation."
else
  log_info "Installing missing packages: ${MISSING_PKGS[*]}..."
  apt-get update -y
  apt-get install -y "${MISSING_PKGS[@]}"
  log_success "Missing system packages installed successfully."
fi

# ==============================================================================
# STEP 3: CONFIGURE 2GB SWAP MEMORY
# ==============================================================================
log_info "Step 2/8: Checking and configuring Swap memory..."
SWAP_EXISTING=$(swapon --show | wc -l)
if [ "$SWAP_EXISTING" -le 1 ]; then
  log_info "No active swap found. Creating 2GB swap file..."
  fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  if ! grep -q '/swapfile' /etc/fstab; then
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi
  sysctl vm.swappiness=20
  echo 'vm.swappiness=20' >> /etc/sysctl.conf
  TRACK_SWAP_CREATED=true
  log_success "2GB Swap configured and enabled permanently."
else
  log_info "Active swap already detected. Skipping swap creation."
fi

# ==============================================================================
# STEP 4: INSTALL NODE.JS (VIA NVM) & PM2
# ==============================================================================
NVM_DIR="$USER_HOME/.nvm"
log_info "Step 3/8: Setting up NVM and Node.js ($NODE_VERSION) for user '$CURRENT_USER'..."

if [ -s "$NVM_DIR/nvm.sh" ]; then
  log_info "NVM is already installed at $NVM_DIR. Skipping NVM installation."
else
  log_info "Installing NVM (Node Version Manager)..."
  sudo -u "$CURRENT_USER" env HOME="$USER_HOME" NVM_DIR="$NVM_DIR" bash -c \
    'curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash'
  log_success "NVM installed at $NVM_DIR."
fi

NODE_BIN_DIR=$(sudo -u "$CURRENT_USER" env HOME="$USER_HOME" NVM_DIR="$NVM_DIR" NODE_VERSION="$NODE_VERSION" bash -c '
  set -e
  . "$NVM_DIR/nvm.sh"
  if nvm version "$NODE_VERSION" >/dev/null 2>&1 && [ "$(nvm version "$NODE_VERSION")" != "N/A" ]; then
    echo "[INFO] Node.js ($NODE_VERSION -> $(nvm version "$NODE_VERSION")) already installed via NVM. Skipping install." >&2
  else
    echo "[INFO] Installing Node.js ($NODE_VERSION) via NVM..." >&2
    nvm install "$NODE_VERSION" >&2
  fi
  nvm alias default "$NODE_VERSION" >/dev/null
  nvm use "$NODE_VERSION" >/dev/null
  dirname "$(which node)"
')

if [ -z "$NODE_BIN_DIR" ] || [ ! -x "$NODE_BIN_DIR/node" ]; then
  log_error "Failed to resolve Node.js binary from NVM."
  exit 1
fi

log_success "Node.js version: $("$NODE_BIN_DIR/node" -v) | npm version: $(sudo -u "$CURRENT_USER" env PATH="$NODE_BIN_DIR:$PATH" npm -v)"

# Install PM2 globally under the active NVM Node.js if not already installed
if sudo -u "$CURRENT_USER" env PATH="$NODE_BIN_DIR:$PATH" command -v pm2 >/dev/null 2>&1; then
  log_info "PM2 is already installed ($(sudo -u "$CURRENT_USER" env PATH="$NODE_BIN_DIR:$PATH" pm2 -v)). Skipping PM2 installation."
else
  log_info "Installing PM2 latest..."
  sudo -u "$CURRENT_USER" env HOME="$USER_HOME" PATH="$NODE_BIN_DIR:$PATH" npm install -g pm2@latest
  log_success "PM2 installed."
fi

# Symlink node, npm, npx, pm2 into /usr/local/bin so they work immediately in existing shells
for bin in node npm npx pm2; do
  if [ -x "$NODE_BIN_DIR/$bin" ]; then
    ln -sf "$NODE_BIN_DIR/$bin" "/usr/local/bin/$bin"
  fi
done

if systemctl is-enabled "pm2-${CURRENT_USER}" >/dev/null 2>&1; then
  log_info "PM2 systemd startup service (pm2-${CURRENT_USER}) already enabled. Skipping."
else
  env PATH="$NODE_BIN_DIR:$PATH" "$NODE_BIN_DIR/pm2" startup systemd -u "$CURRENT_USER" --hp "$USER_HOME" || true
  log_success "PM2 systemd startup configured."
fi

# ==============================================================================
# STEP 5: INSTALL & CONFIGURE DATABASE (POSTGRESQL OR MYSQL)
# ==============================================================================
if [ "$SKIP_POSTGRES" = true ]; then
  log_warn "Step 4/8: Database installation skipped by user."
elif [ "$DB_TYPE" = "mysql" ]; then
  if command -v mysql >/dev/null 2>&1; then
    MYSQL_VERSION=$(mysql --version 2>/dev/null | awk '{print $3}' || echo "installed")
    log_info "MySQL ($MYSQL_VERSION) is already installed. Skipping package installation."
  else
    log_info "Step 4/8: Installing MySQL Server..."
    apt-get update -y
    apt-get install -y mysql-server
    MYSQL_VERSION=$(mysql --version 2>/dev/null | awk '{print $3}' || echo "installed")
    log_success "Installed MySQL: $MYSQL_VERSION"
  fi

  systemctl enable mysql >/dev/null 2>&1 || true
  systemctl is-active --quiet mysql || systemctl start mysql

  DB_PASS_SQL="${DB_PASS//\'/\'\'}"
  MYSQL_HOST="localhost"
  if [[ "$ALLOW_PG_REMOTE" =~ ^[Yy]$ ]]; then
    MYSQL_HOST="${SPECIFIC_IP:-%}"
  fi

  if mysql -Nse "SELECT COUNT(*) FROM mysql.user WHERE user='$DB_USER' AND host='$MYSQL_HOST';" | grep -q '^1$'; then
    log_info "MySQL user '$DB_USER'@'$MYSQL_HOST' already exists — skipping user creation."
    mysql -e "ALTER USER '$DB_USER'@'$MYSQL_HOST' IDENTIFIED BY '$DB_PASS_SQL';"
  else
    mysql -e "CREATE USER '$DB_USER'@'$MYSQL_HOST' IDENTIFIED BY '$DB_PASS_SQL';"
    TRACK_MYSQL_USER_CREATED=true
    log_success "Created MySQL user '$DB_USER'@'$MYSQL_HOST'."
  fi

  # Also ensure localhost access if remote host was specific IP or '%'
  if [ "$MYSQL_HOST" != "localhost" ]; then
    mysql -e "CREATE USER IF NOT EXISTS '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS_SQL';"
    mysql -e "ALTER USER '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS_SQL';"
  fi

  if mysql -Nse "SHOW DATABASES LIKE '$DB_NAME';" | grep -q "^${DB_NAME}$"; then
    log_info "MySQL database '$DB_NAME' already exists — skipping database creation."
  else
    mysql -e "CREATE DATABASE \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
    TRACK_MYSQL_DB_CREATED=true
    log_success "Created MySQL database '$DB_NAME'."
  fi

  mysql -e "GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'$MYSQL_HOST';"
  [ "$MYSQL_HOST" != "localhost" ] && mysql -e "GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';"
  mysql -e "FLUSH PRIVILEGES;"
  log_success "MySQL database '$DB_NAME' and user '$DB_USER' ready."

  if [[ "$ALLOW_PG_REMOTE" =~ ^[Yy]$ ]]; then
    MYSQL_CNF="/etc/mysql/mysql.conf.d/mysqld.cnf"
    if [ -f "$MYSQL_CNF" ]; then
      sed -i "s/^bind-address.*/bind-address = 0.0.0.0/" "$MYSQL_CNF"
      systemctl restart mysql
      log_success "MySQL configured to accept remote connections on port 3306."
    fi
  fi
else
  if command -v psql >/dev/null 2>&1; then
    PG_VERSION=$(sudo -u postgres psql -t -c "SELECT version();" 2>/dev/null | head -n 1 | awk '{print $1, $2}' || echo "installed")
    log_info "PostgreSQL ($PG_VERSION) is already installed. Skipping package installation."
  else
    log_info "Step 4/8: Setting up official PostgreSQL repository for latest stable release..."
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor -o /usr/share/keyrings/postgresql-keyring.gpg --yes
    echo "deb [signed-by=/usr/share/keyrings/postgresql-keyring.gpg] http://apt.postgresql.org/pub/repos/apt ${OS_CODENAME}-pgdg main" > /etc/apt/sources.list.d/pgdg.list
    apt-get update -y
    apt-get install -y postgresql postgresql-contrib
    PG_VERSION=$(sudo -u postgres psql -t -c "SELECT version();" | head -n 1 | awk '{print $1, $2}')
    log_success "Installed PostgreSQL: $PG_VERSION"
  fi

  systemctl enable postgresql >/dev/null 2>&1 || true
  systemctl is-active --quiet postgresql || systemctl start postgresql

  # Escape single quotes in password for SQL
  DB_PASS_SQL="${DB_PASS//\'/\'\'}"

  # Create Database and User (skip if already exists)
  if sudo -u postgres psql -tc "SELECT 1 FROM pg_roles WHERE rolname = '$DB_USER'" | grep -q 1; then
    log_info "PostgreSQL user '$DB_USER' already exists — skipping user creation."
    sudo -u postgres psql -c "ALTER USER \"$DB_USER\" WITH PASSWORD '$DB_PASS_SQL';" >/dev/null
  else
    sudo -u postgres psql -c "CREATE USER \"$DB_USER\" WITH PASSWORD '$DB_PASS_SQL';"
    TRACK_PG_USER_CREATED=true
    log_success "Created PostgreSQL user '$DB_USER'."
  fi

  if sudo -u postgres psql -tc "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'" | grep -q 1; then
    log_info "PostgreSQL database '$DB_NAME' already exists — skipping database creation."
  else
    sudo -u postgres psql -c "CREATE DATABASE \"$DB_NAME\" OWNER \"$DB_USER\";"
    TRACK_PG_DB_CREATED=true
    log_success "Created PostgreSQL database '$DB_NAME'."
  fi

  sudo -u postgres psql -c "GRANT ALL PRIVILEGES ON DATABASE \"$DB_NAME\" TO \"$DB_USER\";" >/dev/null
  sudo -u postgres psql -d "$DB_NAME" -c "GRANT ALL ON SCHEMA public TO \"$DB_USER\";" >/dev/null 2>&1 || true

  log_success "PostgreSQL database '$DB_NAME' and user '$DB_USER' ready."

  # Configure remote access (DBeaver / pgAdmin / TablePlus from local PC)
  if [ "$SKIP_POSTGRES" = false ] && [[ "$ALLOW_PG_REMOTE" =~ ^[Yy]$ ]]; then
    log_info "Configuring PostgreSQL to allow remote connections from $PG_CLIENT_IP..."
    PG_CONF=$(sudo -u postgres psql -t -P format=unaligned -c "SHOW config_file;")
    PG_HBA=$(sudo -u postgres psql -t -P format=unaligned -c "SHOW hba_file;")

    # Listen on all addresses
    if grep -q "^#listen_addresses" "$PG_CONF"; then
      sed -i "s/^#listen_addresses = .*/listen_addresses = '*'/" "$PG_CONF"
    elif grep -q "^listen_addresses" "$PG_CONF"; then
      sed -i "s/^listen_addresses = .*/listen_addresses = '*'/" "$PG_CONF"
    else
      echo "listen_addresses = '*'" >> "$PG_CONF"
    fi

    # Add client auth rule in pg_hba.conf
    if ! grep -q "host.*all.*all.*$PG_CLIENT_IP" "$PG_HBA"; then
      echo "host    all             all             $PG_CLIENT_IP            scram-sha-256" >> "$PG_HBA"
    fi

    systemctl restart postgresql
    log_success "PostgreSQL configured to accept remote connections on port 5432."
  fi
fi

# ==============================================================================
# STEP 6: INSTALL & CONFIGURE REDIS (OFFICIAL REPOSITORY)
# ==============================================================================
if [ "$SKIP_REDIS" = true ]; then
  log_warn "Step 5/8: Redis installation skipped by user."
else
  if command -v redis-server >/dev/null 2>&1; then
    REDIS_VERSION=$(redis-server --version 2>/dev/null | awk '{print $3}' || echo "installed")
    log_info "Redis ($REDIS_VERSION) is already installed. Skipping package installation."
  else
    log_info "Step 5/8: Setting up Redis..."
    if curl -fsSL --retry 3 --max-time 15 https://packages.redis.io/gpg | gpg --dearmor -o /usr/share/keyrings/redis-archive-keyring.gpg --yes; then
      echo "deb [signed-by=/usr/share/keyrings/redis-archive-keyring.gpg] https://packages.redis.io/deb ${OS_CODENAME} main" > /etc/apt/sources.list.d/redis.list
    else
      log_warn "Official Redis repo unavailable; falling back to distribution Redis package."
      rm -f /etc/apt/sources.list.d/redis.list
    fi
    apt-get update -y
    apt-get install -y redis-server redis-tools || apt-get install -y redis redis-tools
    REDIS_VERSION=$(redis-server --version 2>/dev/null | awk '{print $3}' || echo "latest")
    log_success "Installed Redis ($REDIS_VERSION)."
  fi

  # Set supervised systemd in redis.conf
  if [ -f "/etc/redis/redis.conf" ]; then
    sed -i 's/^supervised no/supervised systemd/' /etc/redis/redis.conf
    sed -i "s/^port .*/port $REDIS_PORT/" /etc/redis/redis.conf

    if [ -n "$REDIS_PASS" ]; then
      if grep -q "^# requirepass" /etc/redis/redis.conf; then
        sed -i "s/^# requirepass .*/requirepass $REDIS_PASS/" /etc/redis/redis.conf
      elif grep -q "^requirepass" /etc/redis/redis.conf; then
        sed -i "s/^requirepass .*/requirepass $REDIS_PASS/" /etc/redis/redis.conf
      else
        echo "requirepass $REDIS_PASS" >> /etc/redis/redis.conf
      fi
    fi
  fi

  systemctl enable redis-server 2>/dev/null || systemctl enable redis 2>/dev/null || true
  systemctl restart redis-server 2>/dev/null || systemctl restart redis 2>/dev/null || true
  log_success "Redis ($REDIS_VERSION) running on port $REDIS_PORT."
fi

# ==============================================================================
# STEP 7: CLONE REPO, CONFIGURE .ENV, BUILD & LAUNCH PM2
# ==============================================================================
log_info "Step 6/8: Setting up application codebase..."

if [ "$SKIP_REPO" = true ]; then
  log_warn "Git repository cloning skipped by user."
  if [ ! -d "$APP_DIR" ]; then
    mkdir -p "$APP_DIR"
    chown "$CURRENT_USER:$CURRENT_USER" "$APP_DIR"
    TRACK_APP_DIR_CREATED=true
  fi
elif [ ! -d "$APP_DIR" ]; then
  mkdir -p "$(dirname "$APP_DIR")"
  chown "$CURRENT_USER:$CURRENT_USER" "$(dirname "$APP_DIR")"
  log_info "Cloning repository $GIT_REPO_URL ($GIT_BRANCH)..."
  # Use token from environment if set; otherwise fall back to embedded URL
  GIT_CLONE_STATUS=0
  if [ -n "${GITHUB_TOKEN:-}" ] && [[ "$GIT_REPO_URL" == https://* ]]; then
    CLEAN_GIT_URL="$GIT_REPO_URL"
    if [[ "$GIT_REPO_URL" == https://*@* ]]; then
      CLEAN_GIT_URL="https://${GIT_REPO_URL#*@}"
    fi
    CRED_FILE="/tmp/git-cred-${RANDOM}"
    echo "https://$GITHUB_TOKEN:@github.com" > "$CRED_FILE"
    chmod 600 "$CRED_FILE"
    sudo -u "$CURRENT_USER" git -c credential.helper="store --file=$CRED_FILE" clone -b "$GIT_BRANCH" "$CLEAN_GIT_URL" "$APP_DIR" <&3 || GIT_CLONE_STATUS=$?
    rm -f "$CRED_FILE"
  else
    sudo -u "$CURRENT_USER" git clone -b "$GIT_BRANCH" "$GIT_REPO_URL" "$APP_DIR" <&3 || GIT_CLONE_STATUS=$?
  fi
  if [ $GIT_CLONE_STATUS -ne 0 ]; then
    log_error "Failed to clone repository. Verify the URL, branch ('$GIT_BRANCH'), and token."
    exit 1
  fi
  TRACK_APP_DIR_CREATED=true
else
  log_info "Directory $APP_DIR already exists. Pulling latest $GIT_BRANCH..."
  cd "$APP_DIR"
  sudo -u "$CURRENT_USER" git checkout "$GIT_BRANCH" || true
  sudo -u "$CURRENT_USER" git pull origin "$GIT_BRANCH" || true
fi

cd "$APP_DIR"

# Write .env file
log_info "Writing .env configuration..."
cat > "$APP_DIR/.env" <<ENVEOF
# Application Configuration
PORT=$APP_PORT
NODE_ENV="PROD"
ENVEOF

if [ "$SKIP_POSTGRES" = false ]; then
  cat >> "$APP_DIR/.env" <<ENVEOF

# ${DB_LABEL:-Database} Configuration
DB_HOST="localhost"
DB_PORT=$DB_PORT
DB_NAME="$DB_NAME"
DB_USER="$DB_USER"
DB_PASS="$DB_PASS"
ENVEOF
fi

if [ "$SKIP_REDIS" = false ]; then
  cat >> "$APP_DIR/.env" <<ENVEOF

# Redis Configuration
REDIS_HOST="127.0.0.1"
REDIS_PORT="$REDIS_PORT"
$([ -n "$REDIS_PASS" ] && echo "REDIS_PASSWORD=\"$REDIS_PASS\"" || echo "# REDIS_PASSWORD=")
ENVEOF
fi

if [ -n "$EXTRA_ENV_CONTENT" ]; then
  printf '\n# Additional Environment Variables\n%s' "$EXTRA_ENV_CONTENT" >> "$APP_DIR/.env"
fi
chmod 600 "$APP_DIR/.env"
chown "$CURRENT_USER:$CURRENT_USER" "$APP_DIR/.env"
log_success ".env configuration saved securely at $APP_DIR/.env"

if [ -f "package.json" ]; then
  # Install dependencies
  log_info "Installing application dependencies..."
  sudo -u "$CURRENT_USER" env HOME="$USER_HOME" PATH="$NODE_BIN_DIR:$PATH" npm install --prefer-offline --no-audit --no-fund

  # Build TypeScript / Project if configured
  if grep -q '"build":' package.json; then
    log_info "Running project build script (npm run build)..."
    sudo -u "$CURRENT_USER" env HOME="$USER_HOME" PATH="$NODE_BIN_DIR:$PATH" npm run build || true
  elif [ -f "tsconfig.json" ] && [ ! -d "dist" ]; then
    log_info "Building TypeScript project (npx tsc)..."
    sudo -u "$CURRENT_USER" env HOME="$USER_HOME" PATH="$NODE_BIN_DIR:$PATH" npx tsc || true
  fi

  # Create credentials dir if needed
  mkdir -p "$APP_DIR/credentials" "$APP_DIR/log"
  chown -R "$CURRENT_USER:$CURRENT_USER" "$APP_DIR"

  # Launch or reload with PM2 as the standard user (do not inject shell env; app reads .env)
  log_info "Starting application with PM2 Cluster Mode..."
  sudo -u "$CURRENT_USER" env HOME="$USER_HOME" PATH="$NODE_BIN_DIR:$PATH" bash <<EOF
cd "$APP_DIR"
if [ -f "ecosystem.config.js" ]; then
  pm2 reload ecosystem.config.js || pm2 start ecosystem.config.js
elif [ -f "dist/server.js" ]; then
  pm2 start dist/server.js --name "server" -i 2 --kill-timeout 5000 || pm2 reload server
elif [ -f "dist/index.js" ]; then
  pm2 start dist/index.js --name "server" -i 2 --kill-timeout 5000 || pm2 reload server
elif [ -f "server.js" ]; then
  pm2 start server.js --name "server" -i 2 --kill-timeout 5000 || pm2 reload server
elif [ -f "index.js" ]; then
  pm2 start index.js --name "server" -i 2 --kill-timeout 5000 || pm2 reload server
else
  pm2 start npm --name "server" -- start || true
fi
pm2 save || true
EOF

  log_success "PM2 application cluster launched."
  TRACK_PM2_STARTED=true
else
  log_warn "No package.json found in $APP_DIR — skipping npm install, build, and PM2 launch."
fi

# ==============================================================================
# STEP 8: CONFIGURE NGINX & SSL
# ==============================================================================
log_info "Step 7/8: Configuring Nginx reverse proxy..."

NGINX_CONF="/etc/nginx/sites-available/$DOMAIN_NAME"

cat > "$NGINX_CONF" <<'EOF'
# Upstream to Node.js backend
upstream node_backend {
    server 127.0.0.1:APP_PORT_PLACEHOLDER;
    keepalive 64;
}

server {
    listen 80;
    listen [::]:80;
    server_name DOMAIN_NAME_PLACEHOLDER;

    # Maximum file upload size
    client_max_body_size 100M;
    client_body_buffer_size 128k;

    # Gzip Compression
    gzip on;
    gzip_comp_level 5;
    gzip_min_length 256;
    gzip_proxied any;
    gzip_vary on;
    gzip_types
        application/javascript
        application/json
        application/x-javascript
        application/xml
        text/css
        text/javascript
        text/plain
        text/xml;

    # Security Headers
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    # Drop bot scanner probes safely without matching API routes
    location ~* "[.](php|aspx?|jsp|cgi|sh|env|git|bak|sql)$" {
        access_log off;
        log_not_found off;
        return 444;
    }

    # Reverse proxy to Node.js / Socket.io
    location / {
        proxy_pass http://node_backend;
        proxy_http_version 1.1;

        # WebSocket & HTTP/1.1 headers
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $http_connection;

        # Standard proxy headers
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;

        # Timeouts for streaming & long polling
        proxy_connect_timeout 60s;
        proxy_send_timeout 60s;
        proxy_read_timeout 60s;

        proxy_buffering off;
    }
}
EOF

# Replace placeholders
sed -i "s/APP_PORT_PLACEHOLDER/$APP_PORT/g" "$NGINX_CONF"
sed -i "s/DOMAIN_NAME_PLACEHOLDER/$DOMAIN_NAME/g" "$NGINX_CONF"

# Enable site
ln -sf "$NGINX_CONF" "/etc/nginx/sites-enabled/$DOMAIN_NAME"
rm -f /etc/nginx/sites-enabled/default
TRACK_NGINX_CONF_CREATED=true

# Test and reload Nginx
nginx -t
systemctl reload nginx || systemctl restart nginx
log_success "Nginx reverse proxy configured for $DOMAIN_NAME on port $APP_PORT."

# Setup SSL with Let's Encrypt Certbot (skip if certificate already exists)
log_info "Step 8/8: Checking Let's Encrypt SSL certificate..."
if [ -f "/etc/letsencrypt/live/$DOMAIN_NAME/fullchain.pem" ]; then
  log_info "SSL certificate for $DOMAIN_NAME already exists. Skipping Certbot issuance."
else
  certbot --nginx -d "$DOMAIN_NAME" --non-interactive --agree-tos -m "$SSL_EMAIL" --redirect || {
    log_warn "Certbot automated issuance failed. Please ensure DNS A-record for $DOMAIN_NAME points to this server IP."
    log_warn "You can run 'certbot --nginx -d $DOMAIN_NAME' manually once DNS propagates."
  }
fi

# Setup automated SSL renewal test
systemctl enable certbot.timer 2>/dev/null || true
systemctl start certbot.timer 2>/dev/null || true

# ==============================================================================
# STEP 9: UFW FIREWALL & SECURITY
# ==============================================================================
log_info "Configuring UFW Firewall & Fail2ban..."
ufw default deny incoming
ufw default allow outgoing
ufw allow OpenSSH || ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp

if [ "$SKIP_POSTGRES" = false ] && [[ "$ALLOW_PG_REMOTE" =~ ^[Yy]$ ]]; then
  if [ "$PG_CLIENT_IP" = "0.0.0.0/0" ]; then
    ufw allow "${DB_PORT}/tcp"
    log_info "UFW: Port ${DB_PORT} opened for remote ${DB_LABEL:-Database} access (all IPs)."
  else
    ufw allow from "$SPECIFIC_IP" to any port "$DB_PORT" proto tcp
    log_info "UFW: Port ${DB_PORT} opened for ${DB_LABEL:-Database} specifically from $SPECIFIC_IP."
  fi
fi

if ufw status 2>/dev/null | grep -q "Status: active"; then
  log_info "UFW Firewall is already active (rules updated)."
else
  ufw --force enable
fi

# Configure Fail2ban
if ! command -v fail2ban-client >/dev/null 2>&1; then
  log_info "Installing Fail2ban..."
  apt-get update -y
  apt-get install -y fail2ban
fi

if [ ! -f /etc/fail2ban/filter.d/nginx-bad-request.conf ]; then
  cat > /etc/fail2ban/filter.d/nginx-bad-request.conf <<'EOF'
[Definition]
failregex = ^<HOST> - .* "(GET|POST|HEAD|PUT|DELETE|OPTIONS|PATCH) .* HTTP/.*" (400|403|404|444) .*$
ignoreregex =
EOF
fi

mkdir -p /var/log/nginx
touch /var/log/nginx/access.log

log_info "Configuring /etc/fail2ban/jail.local..."
cat > /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
bantime = 86400
findtime = 60
maxretry = 30
backend = auto
banaction = iptables-multiport

[nginx-botsearch]
enabled = true
port = http,https
filter = nginx-botsearch
logpath = /var/log/nginx/access.log
maxretry = 4
findtime = 60
bantime = 86400

[nginx-bad-request]
enabled = true
port = http,https
filter = nginx-bad-request
logpath = /var/log/nginx/access.log
maxretry = 30
findtime = 60
bantime = 86400
EOF

systemctl enable fail2ban
systemctl restart fail2ban
log_success "UFW Firewall & Fail2ban active."

# Clear trap so normal successful completion does not trigger error cleanup
trap - EXIT INT TERM ERR

# ==============================================================================
# COMPLETION SUMMARY
# ==============================================================================
END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))
SERVER_IP=$(curl -s --max-time 4 https://ifconfig.me || curl -s --max-time 4 https://api.ipify.org || hostname -I 2>/dev/null | awk '{print $1}' || echo "YOUR_SERVER_IP")

clear 2>/dev/null || true
echo -e "${GREEN}${BOLD}"
echo "======================================================================"
echo "          🎉 SERVER PRODUCTION SETUP COMPLETED SUCCESSFULLY!          "
echo "======================================================================"
echo -e "${NC}"
echo -e "⏱️ Total Installation Time: ${CYAN}$((DURATION / 60))m $((DURATION % 60))s${NC}\n"

echo -e "${BOLD}🌐 Web Services:${NC}"
echo -e "  Domain URL:           ${GREEN}https://$DOMAIN_NAME${NC}"
echo -e "  Server Public IP:     ${CYAN}$SERVER_IP${NC}"
echo -e "  Local App Port:       ${CYAN}http://127.0.0.1:$APP_PORT${NC}"
echo -e "  Application Path:     ${CYAN}$APP_DIR${NC}"
echo -e "  SSL Auto-Renew:       ${GREEN}Enabled (Certbot Systemd Timer)${NC}"

if [ "$SKIP_POSTGRES" = true ]; then
  echo -e "\n${BOLD}🗄️ Database:${NC}             ${YELLOW}SKIPPED${NC}"
else
  DB_URI_SCHEME="postgresql"
  [ "$DB_TYPE" = "mysql" ] && DB_URI_SCHEME="mysql"
  echo -e "\n${BOLD}🗄️ ${DB_LABEL:-Database} Credentials (Local Machine / DBeaver / Workbench):${NC}"
  echo -e "  Host / IP:            ${GREEN}$SERVER_IP${NC}"
  echo -e "  Port:                 ${CYAN}$DB_PORT${NC}"
  echo -e "  Database Name:        ${CYAN}$DB_NAME${NC}"
  echo -e "  Database User:        ${CYAN}$DB_USER${NC}"
  echo -e "  Database Password:    ${YELLOW}$DB_PASS${NC}"
  echo -e "  Remote Access:        ${GREEN}${ALLOW_PG_REMOTE:-Y} (Allowed: $PG_CLIENT_IP)${NC}"
  echo -e "  Connection URI:       ${CYAN}${DB_URI_SCHEME}://$DB_USER:$DB_PASS@$SERVER_IP:$DB_PORT/$DB_NAME${NC}"
fi

if [ "$SKIP_REDIS" = true ]; then
  echo -e "\n${BOLD}⚡ Redis Cache:${NC}          ${YELLOW}SKIPPED${NC}"
else
  echo -e "\n${BOLD}⚡ Redis Cache:${NC}"
  echo -e "  Redis Host:           ${CYAN}127.0.0.1:$REDIS_PORT (Internal only)${NC}"
  if [ -n "$REDIS_PASS" ]; then
    echo -e "  Redis Password:       ${YELLOW}$REDIS_PASS${NC}"
  else
    echo -e "  Redis Password:       ${CYAN}(None / Localhost only)${NC}"
  fi
fi

echo -e "\n${BOLD}🛡️ Security Status:${NC}"
echo -e "  UFW Firewall:         ${GREEN}Active (SSH 22, HTTP 80, HTTPS 443$([ "$SKIP_POSTGRES" = false ] && [[ "$ALLOW_PG_REMOTE" =~ ^[Yy]$ ]] && echo ", ${DB_LABEL:-DB} $DB_PORT"))${NC}"
echo -e "  Fail2ban:             ${GREEN}Active (Brute-force protection)${NC}"
echo -e "  Swap Memory:          ${GREEN}2GB Virtual RAM Active${NC}"

echo -e "\n${BOLD}🛠️ Useful Server Management Commands:${NC}"
echo -e "  View Live Logs:       ${CYAN}pm2 logs${NC}"
echo -e "  Restart App:          ${CYAN}pm2 reload ecosystem.config.js${NC}"
echo -e "  Check PM2 Status:     ${CYAN}pm2 status${NC}"
echo -e "  Check Nginx Status:   ${CYAN}sudo systemctl status nginx${NC}"
if [ "$SKIP_POSTGRES" = false ]; then
  if [ "$DB_TYPE" = "mysql" ]; then
    echo -e "  Check MySQL:          ${CYAN}sudo systemctl status mysql${NC}"
  else
    echo -e "  Check Postgres:       ${CYAN}sudo systemctl status postgresql${NC}"
  fi
fi
echo -e "  Check Redis:          ${CYAN}sudo systemctl status redis-server${NC}"
echo -e "  Check Memory/Disk:    ${CYAN}free -h && df -h /${NC}"
echo -e "\n======================================================================\n"
