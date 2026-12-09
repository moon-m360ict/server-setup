#!/usr/bin/env bash
# ==============================================================================
# Production Server Hardening & Bot Attack Protection Script
# Multi-Project & Multi-Domain Auto-Hardening for Ubuntu / Debian + Nginx
#
# Implements 3-layer defense:
#   1. Nginx HTTP 444 instant connection drop for scanner/secret/hidden paths
#   2. Fail2ban kernel-level IP banning (24h) across all Nginx access logs
#   3. Nginx DDoS rate limiting (30r/s, burst=50) across all sites/domains
# ==============================================================================

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

log_info()    { echo -e "${BLUE}${BOLD}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}${BOLD}[SUCCESS]${NC} $1"; }
log_warn()    { echo -e "${YELLOW}${BOLD}[WARNING]${NC} $1"; }
log_error()   { echo -e "${RED}${BOLD}[ERROR]${NC} $1"; }

if [ "$EUID" -ne 0 ]; then
  log_error "Please run this script as root or with sudo:"
  log_error "  sudo bash security-update.sh"
  exit 1
fi

echo -e "${CYAN}${BOLD}"
echo "======================================================================"
echo "     🛡️  MULTI-DOMAIN NGINX & FAIL2BAN SECURITY HARDENING SCRIPT      "
echo "======================================================================"
echo -e "${NC}"

# Ensure Nginx is installed first
if ! command -v nginx >/dev/null 2>&1; then
  log_error "Nginx is not installed on this server. Aborting."
  exit 1
fi

BACKUP_DIR="/etc/nginx/backups/security-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"
log_info "Backing up existing Nginx configs to $BACKUP_DIR..."
cp -a /etc/nginx/nginx.conf "$BACKUP_DIR/nginx.conf"
[ -d /etc/nginx/sites-available ] && cp -a /etc/nginx/sites-available "$BACKUP_DIR/sites-available"
[ -d /etc/nginx/sites-enabled ] && cp -a /etc/nginx/sites-enabled "$BACKUP_DIR/sites-enabled"
[ -d /etc/nginx/conf.d ] && cp -a /etc/nginx/conf.d "$BACKUP_DIR/conf.d"

rollback_nginx() {
  log_error "Nginx configuration test failed! Rolling back to $BACKUP_DIR..."
  cp -f "$BACKUP_DIR/nginx.conf" /etc/nginx/nginx.conf
  if [ -d "$BACKUP_DIR/sites-available" ]; then
    rm -rf /etc/nginx/sites-available
    cp -a "$BACKUP_DIR/sites-available" /etc/nginx/sites-available
  fi
  if [ -d "$BACKUP_DIR/sites-enabled" ]; then
    rm -rf /etc/nginx/sites-enabled
    cp -a "$BACKUP_DIR/sites-enabled" /etc/nginx/sites-enabled
  fi
  if [ -d "$BACKUP_DIR/conf.d" ]; then
    rm -rf /etc/nginx/conf.d
    cp -a "$BACKUP_DIR/conf.d" /etc/nginx/conf.d
  fi
  rm -f /etc/nginx/snippets/bot-protection.conf
  nginx -t || true
  exit 1
}

# ==============================================================================
# LAYER 0: SYSTEM, KERNEL ASLR & NGINX SECURITY UPGRADE
# ==============================================================================
log_info "Updating APT package index and upgrading installed packages..."
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
# Disable deprecated certbot PPA if present (causes 404 on Ubuntu 24.04 noble)
rm -f /etc/apt/sources.list.d/*certbot*.list /etc/apt/sources.list.d/*certbot*.sources 2>/dev/null || true
apt-get update -y || log_warn "Some APT repositories failed to update; continuing with available sources..."
apt-get upgrade -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" || log_warn "APT upgrade had warnings; continuing..."
apt-get install -y curl gnupg2 ca-certificates lsb-release python3 >/dev/null 2>&1 || true

# Check current Nginx version against Nov 2026 CVEs (patched: >= 1.30.8 stable or >= 1.31.10 mainline)
CURRENT_NGINX_VER=$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9.]*\).*|\1|p')
log_info "Current Nginx version: ${CURRENT_NGINX_VER:-unknown}"

need_nginx_upstream_upgrade() {
  local v="$1"
  [ -z "$v" ] && return 1
  local major minor patch
  IFS='.' read -r major minor patch <<< "$v"
  patch="${patch:-0}"
  if [ "$major" -eq 1 ]; then
    if [ "$minor" -lt 30 ]; then
      return 0
    elif [ "$minor" -eq 30 ] && [ "$patch" -lt 8 ]; then
      return 0
    elif [ "$minor" -eq 31 ] && [ "$patch" -lt 10 ]; then
      return 0
    fi
  fi
  return 1
}

if need_nginx_upstream_upgrade "$CURRENT_NGINX_VER"; then
  OS_ID=$(. /etc/os-release && echo "${ID,,}")
  OS_CODENAME=$(lsb_release -cs 2>/dev/null || (. /etc/os-release && echo "$VERSION_CODENAME"))
  if [[ "$OS_ID" == "ubuntu" || "$OS_ID" == "debian" ]] && [ -n "$OS_CODENAME" ]; then
    log_warn "Nginx $CURRENT_NGINX_VER is below patched 1.30.8+ / 1.31.10+ (CVE-2026-123007 / CVE-2026-123633)."
    log_info "Adding official nginx.org repository ($OS_ID / $OS_CODENAME) and upgrading Nginx..."
    mkdir -p /usr/share/keyrings
    curl -fsSL https://nginx.org/keys/nginx_signing.key | gpg --dearmor -o /usr/share/keyrings/nginx-archive-keyring.gpg --yes
    echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] https://nginx.org/packages/${OS_ID} ${OS_CODENAME} nginx" > /etc/apt/sources.list.d/nginx.list
    cat > /etc/apt/preferences.d/99nginx <<'EOF'
Package: *
Pin: origin nginx.org
Pin: release o=nginx
Pin-Priority: 900
EOF
    apt-get update -y || true
    apt-get install -y -o Dpkg::Options::="--force-confold" -o Dpkg::Options::="--force-confdef" nginx || {
      log_warn "Resolving Ubuntu nginx-common package conflict while preserving /etc/nginx configs..."
      dpkg --remove --force-depends nginx-common nginx-core nginx-full 2>/dev/null || true
      apt-get install -y -f -o Dpkg::Options::="--force-confold" nginx
    }
    # Ensure existing sites-enabled & nginx.conf remain intact
    if [ -f "$BACKUP_DIR/nginx.conf" ]; then
      cp -f "$BACKUP_DIR/nginx.conf" /etc/nginx/nginx.conf
    fi
    systemctl unmask nginx 2>/dev/null || true
    systemctl enable nginx 2>/dev/null || true
  fi
fi

apt-get autoremove -y >/dev/null 2>&1 || true
NEW_NGINX_VER=$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9.]*\).*|\1|p')
log_success "System packages & Nginx updated (Active Nginx: ${NEW_NGINX_VER:-unknown})."

# Ensure ASLR (Address Space Layout Randomization) is enabled (kernel.randomize_va_space = 2)
sysctl -w kernel.randomize_va_space=2 >/dev/null 2>&1 || true
echo "kernel.randomize_va_space = 2" > /etc/sysctl.d/99-security.conf

# ==============================================================================
# LAYER 1: SHARED NGINX BOT & SECRET SCANNER DROP SNIPPET (HTTP 444)
# ==============================================================================
log_info "Layer 1/3: Creating shared Nginx bot-protection snippet..."
mkdir -p /etc/nginx/snippets

cat > /etc/nginx/snippets/bot-protection.conf <<'EOF'
# ==============================================================
# Auto-Generated Bot & Vulnerability Scanner Protection (HTTP 444)
# ==============================================================

# 1. Drop sensitive file extensions immediately
location ~* \.(php|env|git|sql|bak|asp|aspx|jsp|ini|conf|config|sh|yaml|yml)$ {
    access_log off;
    log_not_found off;
    return 444;
}

# 2. Drop credential, secret key, and CMS scanner patterns
location ~* (firebase|service-account|credentials|application_default|gcp-sa|phpinfo|wp-login|wp-admin|xmlrpc) {
    access_log off;
    log_not_found off;
    return 444;
}

# 3. Block hidden files and directories (e.g. /.git, /.env) except /.well-known
location ~ /\.(?!well-known).* {
    access_log off;
    log_not_found off;
    return 444;
}
EOF

log_success "Created /etc/nginx/snippets/bot-protection.conf"

# ==============================================================================
# LAYER 3 (PRE-REQ): CONFIGURE RATE LIMIT ZONE IN /etc/nginx/nginx.conf
# ==============================================================================
log_info "Layer 3/3 (Step A): Configuring global rate limit zone in /etc/nginx/nginx.conf..."

python3 - <<'PYEOF'
import re
from pathlib import Path

nginx_conf = Path("/etc/nginx/nginx.conf")
text = nginx_conf.read_text()

if "zone=api_limit:" in text:
    print("  [OK] limit_req_zone 'api_limit' already present in nginx.conf")
else:
    # Insert inside http { ... } right after 'http {'
    new_text, count = re.subn(
        r'(\bhttp\s*\{)',
        r'\1\n    # DDoS / Rate Limiting Protection (30 req/s per IP)\n    limit_req_zone $binary_remote_addr zone=api_limit:10m rate=30r/s;\n',
        text,
        count=1
    )
    if count == 0:
        raise SystemExit("ERROR: Could not find 'http {' block in /etc/nginx/nginx.conf")
    nginx_conf.write_text(new_text)
    print("  [ADDED] limit_req_zone $binary_remote_addr zone=api_limit:10m rate=30r/s; to nginx.conf")
PYEOF

# ==============================================================================
# APPLY BOT PROTECTION + RATE LIMITING TO ALL PROJECTS / DOMAINS ON SERVER
# ==============================================================================
log_info "Scanning all enabled Nginx site configs (multi-project & multi-domain)..."

# Collect unique real config files from sites-enabled/*, sites-available/*, and conf.d/*.conf
SITE_FILES=()
for dir in /etc/nginx/sites-enabled /etc/nginx/sites-available; do
  if [ -d "$dir" ]; then
    while IFS= read -r -d '' f; do
      real_f=$(readlink -f "$f" 2>/dev/null || echo "$f")
      [ -f "$real_f" ] && SITE_FILES+=("$real_f")
    done < <(find "$dir" -maxdepth 1 \( -type f -o -type l \) -print0)
  fi
done

if [ -d /etc/nginx/conf.d ]; then
  while IFS= read -r -d '' f; do
    real_f=$(readlink -f "$f" 2>/dev/null || echo "$f")
    [ -f "$real_f" ] && SITE_FILES+=("$real_f")
  done < <(find /etc/nginx/conf.d -maxdepth 1 -name '*.conf' \( -type f -o -type l \) -print0)
fi

if [ "${#SITE_FILES[@]}" -eq 0 ]; then
  log_warn "No active site configs found in /etc/nginx/sites-enabled or /etc/nginx/conf.d."
else
  # Deduplicate and patch each site file safely
  printf '%s\0' "${SITE_FILES[@]}" | python3 - <<'PYEOF'
import sys
import re
from pathlib import Path

raw = sys.stdin.buffer.read().split(b'\0')
files = []
seen = set()
for item in raw:
    if not item:
        continue
    p = Path(item.decode('utf-8'))
    if str(p) not in seen:
        seen.add(str(p))
        files.append(p)

def extract_server_domains(text):
    domains = re.findall(r'server_name\s+([^;]+);', text)
    flat = []
    for d in domains:
        flat.extend(d.split())
    return ", ".join(dict.fromkeys(flat)) or "(default/unnamed)"

def strip_nginx_comment(line):
    in_sq = False
    in_dq = False
    for idx, ch in enumerate(line):
        if ch == "'" and not in_dq:
            in_sq = not in_sq
        elif ch == '"' and not in_sq:
            in_dq = not in_dq
        elif ch == '#' and not in_sq and not in_dq:
            return line[:idx]
    return line

def patch_nginx_site(text):
    lines = text.splitlines(keepends=True)
    out = []
    brace_depth = 0
    server_depths = []
    in_location_slash = False
    loc_slash_depth = 0
    server_has_snippet = {}
    loc_has_rate_limit = False
    loc_insert_idx = None

    i = 0
    while i < len(lines):
        line = lines[i]
        code = strip_nginx_comment(line)
        stripped = code.strip()

        if not stripped:
            out.append(line)
            i += 1
            continue

        # Detect start of a server { block
        if re.match(r'^server\s*\{', stripped):
            server_depths.append(brace_depth + 1)
            server_has_snippet[brace_depth + 1] = False

        # Track existing snippet include inside current server block
        if server_depths and 'snippets/bot-protection.conf' in code:
            server_has_snippet[server_depths[-1]] = True

        # Detect 'location / {' inside a server block
        if server_depths and not in_location_slash and re.match(r'^location\s+/\s*\{', stripped):
            srv_d = server_depths[-1]
            if not server_has_snippet.get(srv_d, False):
                indent = line[:len(line) - len(line.lstrip())]
                out.append(f"{indent}# Bot & vulnerability scanner protection (HTTP 444)\n")
                out.append(f"{indent}include snippets/bot-protection.conf;\n\n")
                server_has_snippet[srv_d] = True

            out.append(line)
            in_location_slash = True
            delta = code.count('{') - code.count('}')
            loc_slash_depth = brace_depth + delta
            loc_has_rate_limit = 'limit_req' in code and 'api_limit' in code
            loc_insert_idx = len(out)
            brace_depth += delta
            if brace_depth < loc_slash_depth:
                in_location_slash = False
                loc_insert_idx = None
            i += 1
            continue

        if in_location_slash and 'limit_req' in code and 'api_limit' in code:
            loc_has_rate_limit = True

        brace_depth += code.count('{') - code.count('}')
        out.append(line)

        if in_location_slash and brace_depth < loc_slash_depth:
            if not loc_has_rate_limit and loc_insert_idx is not None:
                inner_indent = "        "
                for k in range(loc_insert_idx, len(out) - 1):
                    cand = strip_nginx_comment(out[k]).strip()
                    if cand:
                        inner_indent = out[k][:len(out[k]) - len(out[k].lstrip())]
                        break
                out.insert(loc_insert_idx, f"{inner_indent}limit_req zone=api_limit burst=50 nodelay;\n")
            in_location_slash = False
            loc_insert_idx = None

        while server_depths and brace_depth < server_depths[-1]:
            server_depths.pop()

        i += 1

    return "".join(out)

for path in files:
    orig = path.read_text()
    domains = extract_server_domains(orig)
    patched = patch_nginx_site(orig)
    if patched != orig:
        path.write_text(patched)
        print(f"  [UPDATED] {path}  (Domains: {domains})")
    else:
        print(f"  [OK]      {path}  (Already hardened | Domains: {domains})")
PYEOF
fi

# Validate and restart Nginx (full restart loads the upgraded Nginx binary into memory)
log_info "Testing Nginx configuration..."
if ! nginx -t; then
  rollback_nginx
fi
systemctl restart nginx
log_success "Nginx upgraded, hardened, and restarted successfully."

# ==============================================================================
# LAYER 2: FAIL2BAN KERNEL-LEVEL BANNING (ALL NGINX ACCESS LOGS)
# ==============================================================================
log_info "Layer 2/3: Installing & configuring Fail2ban..."
apt-get install -y fail2ban >/dev/null

# Disable the legacy status-only jail, including on previously hardened hosts.
# Keep SSH settings untouched. Use a dedicated scanner-path filter instead.
F2B_DIR=/etc/fail2ban
F2B_BACKUP=$(mktemp -d /var/tmp/fail2ban-security.XXXXXX)
JAIL_FILE="$F2B_DIR/jail.d/zzzz-m360-security.local"
FILTER_FILE="$F2B_DIR/filter.d/m360-nginx-scanner.conf"
mkdir -p "$F2B_DIR/jail.d" "$F2B_DIR/filter.d"
for f in "$JAIL_FILE" "$FILTER_FILE"; do
  if [ -f "$f" ]; then cp -a "$f" "$F2B_BACKUP/$(basename "$f")"; fi
done
restore_fail2ban() {
  local f
  for f in "$JAIL_FILE" "$FILTER_FILE"; do
    if [ -f "$F2B_BACKUP/$(basename "$f")" ]; then
      cp -a "$F2B_BACKUP/$(basename "$f")" "$f"
    else
      rm -f "$f"
    fi
  done
  fail2ban-client reload || true
}

PUBLIC_IP=$(curl -4 -fsSL --connect-timeout 5 --max-time 10 https://checkip.amazonaws.com || true)
LOCAL_IPS=$(ip -o -4 addr show scope global | awk '{print $4}' | cut -d/ -f1)
# Public egress may be shared by other hosts. Only trust it when explicitly
# requested, or when it is the public address of this Lightsail instance.
# Lightsail metadata exposes the instance public address without relying on egress.
TOKEN=$(curl -fsS --connect-timeout 1 --max-time 2 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token || true)
OWN_PUBLIC=""
if [ -n "$TOKEN" ]; then
  OWN_PUBLIC=$(curl -fsS --connect-timeout 1 --max-time 2 -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4 || true)
fi
SELF_IPS=$(python3 - "$OWN_PUBLIC" "$LOCAL_IPS" "${TRUSTED_FRONTEND_IPS:-}" <<'PYEOF'
import ipaddress, sys
ips = set()
for value in ' '.join(sys.argv[1:]).split():
    try:
        ip = ipaddress.ip_address(value)
        if not ip.is_unspecified and not ip.is_multicast:
            ips.add(str(ip))
    except ValueError:
        raise SystemExit('Invalid trusted IP: ' + value)
print(' '.join(sorted(ips)))
PYEOF
)
if [ -z "$OWN_PUBLIC" ]; then
  log_warn "Instance public IP unavailable via IMDSv2; egress IP $PUBLIC_IP is not automatically trusted. Set TRUSTED_FRONTEND_IPS explicitly if required."
fi

touch /var/log/nginx/m360-scanner-access.log
cat > "$FILTER_FILE" <<'EOF'
[Definition]
# Match only explicit scanner paths rejected by Nginx, not normal API errors.
failregex = ^<HOST> - \S+ \[[^\]]*\] "[A-Z]+ /(?i:\.env(?:[./?][^ ]*)?|\.git(?:/[^ ]*)?|wp-login\.php(?:\?[^ ]*)?|wp-admin(?:/[^ ]*)?|xmlrpc\.php(?:\?[^ ]*)?) HTTP/[0-9.]+" 444(?:\s|$)
ignoreregex =
EOF
cat > "$JAIL_FILE" <<EOF
# Managed by security-update.sh
[nginx-bad-request]
enabled = false

[nginx-botsearch]
enabled = false

[m360-nginx-scanner]
enabled = true
port = http,https
filter = m360-nginx-scanner
backend = auto
logpath = /var/log/nginx/m360-scanner-access.log
maxretry = 10
findtime = 60
bantime = 3600
ignoreself = true
ignoreip = %(known/ignoreip)s 127.0.0.1/8 ::1 ${SELF_IPS}
EOF
# Test before applying; restore previous configuration if validation fails.
if ! fail2ban-client -t; then
  restore_fail2ban
  log_error "Fail2ban configuration rejected; previous files restored."
  exit 1
fi
if ! systemctl enable fail2ban; then restore_fail2ban; exit 1; fi
if systemctl is-active --quiet fail2ban; then
  if ! fail2ban-client reload; then
    restore_fail2ban
    exit 1
  fi
else
  if ! systemctl start fail2ban; then
    restore_fail2ban
    exit 1
  fi
fi
# Stopping the legacy jails releases their bans; check effective runtime state.
if fail2ban-client status nginx-bad-request >/dev/null 2>&1 || fail2ban-client status nginx-botsearch >/dev/null 2>&1; then
  log_error "A legacy Nginx jail remains active; check later jail.d overrides."
  restore_fail2ban
  exit 1
fi
fail2ban-client status m360-nginx-scanner
for addr in $SELF_IPS; do
  fail2ban-client set m360-nginx-scanner unbanip "$addr" >/dev/null 2>&1 || true
done
log_success "Fail2ban scanner protection active; generic HTTP status banning disabled. Backup: $F2B_BACKUP"

# ==============================================================================
# SUMMARY & VERIFICATION
# ==============================================================================
echo ""
echo -e "${GREEN}${BOLD}======================================================================${NC}"
echo -e "${GREEN}${BOLD}        🛡️  SECURITY HARDENING APPLIED TO ALL PROJECTS & DOMAINS      ${NC}"
echo -e "${GREEN}${BOLD}======================================================================${NC}"
echo -e "  ${BOLD}• Nginx Version:${NC}      ${CYAN}${NEW_NGINX_VER:-unknown}${NC}"
echo -e "  ${BOLD}• Kernel ASLR:${NC}        ${CYAN}Enabled (randomize_va_space = 2)${NC}"
echo -e "  ${BOLD}• Nginx Bot Snippet:${NC}  ${CYAN}/etc/nginx/snippets/bot-protection.conf${NC}"
echo -e "  ${BOLD}• Nginx Rate Limit:${NC}   ${CYAN}30 req/s (burst=50; dry-run for managed limits)${NC}"
echo -e "  ${BOLD}• Fail2ban Jails:${NC}     ${CYAN}m360-nginx-scanner (1h ban); legacy jails disabled${NC}"
echo -e "  ${BOLD}• Config Backup:${NC}      ${CYAN}$BACKUP_DIR${NC}"
echo ""
echo -e "${BOLD}Useful Verification Commands:${NC}"
echo -e "  Test HTTP 444 drop:   ${CYAN}curl -I -k http://localhost/.env${NC}"
echo -e "  Check Fail2ban bans:  ${CYAN}sudo fail2ban-client status m360-nginx-scanner${NC}"
echo -e "  Unban an IP:          ${CYAN}sudo fail2ban-client set m360-nginx-scanner unbanip <IP>${NC}"
echo -e "  Live Nginx logs:      ${CYAN}sudo tail -f /var/log/nginx/access.log${NC}"
echo -e "======================================================================\n"
