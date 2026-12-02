
    
  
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
maxretry = 5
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
