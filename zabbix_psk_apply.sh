#!/usr/bin/env bash
#
# zabbix_psk_apply.sh
#
# Applies agent encryption settings (PSK and certificate) exported from the
# Zabbix 7 database to the matching hosts on Zabbix 8, through the API.
# Zabbix never exports PSK keys, so this completes the host migration.
#
# Input: a TSV file made on the Zabbix 7 server with:
#   mysql -uroot -p -B -r zabbix -e "SELECT host, tls_connect, tls_accept, tls_issuer,
#     tls_subject, tls_psk_identity, tls_psk FROM hosts
#     WHERE status IN (0,1) AND (tls_connect > 1 OR tls_accept > 1)" > psk_hosts.tsv
#
# Default is a DRY RUN that shows what would change. DRY_RUN=0 applies it.
# Keys are never printed. Requirements: bash 3.2+ (Linux or macOS), curl, jq 1.6+.
#
# Usage:
#   NEW_URL=http://192.168.11.160/api_jsonrpc.php NEW_TOKEN=xxxx ./zabbix_psk_apply.sh psk_hosts.tsv
#   ... DRY_RUN=0 ./zabbix_psk_apply.sh psk_hosts.tsv
#
set -euo pipefail

NEW_URL="${NEW_URL:-}"
NEW_TOKEN="${NEW_TOKEN:-}"
DRY_RUN="${DRY_RUN:-1}"
INSECURE="${INSECURE:-0}"
FILE="${1:-psk_hosts.tsv}"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
log() { printf '%s  %s\n' "$(date '+%F %T')" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

for c in curl jq; do command -v "$c" >/dev/null 2>&1 || die "'$c' is not installed"; done
[[ -n $NEW_URL && -n $NEW_TOKEN ]] || die "set NEW_URL and NEW_TOKEN"
[[ -r $FILE ]] || die "cannot read $FILE"
head -1 "$FILE" | grep -q 'tls_psk' || die "$FILE has no header row; export it with the mysql command at the top of this script"

CURL=(curl -sS --max-time 120 -H 'Content-Type: application/json-rpc' -H "Authorization: Bearer $NEW_TOKEN")
if [[ $INSECURE == 1 ]]; then CURL+=(-k); fi

# api METHOD PARAMS_JSON -> prints .result, or returns 1 with the message in $TMP/error
api() {
    jq -n --arg m "$1" --argjson p "$2" '{jsonrpc:"2.0", method:$m, params:$p, id:1}' > "$TMP/req"
    "${CURL[@]}" --data-binary @"$TMP/req" -o "$TMP/resp" "$NEW_URL" || { echo "connection failed" > "$TMP/error"; return 1; }
    if jq -e 'has("error")' "$TMP/resp" >/dev/null; then
        jq -r '.error | .message + " " + (.data // "")' "$TMP/resp" > "$TMP/error"; return 1
    fi
    jq '.result' "$TMP/resp"
}

mode() {   # bitmask -> words
    local v=$1 out=()
    (( v & 1 )) && out+=(none); (( v & 2 )) && out+=(PSK); (( v & 4 )) && out+=(cert)
    local IFS=+; echo "${out[*]-}"
}

api host.get '{"countOutput":true}' >/dev/null || die "Zabbix 8 API/token problem: $(cat "$TMP/error")"
log "DRY_RUN=$DRY_RUN   file=$FILE"

OK=0; SKIP=0; FAIL=0
# Tabs become \x1f first: bash merges consecutive tabs, which would shift empty columns.
while IFS=$'\x1f' read -r host tc ta issuer subject ident psk; do
    [[ -z $host ]] && continue

    if [[ ! $tc =~ ^[0-9]+$ || ! $ta =~ ^[0-9]+$ ]]; then
        log "SKIP  $host: tls_connect/tls_accept are not numbers ('$tc' / '$ta'): check the file's columns"; SKIP=$((SKIP+1)); continue
    fi
    if (( (tc | ta) & 2 )); then
        # Length checked separately: macOS regex can't do {32,512} bounds.
        why=""
        [[ -z $ident ]] && why="identity is empty"
        if [[ -z $why && ! $psk =~ ^[0-9a-fA-F]+$ ]]; then why="key is not hex (${#psk} chars)"; fi
        if [[ -z $why ]] && (( ${#psk} < 32 || ${#psk} > 512 )); then why="key length ${#psk}, needs 32 to 512 hex chars"; fi
        if [[ -n $why ]]; then
            log "SKIP  $host: $why"; SKIP=$((SKIP+1)); continue
        fi
    fi

    hostid=$(api host.get "$(jq -nc --arg h "$host" '{output:["hostid"], filter:{host:[$h]}}')" | jq -r '.[0].hostid // empty') \
        || { log "FAIL  $host: $(cat "$TMP/error")"; FAIL=$((FAIL+1)); continue; }
    if [[ -z $hostid ]]; then
        log "SKIP  $host: not found on Zabbix 8"; SKIP=$((SKIP+1)); continue
    fi

    params=$(jq -nc --arg id "$hostid" --argjson tc "$tc" --argjson ta "$ta" \
                    --arg issuer "$issuer" --arg subject "$subject" --arg ident "$ident" --arg psk "$psk" '
        {hostid:$id, tls_connect:$tc, tls_accept:$ta}
        + (if (($tc + 0) == 2 or (($ta + 0) % 4 >= 2)) then {tls_psk_identity:$ident, tls_psk:$psk} else {} end)
        + (if ($issuer != "" or $subject != "") then {tls_issuer:$issuer, tls_subject:$subject} else {} end)')

    desc="to host: $(mode "$tc"), from host: $(mode "$ta")${ident:+, identity: $ident}"
    if [[ $DRY_RUN == 1 ]]; then
        log "WOULD $host ($desc)"; OK=$((OK+1)); continue
    fi
    if api host.update "$params" >/dev/null; then
        log "SET   $host ($desc)"; OK=$((OK+1))
    else
        log "FAIL  $host: $(cat "$TMP/error")"; FAIL=$((FAIL+1))
    fi
done < <(tail -n +2 "$FILE" | tr -d '\r' | tr '\t' '\037')

log "------------------------------------------------------------"
if [[ $DRY_RUN == 1 ]]; then
    log "DRY RUN: $OK hosts would be updated, $SKIP skipped. Run again with DRY_RUN=0."
else
    log "Done: $OK updated, $SKIP skipped, $FAIL failed."
    log "Delete $FILE from every machine now: it contains all agent encryption keys."
fi
