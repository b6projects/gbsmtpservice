#!/usr/bin/env bash
# Add a new mail domain to an environment (interactive).
#
#   sudo bash scripts/add-domain.sh prd
#
# Asks for the domain and the mailbox names (without the domain), shows a preview, and
# waits for your confirmation. Then it appends to config/<env>/mailboxes.txt and aliases.txt
# and runs scripts/setup.sh (accounts, DKIM key, DNS records).
#
# Existing domains and mailboxes are not touched: the script only APPENDS, refuses a domain
# that is already served, restores both files if validation fails, and setup.sh never changes
# an existing mailbox or password.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_env "${1:-}"
require_root
[[ -t 0 ]] || die "This script is interactive — run it from a terminal"

echo
log "Add a new domain to ${C_GRN}${ENV^^}${C_RST} (mail host: $MAIL_HOSTNAME)"
echo "    Domains already served: $(domains | paste -sd' ' -)"
echo

# ---------------------------------------------------------------- 1. domain
while true; do
  read -rp "1. Enter the domain name (e.g. example.com): " DOM_IN
  DOMAIN="$(printf '%s' "${DOM_IN,,}" | tr -d '[:space:]')"
  if [[ ! "$DOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
    warn "Not a valid domain: $DOM_IN"
  elif domains | grep -qxF "$DOMAIN"; then
    warn "$DOMAIN is already served by ${ENV^^} — use scripts/add-mailbox.sh to add mailboxes to it"
  else
    break
  fi
done

# ---------------------------------------------------------------- 2. mailboxes
while true; do
  read -rp "2. Enter the mail ids to create, comma separated, WITHOUT the domain (e.g. no-reply,support,info): " USERS_IN
  USERS=(); EMAILS=(); bad=0
  IFS=',' read -ra raw <<<"$USERS_IN"
  for u in "${raw[@]}"; do
    u="$(printf '%s' "${u,,}" | tr -d '[:space:]')"
    [[ -n "$u" ]] || continue
    if [[ "$u" == *@* ]]; then warn "Give the name only, without @domain: $u"; bad=1; continue; fi
    if ! is_valid_email "$u@$DOMAIN"; then warn "Not a valid address: $u@$DOMAIN"; bad=1; continue; fi
    [[ " ${USERS[*]:-} " == *" $u "* ]] && continue   # duplicate in the input
    USERS+=("$u"); EMAILS+=("$u@$DOMAIN")
  done
  [[ $bad -eq 0 && ${#USERS[@]} -gt 0 ]] && break
  [[ ${#USERS[@]} -gt 0 ]] || warn "No mailboxes entered"
done

# Role aliases go to the first mailbox; skip a role that is itself a mailbox
ALIAS_LINES=()
for role in postmaster abuse dmarc; do
  [[ " ${USERS[*]} " == *" $role "* ]] || ALIAS_LINES+=("$(printf '%-30s%s' "$role@$DOMAIN" "${EMAILS[0]}")")
done

# ---------------------------------------------------------------- preview + confirm
echo
log "Preview — what will be created in ${ENV^^}"
echo "    Domain: $DOMAIN"
echo "    Mailboxes (random password each, saved in $CREDENTIALS_FILE):"
printf '      %s\n' "${EMAILS[@]}"
if [[ ${#ALIAS_LINES[@]} -gt 0 ]]; then
  echo "    Aliases (<alias> -> <delivered to>):"
  for l in "${ALIAS_LINES[@]}"; do read -r a d <<<"$l"; printf '      %s -> %s\n' "$a" "$d"; done
fi
echo "    Also: DKIM key for $DOMAIN, and DNS records to publish"
echo "    Existing domains and mailboxes are not changed."
echo
read -rp "Proceed? [y/N] " ANS
[[ "${ANS,,}" == y || "${ANS,,}" == yes ]] || { echo "Cancelled — nothing was changed."; exit 0; }

# ---------------------------------------------------------------- edit the lists
BACKUP="$(mktemp -d)"
cp "$MAILBOXES_PATH" "$BACKUP/mailboxes"; cp "$ALIASES_PATH" "$BACKUP/aliases"
restore() { cp "$BACKUP/mailboxes" "$MAILBOXES_PATH"; cp "$BACKUP/aliases" "$ALIASES_PATH"; }

ensure_nl() { [[ ! -s "$1" || -z "$(tail -c1 "$1")" ]] || echo >> "$1"; }
ensure_nl "$MAILBOXES_PATH"; ensure_nl "$ALIASES_PATH"
{ echo; echo "# --- $DOMAIN ---"; printf '%s\n' "${EMAILS[@]}"; } >> "$MAILBOXES_PATH"
{ echo; printf '%s\n' "${ALIAS_LINES[@]}"; } >> "$ALIASES_PATH"

if ! validate_lists; then
  restore
  die "Validation failed — $MAILBOXES_FILE and $ALIASES_FILE were restored, nothing was changed"
fi
ok "Added $DOMAIN to $MAILBOXES_FILE and $ALIASES_FILE"

# ---------------------------------------------------------------- provision
# The lists are valid, so keep them even if setup fails part-way: re-running setup.sh finishes the job.
bash "$ROOT_DIR/scripts/setup.sh" "$ENV" \
  || die "setup.sh failed. The lists keep $DOMAIN; fix the problem and re-run: sudo bash scripts/setup.sh $ENV"
rm -rf "$BACKUP"

# ---------------------------------------------------------------- next steps
echo
log "${C_GRN}$DOMAIN added to ${ENV^^}${C_RST}"
echo
echo "  DNS records to publish for $DOMAIN:"
awk -v d="$DOMAIN" '/^## /{p=($2==d)} p' "$DNS_OUT" | sed 's/^/    /'
cat <<EOF
  Next steps
  ----------
  1. Publish the records above at $DOMAIN's registrar / DNS host (full file: $DNS_OUT).
     If $DOMAIN already has an SPF record, MERGE it — never publish two SPF records.
  2. Mailbox passwords are in: $CREDENTIALS_FILE (root only) — hand them to the owners.
  3. Commit the config changes:
       git add $MAILBOXES_FILE $ALIASES_FILE && git commit -m "Add domain $DOMAIN"
  4. Once DNS has propagated, check:   ./scripts/status.sh $ENV
  5. Send a test mail from ${EMAILS[0]} and check SPF/DKIM/DMARC pass (https://www.mail-tester.com).

EOF
