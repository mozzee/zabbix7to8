#!/usr/bin/env bash
#
# zabbix7to8_migrate.sh
#
# Copies host configuration from a Zabbix 7.x server to a Zabbix 8.0 server
# through the Zabbix API:
#   1. checks both APIs and tokens
#   2. selects all hosts except "Zabbix server" / localhost and LLD-discovered hosts
#   3. checks that the proxies and proxy groups those hosts use exist on Zabbix 8
#   4. exports and imports the templates the hosts need that Zabbix 8 lacks
#      (including nested templates)
#   5. exports and imports the hosts in batches; a failed batch is retried host by host
#   6. lists secret macros, whose values are never exported and must be re-entered
#   7. lists hosts that use agent encryption: their PSK keys are never exported,
#      so apply them afterwards with zabbix_psk_apply.sh
#
# Default is a DRY RUN: it checks everything and writes the export files for review,
# but imports nothing. Run again with DRY_RUN=0 to migrate. Re-running is safe:
# hosts that already exist on Zabbix 8 are updated, never deleted.
#
# Requirements: bash 3.2+ (Linux or macOS), curl, jq 1.6+. Run from a machine
# that can reach both frontends, for example the Zabbix 8 VM or your laptop.
#
# Usage:
#   OLD_URL=http://10.0.0.10/api_jsonrpc.php OLD_TOKEN=xxxx \
#   NEW_URL=http://10.0.0.20/api_jsonrpc.php NEW_TOKEN=yyyy \
#   ./zabbix7to8_migrate.sh                 # dry run
#
#   ... DRY_RUN=0 ./zabbix7to8_migrate.sh   # real migration
#
set -euo pipefail

# ----------------------------------------------------------------- settings
OLD_URL="${OLD_URL:-http://ZABBIX7-IP/api_jsonrpc.php}"
OLD_TOKEN="${OLD_TOKEN:-}"
NEW_URL="${NEW_URL:-http://ZABBIX8-IP/api_jsonrpc.php}"
NEW_TOKEN="${NEW_TOKEN:-}"

DRY_RUN="${DRY_RUN:-1}"                                   # 1 = check and export only, 0 = migrate
BATCH_SIZE="${BATCH_SIZE:-25}"                            # hosts per export/import call
EXCLUDE_REGEX="${EXCLUDE_REGEX:-^Zabbix server$}"         # host names to skip (regex)
INCLUDE_REGEX="${INCLUDE_REGEX:-.*}"                      # only migrate matching host names, e.g. '^web01$' for a pilot
UPDATE_EXISTING_TEMPLATES="${UPDATE_EXISTING_TEMPLATES:-0}" # 1 = overwrite same-named templates on Zabbix 8 with the Zabbix 7 version
INSECURE="${INSECURE:-0}"                                 # 1 = accept self-signed HTTPS certificates
WORKDIR="${WORKDIR:-./zbx-migration-$(date +%Y%m%d-%H%M%S)}"

# ----------------------------------------------------------------- helpers
mkdir -p "$WORKDIR/tmp" "$WORKDIR/exports"
LOG="$WORKDIR/migration.log"

log() { printf '%s  %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG" >&2; }
count() { wc -l < "$1" | tr -d ' '; }   # macOS wc pads with spaces
die() { log "ERROR: $*"; exit 1; }
err() { cat "$WORKDIR/tmp/error" 2>/dev/null || true; }

for c in curl jq; do
    command -v "$c" >/dev/null 2>&1 || die "'$c' is not installed (sudo apt install -y $c)"
done
[[ -n $OLD_TOKEN && -n $NEW_TOKEN ]] || die "set OLD_TOKEN and NEW_TOKEN (API tokens) before running"
[[ $OLD_URL != *ZABBIX7-IP* && $NEW_URL != *ZABBIX8-IP* ]] || die "set OLD_URL and NEW_URL"

CURL=(curl -sS --max-time 600 -H 'Content-Type: application/json-rpc')
if [[ $INSECURE == 1 ]]; then CURL+=(-k); fi

# call SIDE METHOD PARAMS_FILE
# Prints .result as JSON. Returns 1 on any error; the message goes to $WORKDIR/tmp/error.
call() {
    local side=$1 method=$2 pfile=$3 url token code
    local req="$WORKDIR/tmp/req.json" out="$WORKDIR/tmp/resp.json"
    if [[ $side == old ]]; then url=$OLD_URL; token=$OLD_TOKEN; else url=$NEW_URL; token=$NEW_TOKEN; fi

    jq -n --arg m "$method" --slurpfile p "$pfile" \
        '{jsonrpc: "2.0", method: $m, params: $p[0], id: 1}' > "$req"

    local auth=(-H "Authorization: Bearer $token")
    if [[ $method == apiinfo.version ]]; then auth=(); fi   # this method must be called without auth

    # ${auth[@]+...} keeps an empty array safe under set -u on bash 3.2 (macOS)
    if ! code=$("${CURL[@]}" ${auth[@]+"${auth[@]}"} --data-binary @"$req" -o "$out" -w '%{http_code}' "$url"); then
        echo "connection to $url failed" > "$WORKDIR/tmp/error"; return 1
    fi
    if [[ $code != 200 ]]; then
        echo "HTTP $code from $url" > "$WORKDIR/tmp/error"; return 1
    fi
    if jq -e 'has("error")' "$out" >/dev/null; then
        jq -r '.error | .message + (if (.data // "") != "" then " " + .data else "" end)' "$out" > "$WORKDIR/tmp/error"; return 1
    fi
    jq '.result' "$out"
}

# q SIDE METHOD 'PARAMS_JSON'
q() {
    printf '%s' "$3" > "$WORKDIR/tmp/params.json"
    call "$1" "$2" "$WORKDIR/tmp/params.json"
}

# to_json_array ID... -> ["1","2",...]
to_json_array() { printf '%s\n' "$@" | jq -R . | jq -sc .; }

# export_yaml OUTFILE KIND ID...   (KIND = hosts | templates)
export_yaml() {
    local out=$1 kind=$2; shift 2
    local ids; ids=$(to_json_array "$@")
    q old configuration.export "{\"options\":{\"$kind\":$ids},\"format\":\"yaml\"}" \
        > "$WORKDIR/tmp/export.json" || return 1
    jq -r . "$WORKDIR/tmp/export.json" > "$out"
}

# import_yaml FILE RULES_JSON
import_yaml() {
    jq -n --rawfile src "$1" --argjson rules "$2" \
        '{format: "yaml", rules: $rules, source: $src}' > "$WORKDIR/tmp/import.json"
    call new configuration.import "$WORKDIR/tmp/import.json" >/dev/null
}

# ----------------------------------------------------------------- 1. connectivity
log "Work folder: $WORKDIR   (DRY_RUN=$DRY_RUN)"

OLD_VER=$(q old apiinfo.version '[]') || die "cannot reach the Zabbix 7 API at $OLD_URL: $(err)"
NEW_VER=$(q new apiinfo.version '[]') || die "cannot reach the Zabbix 8 API at $NEW_URL: $(err)"
OLD_VER=$(jq -r . <<<"$OLD_VER"); NEW_VER=$(jq -r . <<<"$NEW_VER")
log "Source API version: $OLD_VER   Target API version: $NEW_VER"
[[ $OLD_VER == 7.* ]] || log "WARNING: source is $OLD_VER, expected 7.x"
[[ $NEW_VER == 8.* ]] || log "WARNING: target is $NEW_VER, expected 8.x"

q old host.get '{"countOutput":true}' >/dev/null || die "Zabbix 7 token rejected: $(err)"
q new host.get '{"countOutput":true}' >/dev/null \
    || die "Zabbix 8 token rejected: $(err) (on Zabbix 8, enable API access for the token user's role under Users > User roles)"

# ----------------------------------------------------------------- 2. select hosts
q old host.get '{
    "output": ["hostid","host","name","status","flags","monitored_by","proxyid","proxy_groupid","tls_connect","tls_accept"],
    "selectInterfaces": ["ip","dns"],
    "selectParentTemplates": ["templateid","host"]
}' > "$WORKDIR/old_hosts_all.json" || die "host.get on Zabbix 7 failed: $(err)"

jq --arg re "$EXCLUDE_REGEX" --arg inc "$INCLUDE_REGEX" '
  [ .[]
    | select(.flags != "4")                                          # skip LLD-discovered hosts
    | select((.host | test($re)) or (.name | test($re)) | not)       # skip excluded names
    | select((.host | test($inc)) or (.name | test($inc)))           # keep included names
    | select([.interfaces[]? | select(.ip == "127.0.0.1" or .ip == "::1" or .dns == "localhost")]
             | length == 0)                                          # skip localhost
  ]' "$WORKDIR/old_hosts_all.json" > "$WORKDIR/hosts.json"

TOTAL=$(jq length "$WORKDIR/old_hosts_all.json")
SELECTED=$(jq length "$WORKDIR/hosts.json")
log "Hosts on Zabbix 7: $TOTAL   selected for migration: $SELECTED"

jq -r --slurpfile k "$WORKDIR/hosts.json" '
  ($k[0] | map(.hostid)) as $ids
  | .[] | select(.hostid | IN($ids[]) | not) | .host' \
  "$WORKDIR/old_hosts_all.json" > "$WORKDIR/skipped_hosts.txt"
log "Skipped (localhost, excluded or LLD-discovered): $(count "$WORKDIR/skipped_hosts.txt")   see skipped_hosts.txt"

(( SELECTED > 0 )) || die "no hosts selected, nothing to do"

# Hosts using agent encryption. Zabbix never exports PSK keys, so these need
# zabbix_psk_apply.sh after the import or they show "Connection reset by peer".
jq -r '.[] | select(.tls_connect != "1" or .tls_accept != "1") | .host' \
  "$WORKDIR/hosts.json" > "$WORKDIR/encrypted_hosts.txt"
ENCRYPTED=$(count "$WORKDIR/encrypted_hosts.txt")
if (( ENCRYPTED > 0 )); then
    log "Hosts using agent encryption (PSK/certificate): $ENCRYPTED   see encrypted_hosts.txt"
    log "  -> their keys are not exported; run zabbix_psk_apply.sh after the import (see README)"
fi

q new host.get '{"output":["host"]}' > "$WORKDIR/new_hosts.json" || die "host.get on Zabbix 8 failed: $(err)"
jq -r --slurpfile n "$WORKDIR/new_hosts.json" '
  ($n[0] | map(.host)) as $have | .[] | select(.host | IN($have[])) | .host' \
  "$WORKDIR/hosts.json" > "$WORKDIR/already_on_zabbix8.txt"
log "Already on Zabbix 8 (will be updated, not duplicated): $(count "$WORKDIR/already_on_zabbix8.txt")"

# ----------------------------------------------------------------- 3. proxies
q old proxy.get      '{"output":["proxyid","name"]}'       > "$WORKDIR/old_proxies.json"  || die "proxy.get (7) failed: $(err)"
q old proxygroup.get '{"output":["proxy_groupid","name"]}' > "$WORKDIR/old_pgroups.json"  || die "proxygroup.get (7) failed: $(err)"
q new proxy.get      '{"output":["name"]}'                 > "$WORKDIR/new_proxies.json"  || die "proxy.get (8) failed: $(err)"
q new proxygroup.get '{"output":["name"]}'                 > "$WORKDIR/new_pgroups.json"  || die "proxygroup.get (8) failed: $(err)"

MISSING_PROXIES=$(jq -r --slurpfile op "$WORKDIR/old_proxies.json" --slurpfile np "$WORKDIR/new_proxies.json" '
  ($op[0] | map({(.proxyid): .name}) | add // {}) as $m
  | ($np[0] | map(.name)) as $have
  | [.[] | select(.monitored_by == "1") | $m[.proxyid]] | unique
  | map(select(. != null and (IN($have[]) | not))) | .[]' "$WORKDIR/hosts.json")

MISSING_PGROUPS=$(jq -r --slurpfile og "$WORKDIR/old_pgroups.json" --slurpfile ng "$WORKDIR/new_pgroups.json" '
  ($og[0] | map({(.proxy_groupid): .name}) | add // {}) as $m
  | ($ng[0] | map(.name)) as $have
  | [.[] | select(.monitored_by == "2") | $m[.proxy_groupid]] | unique
  | map(select(. != null and (IN($have[]) | not))) | .[]' "$WORKDIR/hosts.json")

if [[ -n $MISSING_PROXIES || -n $MISSING_PGROUPS ]]; then
    [[ -n $MISSING_PROXIES ]] && log "Proxies missing on Zabbix 8: $(tr '\n' ',' <<<"$MISSING_PROXIES" | sed 's/,$//')"
    [[ -n $MISSING_PGROUPS ]] && log "Proxy groups missing on Zabbix 8: $(tr '\n' ',' <<<"$MISSING_PGROUPS" | sed 's/,$//')"
    if [[ $DRY_RUN == 0 ]]; then
        die "create these on Zabbix 8 with exactly the same names (Administration > Proxies), then run again"
    fi
    log "WARNING: the real run will stop until these exist on Zabbix 8"
else
    log "Proxies and proxy groups: all present on Zabbix 8"
fi

# ----------------------------------------------------------------- 4. templates
q old template.get '{"output":["templateid","host"],"selectParentTemplates":["host"]}' \
    > "$WORKDIR/old_templates.json" || die "template.get (7) failed: $(err)"
q new template.get '{"output":["host"]}' > "$WORKDIR/new_templates.json" || die "template.get (8) failed: $(err)"

# All templates the hosts use, plus nested ones, that Zabbix 8 lacks
# (or all of them when UPDATE_EXISTING_TEMPLATES=1). Output: "templateid<TAB>name".
jq -r --slurpfile h "$WORKDIR/hosts.json" --slurpfile nt "$WORKDIR/new_templates.json" \
      --arg upd "$UPDATE_EXISTING_TEMPLATES" '
  (map({(.host): .}) | add // {}) as $old
  | ($nt[0] | map(.host)) as $have
  | def closure($names):
      ($names + [ $names[] | $old[.].parentTemplates[]?.host ] | unique) as $n
      | if ($n | length) == ($names | length) then $n else closure($n) end;
    closure([ $h[0][].parentTemplates[]?.host ] | unique)
  | map(select($upd == "1" or (IN($have[]) | not)))
  | map(select($old[.] != null) | "\($old[.].templateid)\t\(.)")
  | .[]' "$WORKDIR/old_templates.json" > "$WORKDIR/templates_to_import.txt"

TPL_COUNT=$(count "$WORKDIR/templates_to_import.txt")
if (( TPL_COUNT > 0 )); then
    log "Templates to bring over: $TPL_COUNT   see templates_to_import.txt"
    TPL_IDS=(); while IFS= read -r l; do TPL_IDS+=("$l"); done < <(cut -f1 "$WORKDIR/templates_to_import.txt")
    export_yaml "$WORKDIR/exports/templates.yaml" templates "${TPL_IDS[@]}" \
        || die "template export failed: $(err)"

    if [[ $UPDATE_EXISTING_TEMPLATES == 1 ]]; then U=true; else U=false; fi
    TPL_RULES=$(jq -nc --argjson u "$U" '{
        template_groups:    {createMissing: true, updateExisting: false},
        templates:          {createMissing: true, updateExisting: $u},
        templateLinkage:    {createMissing: true, deleteMissing: false},
        templateDashboards: {createMissing: true, updateExisting: $u, deleteMissing: false},
        items:              {createMissing: true, updateExisting: $u, deleteMissing: false},
        discoveryRules:     {createMissing: true, updateExisting: $u, deleteMissing: false},
        triggers:           {createMissing: true, updateExisting: $u, deleteMissing: false},
        graphs:             {createMissing: true, updateExisting: $u, deleteMissing: false},
        httptests:          {createMissing: true, updateExisting: $u, deleteMissing: false},
        valueMaps:          {createMissing: true, updateExisting: $u, deleteMissing: false}
    }')

    if [[ $DRY_RUN == 0 ]]; then
        import_yaml "$WORKDIR/exports/templates.yaml" "$TPL_RULES" \
            || die "template import failed: $(err)"
        log "Templates imported"
    else
        log "DRY RUN: templates exported to exports/templates.yaml, not imported"
    fi
else
    log "Templates: everything the hosts need already exists on Zabbix 8"
fi

# ----------------------------------------------------------------- 5. hosts
HOST_RULES='{
  "host_groups":     {"createMissing": true, "updateExisting": false},
  "hosts":           {"createMissing": true, "updateExisting": true},
  "templateLinkage": {"createMissing": true, "deleteMissing": false},
  "items":           {"createMissing": true, "updateExisting": true, "deleteMissing": false},
  "discoveryRules":  {"createMissing": true, "updateExisting": true, "deleteMissing": false},
  "triggers":        {"createMissing": true, "updateExisting": true, "deleteMissing": false},
  "graphs":          {"createMissing": true, "updateExisting": true, "deleteMissing": false},
  "httptests":       {"createMissing": true, "updateExisting": true, "deleteMissing": false},
  "valueMaps":       {"createMissing": true, "updateExisting": true, "deleteMissing": false}
}'

HOST_IDS=(); while IFS= read -r l; do HOST_IDS+=("$l"); done < <(jq -r '.[].hostid' "$WORKDIR/hosts.json")
OK=0; FAILED=0
: > "$WORKDIR/failed_hosts.txt"

for (( i = 0; i < ${#HOST_IDS[@]}; i += BATCH_SIZE )); do
    BATCH=("${HOST_IDS[@]:i:BATCH_SIZE}")
    N=$(( i / BATCH_SIZE + 1 ))
    F="$WORKDIR/exports/hosts_batch_$(printf '%03d' "$N").yaml"

    export_yaml "$F" hosts "${BATCH[@]}" || die "export of host batch $N failed: $(err)"

    if [[ $DRY_RUN == 1 ]]; then
        log "DRY RUN: batch $N (${#BATCH[@]} hosts) exported to $(basename "$F")"
        continue
    fi

    if import_yaml "$F" "$HOST_RULES"; then
        OK=$(( OK + ${#BATCH[@]} ))
        log "Batch $N: imported ${#BATCH[@]} hosts   (total $OK/$SELECTED)"
        continue
    fi

    log "Batch $N failed: $(err)"
    log "Batch $N: retrying its hosts one by one"
    for ID in "${BATCH[@]}"; do
        NAME=$(jq -r --arg id "$ID" '.[] | select(.hostid == $id) | .host' "$WORKDIR/hosts.json")
        SF="$WORKDIR/exports/host_${ID}.yaml"
        if export_yaml "$SF" hosts "$ID" && import_yaml "$SF" "$HOST_RULES"; then
            OK=$(( OK + 1 ))
        else
            FAILED=$(( FAILED + 1 ))
            printf '%s\t%s\n' "$NAME" "$(err)" >> "$WORKDIR/failed_hosts.txt"
            log "  FAILED: $NAME: $(err)"
        fi
    done
done

# ----------------------------------------------------------------- 6. secret macros
ALL_IDS=$(to_json_array "${HOST_IDS[@]}")
q old usermacro.get "{\"output\":[\"hostid\",\"macro\"],\"hostids\":$ALL_IDS,\"filter\":{\"type\":\"1\"}}" \
    > "$WORKDIR/tmp/secret.json" || die "usermacro.get failed: $(err)"
jq -r --slurpfile h "$WORKDIR/hosts.json" '
  ($h[0] | map({(.hostid): .host}) | add // {}) as $m
  | .[] | "\($m[.hostid]),\(.macro)"' "$WORKDIR/tmp/secret.json" > "$WORKDIR/secret_macros.csv"

q old usermacro.get '{"output":["macro"],"globalmacro":true,"filter":{"type":"1"}}' \
    > "$WORKDIR/tmp/gsecret.json" || die "usermacro.get (global) failed: $(err)"
jq -r '.[] | "GLOBAL,\(.macro)"' "$WORKDIR/tmp/gsecret.json" >> "$WORKDIR/secret_macros.csv"

SECRETS=$(count "$WORKDIR/secret_macros.csv")

# ----------------------------------------------------------------- summary
log "------------------------------------------------------------"
if [[ $DRY_RUN == 1 ]]; then
    log "DRY RUN finished. Nothing was imported."
    log "Review the files in $WORKDIR, then run again with DRY_RUN=0."
else
    log "Migration finished: $OK imported, $FAILED failed (see failed_hosts.txt)"
fi
log "Secret macros to re-enter on Zabbix 8 by hand: $SECRETS (see secret_macros.csv)"
if (( ENCRYPTED > 0 )); then
    log "Encrypted hosts needing their PSK/certificate settings: $ENCRYPTED (see encrypted_hosts.txt, then run zabbix_psk_apply.sh)"
fi
log "Not migrated by this script: history, actions, global macros, maps, dashboards. Users, groups, roles and media types: run zabbix_users_migrate.sh"
log "Full log: $LOG"
