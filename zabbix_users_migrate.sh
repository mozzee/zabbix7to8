#!/usr/bin/env bash
#
# zabbix_users_migrate.sh
#
# Copies users and everything they depend on from Zabbix 7.x to Zabbix 8.0
# through the Zabbix API, in dependency order:
#   1. media types       (export/import; secrets such as SMTP passwords must be re-entered)
#   2. user roles        (custom roles; built-in roles already exist on Zabbix 8)
#   3. user groups       (with host group, template group and tag permissions, matched by group name)
#   4. users             (role, groups, media, language, theme, time zone and other settings)
#
# Passwords: Zabbix never returns password hashes through the API, so users are
# created with a random password first. Copy the real hashes afterwards with the
# SQL step in the README, and every user keeps their existing password.
#
# Not copied: LDAP/SAML-provisioned users (they come from the directory), MFA
# secrets (users re-enroll), API tokens, personal dashboards and favorites.
#
# Default is a DRY RUN that reports what would be created. DRY_RUN=0 creates it.
# Re-running is safe: anything that already exists on Zabbix 8 (by name) is skipped.
#
# Requirements: bash 3.2+ (Linux or macOS), curl, jq 1.6+, openssl.
#
# Usage:
#   OLD_URL=http://zabbix7/api_jsonrpc.php OLD_TOKEN=xxxx \
#   NEW_URL=http://zabbix8/api_jsonrpc.php NEW_TOKEN=yyyy \
#   ./zabbix_users_migrate.sh                 # dry run
#   ... DRY_RUN=0 ./zabbix_users_migrate.sh   # migrate
#
set -euo pipefail

# ----------------------------------------------------------------- settings
OLD_URL="${OLD_URL:-}"
OLD_TOKEN="${OLD_TOKEN:-}"
NEW_URL="${NEW_URL:-}"
NEW_TOKEN="${NEW_TOKEN:-}"
DRY_RUN="${DRY_RUN:-1}"
EXCLUDE_USERS="${EXCLUDE_USERS:-^(Admin|guest)$}"    # usernames to skip (regex); both exist on a fresh install
UPDATE_EXISTING_GROUPS="${UPDATE_EXISTING_GROUPS:-0}" # 1 = also copy permissions onto same-named groups on Zabbix 8
INSECURE="${INSECURE:-0}"
WORKDIR="${WORKDIR:-./zbx-users-$(date +%Y%m%d-%H%M%S)}"

# ----------------------------------------------------------------- helpers
mkdir -p "$WORKDIR/tmp"
LOG="$WORKDIR/migration.log"
log()   { printf '%s  %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG" >&2; }
die()   { log "ERROR: $*"; exit 1; }
err()   { cat "$WORKDIR/tmp/error" 2>/dev/null || true; }
count() { wc -l < "$1" | tr -d ' '; }

for c in curl jq openssl; do
    command -v "$c" >/dev/null 2>&1 || die "'$c' is not installed"
done
[[ -n $OLD_URL && -n $OLD_TOKEN && -n $NEW_URL && -n $NEW_TOKEN ]] || die "set OLD_URL, OLD_TOKEN, NEW_URL and NEW_TOKEN"

CURL=(curl -sS --max-time 300 -H 'Content-Type: application/json-rpc')
if [[ $INSECURE == 1 ]]; then CURL+=(-k); fi

# call SIDE METHOD PARAMS_FILE -> prints .result; returns 1 with the message in $WORKDIR/tmp/error
call() {
    local side=$1 method=$2 pfile=$3 url token code
    local req="$WORKDIR/tmp/req.json" out="$WORKDIR/tmp/resp.json"
    if [[ $side == old ]]; then url=$OLD_URL; token=$OLD_TOKEN; else url=$NEW_URL; token=$NEW_TOKEN; fi
    jq -n --arg m "$method" --slurpfile p "$pfile" '{jsonrpc:"2.0", method:$m, params:$p[0], id:1}' > "$req"
    local auth=(-H "Authorization: Bearer $token")
    if [[ $method == apiinfo.version ]]; then auth=(); fi
    if ! code=$("${CURL[@]}" ${auth[@]+"${auth[@]}"} --data-binary @"$req" -o "$out" -w '%{http_code}' "$url"); then
        echo "connection to $url failed" > "$WORKDIR/tmp/error"; return 1
    fi
    if [[ $code != 200 ]]; then echo "HTTP $code from $url" > "$WORKDIR/tmp/error"; return 1; fi
    if jq -e 'has("error")' "$out" >/dev/null; then
        jq -r '.error | .message + (if (.data // "") != "" then " " + .data else "" end)' "$out" > "$WORKDIR/tmp/error"
        return 1
    fi
    jq '.result' "$out"
}
q() { printf '%s' "$3" > "$WORKDIR/tmp/params.json"; call "$1" "$2" "$WORKDIR/tmp/params.json"; }

# fetch SIDE METHOD PARAMS OUTFILE (dies on error)
fetch() { q "$1" "$2" "$3" > "$4" || die "$2 on Zabbix ${1/old/7} failed: $(err)"; }

# A random password that meets Zabbix's default complexity rules. Users never
# see it: their real password hash is copied over afterwards.
randpass() { printf '%sAa1!' "$(openssl rand -base64 24 | tr -d '/+=\n' | cut -c1-24)"; }

CREATED_ROLES=0; CREATED_GROUPS=0; UPDATED_GROUPS=0; CREATED_USERS=0; FAILED=0

# ----------------------------------------------------------------- connectivity
log "Work folder: $WORKDIR   (DRY_RUN=$DRY_RUN)"
OLD_VER=$(q old apiinfo.version '[]') || die "cannot reach Zabbix 7 at $OLD_URL: $(err)"
NEW_VER=$(q new apiinfo.version '[]') || die "cannot reach Zabbix 8 at $NEW_URL: $(err)"
log "Source API version: $(jq -r . <<<"$OLD_VER")   Target API version: $(jq -r . <<<"$NEW_VER")"
q old user.get '{"countOutput":true}' >/dev/null || die "Zabbix 7 token rejected: $(err)"
q new user.get '{"countOutput":true}' >/dev/null \
    || die "Zabbix 8 token rejected: $(err) (enable API access for the token user's role on Zabbix 8)"

# ----------------------------------------------------------------- 1. media types
fetch old mediatype.get '{"output":["mediatypeid","name"]}' "$WORKDIR/old_mt.json"
fetch new mediatype.get '{"output":["mediatypeid","name"]}' "$WORKDIR/new_mt.json"
MT_IDS=()
while IFS= read -r l; do MT_IDS+=("$l"); done < <(jq -r --slurpfile n "$WORKDIR/new_mt.json" '
    ($n[0] | map(.name)) as $have | .[] | select(.name | IN($have[]) | not) | .mediatypeid' "$WORKDIR/old_mt.json")

if (( ${#MT_IDS[@]} > 0 )); then
    log "Media types to create: ${#MT_IDS[@]}"
    IDS=$(printf '%s\n' "${MT_IDS[@]}" | jq -R . | jq -sc .)
    q old configuration.export "{\"options\":{\"mediaTypes\":$IDS},\"format\":\"yaml\"}" > "$WORKDIR/tmp/mt.json" \
        || die "media type export failed: $(err)"
    jq -r . "$WORKDIR/tmp/mt.json" > "$WORKDIR/mediatypes.yaml"
    if [[ $DRY_RUN == 0 ]]; then
        jq -n --rawfile src "$WORKDIR/mediatypes.yaml" \
            '{format:"yaml", rules:{mediaTypes:{createMissing:true, updateExisting:false}}, source:$src}' \
            > "$WORKDIR/tmp/import.json"
        call new configuration.import "$WORKDIR/tmp/import.json" >/dev/null || die "media type import failed: $(err)"
        log "Media types imported. Re-enter their secrets (SMTP passwords, webhook tokens) and send a test."
        fetch new mediatype.get '{"output":["mediatypeid","name"]}' "$WORKDIR/new_mt.json"
    fi
else
    log "Media types: all present on Zabbix 8"
fi

# ----------------------------------------------------------------- 2. user roles
fetch old role.get '{"output":"extend","selectRules":"extend"}' "$WORKDIR/old_roles.json"
fetch new role.get '{"output":["roleid","name"]}'               "$WORKDIR/new_roles.json"

# Custom roles missing on Zabbix 8. Lists that point at IDs (modules, services) are
# dropped because those IDs differ between servers.
jq -c --slurpfile n "$WORKDIR/new_roles.json" '
    ($n[0] | map(.name)) as $have
    | .[] | select(.readonly != "1") | select(.name | IN($have[]) | not)
    | {name, type, rules: (.rules | del(.modules, .["services.read.list"], .["services.write.list"]))}' \
    "$WORKDIR/old_roles.json" > "$WORKDIR/roles_to_create.jsonl"
log "User roles to create: $(count "$WORKDIR/roles_to_create.jsonl")"

while IFS= read -r ROLE; do
    NAME=$(jq -r .name <<<"$ROLE")
    if [[ $DRY_RUN == 1 ]]; then log "  WOULD create role: $NAME"; continue; fi
    if q new role.create "$ROLE" >/dev/null; then
        log "  Created role: $NAME"; CREATED_ROLES=$((CREATED_ROLES + 1))
    else
        log "  Role $NAME: full rules rejected ($(err)); creating with default rules for its type"
        if q new role.create "$(jq -c '{name, type}' <<<"$ROLE")" >/dev/null; then
            log "  Created role: $NAME  -> REVIEW its permissions in Users > User roles"
            CREATED_ROLES=$((CREATED_ROLES + 1))
            echo "$NAME" >> "$WORKDIR/roles_to_review.txt"
        else
            log "  FAILED role $NAME: $(err)"; FAILED=$((FAILED + 1))
        fi
    fi
done < "$WORKDIR/roles_to_create.jsonl"
if [[ $DRY_RUN == 0 ]]; then fetch new role.get '{"output":["roleid","name"]}' "$WORKDIR/new_roles.json"; fi

# ----------------------------------------------------------------- 3. user groups
fetch old hostgroup.get     '{"output":["groupid","name"]}' "$WORKDIR/old_hg.json"
fetch new hostgroup.get     '{"output":["groupid","name"]}' "$WORKDIR/new_hg.json"
fetch old templategroup.get '{"output":["groupid","name"]}' "$WORKDIR/old_tg.json"
fetch new templategroup.get '{"output":["groupid","name"]}' "$WORKDIR/new_tg.json"
fetch old usergroup.get '{"output":["usrgrpid","name","gui_access","users_status","debug_mode","userdirectoryid"],
    "selectHostGroupRights":"extend","selectTemplateGroupRights":"extend","selectTagFilters":"extend"}' "$WORKDIR/old_ug.json"
fetch new usergroup.get '{"output":["usrgrpid","name"]}' "$WORKDIR/new_ug.json"

# Translate permissions from Zabbix 7 group IDs to Zabbix 8 group IDs, by group name.
jq -c --slurpfile ohg "$WORKDIR/old_hg.json" --slurpfile nhg "$WORKDIR/new_hg.json" \
      --slurpfile otg "$WORKDIR/old_tg.json" --slurpfile ntg "$WORKDIR/new_tg.json" \
      --slurpfile nug "$WORKDIR/new_ug.json" '
    ($ohg[0] | map({(.groupid): .name}) | add // {}) as $oh
    | ($nhg[0] | map({(.name): .groupid}) | add // {}) as $nh
    | ($otg[0] | map({(.groupid): .name}) | add // {}) as $ot
    | ($ntg[0] | map({(.name): .groupid}) | add // {}) as $nt
    | ($nug[0] | map({(.name): .usrgrpid}) | add // {}) as $nu
    | .[]
    | {exists_id: $nu[.name],
       directory: (.userdirectoryid != "0" and .userdirectoryid != null),
       params: {name, gui_access, users_status, debug_mode,
         hostgroup_rights:     [.hostgroup_rights[]?     | {id: $nh[$oh[.id]], permission}            | select(.id != null)],
         templategroup_rights: [.templategroup_rights[]? | {id: $nt[$ot[.id]], permission}            | select(.id != null)],
         tag_filters:          [.tag_filters[]?          | {groupid: $nh[$oh[.groupid]], tag, value}  | select(.groupid != null)]},
       dropped: ([.hostgroup_rights[]?     | select($nh[$oh[.id]] == null)      | $oh[.id] // .id]
               + [.templategroup_rights[]? | select($nt[$ot[.id]] == null)      | $ot[.id] // .id]
               + [.tag_filters[]?          | select($nh[$oh[.groupid]] == null) | $oh[.groupid] // .groupid] | unique)}' \
    "$WORKDIR/old_ug.json" > "$WORKDIR/groups.jsonl"

log "User groups on Zabbix 7: $(count "$WORKDIR/groups.jsonl")"
while IFS= read -r G; do
    NAME=$(jq -r .params.name <<<"$G")
    EXISTS=$(jq -r '.exists_id // empty' <<<"$G")
    DROPPED=$(jq -r '.dropped | join(", ")' <<<"$G")
    PARAMS=$(jq -c .params <<<"$G")
    if [[ $(jq -r .directory <<<"$G") == true ]]; then
        log "  Group $NAME is linked to an LDAP/SAML directory on Zabbix 7: link it again on Zabbix 8 after configuring the directory"
    fi
    [[ -n $DROPPED ]] && log "  Group $NAME: permissions for groups missing on Zabbix 8 are skipped: $DROPPED"

    if [[ -n $EXISTS ]]; then
        if [[ $UPDATE_EXISTING_GROUPS == 1 ]]; then
            if [[ $DRY_RUN == 1 ]]; then log "  WOULD update permissions of existing group: $NAME"; continue; fi
            if q new usergroup.update "$(jq -c --arg id "$EXISTS" '{usrgrpid:$id} + (. | del(.name))' <<<"$PARAMS")" >/dev/null; then
                log "  Updated group: $NAME"; UPDATED_GROUPS=$((UPDATED_GROUPS + 1))
            else
                log "  FAILED to update group $NAME: $(err)"; FAILED=$((FAILED + 1))
            fi
        fi
        continue
    fi

    if [[ $DRY_RUN == 1 ]]; then log "  WOULD create group: $NAME"; continue; fi
    if q new usergroup.create "$PARAMS" >/dev/null; then
        log "  Created group: $NAME"; CREATED_GROUPS=$((CREATED_GROUPS + 1))
    else
        log "  FAILED group $NAME: $(err)"; FAILED=$((FAILED + 1))
    fi
done < "$WORKDIR/groups.jsonl"
if [[ $DRY_RUN == 0 ]]; then fetch new usergroup.get '{"output":["usrgrpid","name"]}' "$WORKDIR/new_ug.json"; fi

# ----------------------------------------------------------------- 4. users
fetch old user.get '{"output":"extend","selectMedias":"extend","selectUsrgrps":["usrgrpid","name"],"selectRole":["name"]}' \
    "$WORKDIR/old_users.json"
fetch new user.get '{"output":["userid","username"]}' "$WORKDIR/new_users.json"

jq -c --arg ex "$EXCLUDE_USERS" \
      --slurpfile nu  "$WORKDIR/new_users.json" --slurpfile nr "$WORKDIR/new_roles.json" \
      --slurpfile nug "$WORKDIR/new_ug.json"    --slurpfile om "$WORKDIR/old_mt.json" --slurpfile nm "$WORKDIR/new_mt.json" '
    ($nu[0]  | map(.username)) as $have
    | ($nr[0]  | map({(.name): .roleid})   | add // {}) as $role
    | ($nug[0] | map({(.name): .usrgrpid}) | add // {}) as $grp
    | ($om[0]  | map({(.mediatypeid): .name}) | add // {}) as $omt
    | ($nm[0]  | map({(.name): .mediatypeid}) | add // {}) as $nmt
    | .[]
    | select(.username | test($ex) | not)
    # Zabbix 8 only accepts a home page URL relative to the frontend. Keep relative ones,
    # turn "http://host/zabbix.php?..." into "zabbix.php?...", drop anything else.
    | (.url // "") as $u
    | (if $u == "" then null
       elif ($u | test("://") | not) then $u
       elif ($u | test("://[^/]+/(.*/)?(zabbix\\.php|[a-z_]+\\.php)")) then ($u | sub("^.*://[^/]+/(.*/)?"; ""))
       else null end) as $url
    | {username,
       url_note: (if $u != "" and $url != $u then "home page URL \"\($u)\" " + (if $url == null then "dropped" else "changed to \"\($url)\"" end) else null end),
       state: (if (.username | IN($have[])) then "exists"
               elif ((.userdirectoryid // "0") != "0") then "directory"
               else "new" end),
       role: .role.name,
       params: ({username, name, surname, url: $url, autologin, autologout, lang, refresh, theme, rows_per_page, timezone,
                 roleid: $role[.role.name],
                 usrgrps: [.usrgrps[]? | {usrgrpid: $grp[.name]} | select(.usrgrpid != null)],
                 medias:  [.medias[]?  | {mediatypeid: $nmt[$omt[.mediatypeid]], sendto, active, severity, period}
                                        | select(.mediatypeid != null)]}
                | with_entries(select(.value != null)))}' \
    "$WORKDIR/old_users.json" > "$WORKDIR/users.jsonl"

log "Users on Zabbix 7 (after excluding '$EXCLUDE_USERS'): $(count "$WORKDIR/users.jsonl")"
: > "$WORKDIR/users_created.txt"
while IFS= read -r U; do
    NAME=$(jq -r .username <<<"$U")
    case $(jq -r .state <<<"$U") in
        exists)    log "  Skip $NAME: already on Zabbix 8"; continue ;;
        directory) log "  Skip $NAME: provisioned from LDAP/SAML; it returns once the directory is configured on Zabbix 8"; continue ;;
    esac
    if [[ $(jq -r '.params.roleid // empty' <<<"$U") == "" ]]; then
        if [[ $DRY_RUN == 1 ]]; then
            log "  WOULD create user: $NAME (role $(jq -r .role <<<"$U") is created in this run first)"
            continue
        fi
        log "  FAILED $NAME: role '$(jq -r .role <<<"$U")' not found on Zabbix 8"; FAILED=$((FAILED + 1)); continue
    fi
    if [[ $(jq '.params.usrgrps | length' <<<"$U") == 0 && $DRY_RUN == 0 ]]; then
        log "  FAILED $NAME: none of its user groups exist on Zabbix 8"; FAILED=$((FAILED + 1)); continue
    fi
    NOTE=$(jq -r '.url_note // empty' <<<"$U")
    if [[ $DRY_RUN == 1 ]]; then log "  WOULD create user: $NAME${NOTE:+  ($NOTE)}"; continue; fi

    PARAMS=$(jq -c --arg p "$(randpass)" '.params + {passwd: $p}' <<<"$U")
    if q new user.create "$PARAMS" >/dev/null; then
        log "  Created user: $NAME${NOTE:+  ($NOTE)}"; CREATED_USERS=$((CREATED_USERS + 1)); echo "$NAME" >> "$WORKDIR/users_created.txt"
        continue
    fi

    # Retry with only the essentials, so one setting Zabbix 8 rejects doesn't block the user.
    FIRST_ERR=$(err)
    MIN=$(jq -c '{username, name, surname, roleid, usrgrps, medias, passwd} | with_entries(select(.value != null))' <<<"$PARAMS")
    if q new user.create "$MIN" >/dev/null; then
        log "  Created user: $NAME with essential settings only. Set its preferences by hand. Zabbix 8 rejected: $FIRST_ERR"
        CREATED_USERS=$((CREATED_USERS + 1)); echo "$NAME" >> "$WORKDIR/users_created.txt"
        echo "$NAME" >> "$WORKDIR/users_to_review.txt"
    else
        log "  FAILED $NAME: $FIRST_ERR / retry: $(err)"; FAILED=$((FAILED + 1))
    fi
done < "$WORKDIR/users.jsonl"

# ----------------------------------------------------------------- summary
log "------------------------------------------------------------"
if [[ $DRY_RUN == 1 ]]; then
    log "DRY RUN finished. Nothing was created. Run again with DRY_RUN=0."
else
    log "Created: $CREATED_ROLES roles, $CREATED_GROUPS user groups, $CREATED_USERS users. Updated groups: $UPDATED_GROUPS. Failed: $FAILED"
    [[ -s $WORKDIR/roles_to_review.txt ]] && log "Roles created with default rules, review them: $(tr '\n' ',' < "$WORKDIR/roles_to_review.txt" | sed 's/,$//')"
    [[ -s $WORKDIR/users_to_review.txt ]] && log "Users created with essential settings only, review them: $(tr '\n' ',' < "$WORKDIR/users_to_review.txt" | sed 's/,$//')"
    log "NEXT: copy the password hashes (README, 'Users and passwords') so users keep their existing passwords."
fi
log "Full log: $LOG"
