# Zabbix 7 to Zabbix 8 Host Migration

Scripts and a step-by-step guide for moving monitored hosts and users from an existing Zabbix 7.x server to a new Zabbix 8.0 LTS server, using the Zabbix API.

The approach is a **configuration migration**: hosts, templates, users and their settings move to a freshly installed Zabbix 8 server. History stays on the old server. It is a good fit when you want a clean new server rather than an in-place upgrade of an old database.

Tested in production: 27 hosts and 4 custom templates moved from Zabbix 7.4.16 to Zabbix 8.0.0, plus agent encryption keys for 14 hosts. The user migration script has been tested against mock Zabbix 7 and 8 APIs; do its pilot run before relying on it.

## Contents

| File | Purpose |
|---|---|
| `scripts/zabbix7to8_migrate.sh` | Copies hosts and the templates they need from Zabbix 7 to Zabbix 8 |
| `scripts/zabbix_psk_apply.sh` | Applies agent encryption settings (PSK and certificate), which Zabbix never exports |
| `scripts/zabbix_users_migrate.sh` | Copies media types, user roles, user groups (with permissions) and users |
| `.gitignore` | Keeps run output, exports and key files out of Git |

## What gets migrated

| Item | Migrated? | How |
|---|---|---|
| Hosts: interfaces, groups, tags, inventory, macros | Yes | `zabbix7to8_migrate.sh` |
| Host-level items, triggers, graphs, discovery rules, web scenarios | Yes | `zabbix7to8_migrate.sh` |
| Templates the hosts use that Zabbix 8 lacks, including nested ones | Yes | `zabbix7to8_migrate.sh` |
| Proxy and proxy group assignment | Yes | The proxies must already exist on Zabbix 8 with the same names |
| Agent encryption (PSK and certificate) | Yes | `zabbix_psk_apply.sh` |
| Media types | Yes | `zabbix_users_migrate.sh`; re-enter their secrets (SMTP passwords, webhook tokens) |
| User roles, including custom ones | Yes | `zabbix_users_migrate.sh` |
| User groups with host group, template group and tag permissions | Yes | `zabbix_users_migrate.sh`, matched by group name |
| Users: role, groups, media, language, theme, time zone | Yes | `zabbix_users_migrate.sh` |
| User passwords | Yes | SQL step in Step 6, copies the password hashes |
| Secret macro values | No | Listed in `secret_macros.csv`; re-enter by hand |
| LDAP/SAML-provisioned users, MFA enrollment, API tokens | No | Configure the directory on Zabbix 8; users re-enroll MFA; create new tokens |
| History and trends | No | Stays on the old server |
| Actions, maps, dashboards, global macros | No | Recreate, or export and import in the web UI |

Skipped automatically: the built-in `Zabbix server` host, any host on `127.0.0.1` or `localhost`, and hosts created by discovery rules (they would come back as duplicates).

## Requirements

- A Zabbix 7.x source server and a Zabbix 8.0 target server
- A machine that can reach both web frontends: Linux or macOS, bash 3.2 or later, `curl`, `jq` 1.6 or later
  - Ubuntu: `sudo apt install -y curl jq`
  - macOS: `brew install jq`
- An API token on each server, from a Super admin user

## Step 1: Install Zabbix 8 on Ubuntu

Short version for Ubuntu 26.04 (use `ubuntu24.04` in the repository package name for Ubuntu 24.04).

**Database support in Zabbix 8.0:** MySQL 8.4 to 9.7, MariaDB 10.11 to 13.0, PostgreSQL 15 to 18. Ubuntu 24.04's built-in MySQL 8.0 is **not** supported; its MariaDB is.

```bash
sudo apt update && sudo apt -y full-upgrade
sudo apt install -y mariadb-server locales
sudo locale-gen en_US.UTF-8 && sudo update-locale LANG=en_US.UTF-8
sudo mysql_secure_installation

wget https://repo.zabbix.com/zabbix/8.0/release/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_8.0+ubuntu26.04_all.deb
sudo dpkg -i zabbix-release_latest_8.0+ubuntu26.04_all.deb
sudo apt update
sudo apt install -y zabbix-server-mysql zabbix-frontend-php zabbix-nginx-conf zabbix-sql-scripts zabbix-agent2 zabbix-get

sudo mysql -e "CREATE DATABASE zabbix CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;
CREATE USER 'zabbix'@'localhost' IDENTIFIED BY 'ChangeThisPassword';
GRANT ALL PRIVILEGES ON zabbix.* TO 'zabbix'@'localhost';
SET GLOBAL log_bin_trust_function_creators = 1;"
zcat /usr/share/zabbix/sql-scripts/mysql/server.sql.gz | mysql --default-character-set=utf8mb4 -uzabbix -p zabbix
sudo mysql -e "SET GLOBAL log_bin_trust_function_creators = 0;"

sudo sed -i 's/^# DBPassword=/DBPassword=ChangeThisPassword/' /etc/zabbix/zabbix_server.conf
# In /etc/zabbix/nginx.conf: uncomment and set "listen 80;" and "server_name <name>;"
sudo rm -f /etc/nginx/sites-enabled/default

FPM=$(systemctl list-unit-files | grep -o 'php[0-9.]*-fpm' | head -1)
sudo systemctl restart zabbix-server zabbix-agent2 nginx "$FPM"
sudo systemctl enable  zabbix-server zabbix-agent2 nginx "$FPM"
```

Open `http://<server>/`, finish the setup wizard, log in as `Admin` / `zabbix`, and change that password.

Suggested size for up to about 10,000 monitored metrics: 4 vCPU, 16 GB RAM, 100 GB disk.

## Step 2: Prepare both servers

1. **API tokens:** on each server, go to **Users → API tokens → Create API token** for a Super admin user.
2. **Enable API access on Zabbix 8:** Zabbix 8 turns API access off for user roles by default. Go to **Users → User roles**, open the role of the token's user, and enable **API access**.
3. **Proxies:** if Zabbix 7 uses proxies, create them on Zabbix 8 with **exactly the same names**. The script checks this and stops if any are missing.

## Step 3: Dry run

The dry run checks everything and writes the export files for review. It imports nothing.

```bash
export OLD_URL=http://<zabbix7>/api_jsonrpc.php OLD_TOKEN=<token-7>
export NEW_URL=http://<zabbix8>/api_jsonrpc.php NEW_TOKEN=<token-8>
bash scripts/zabbix7to8_migrate.sh
```

Review the run folder (`zbx-migration-<date-time>/`):

| File | Contains |
|---|---|
| `skipped_hosts.txt` | Hosts left out on purpose |
| `templates_to_import.txt` | Templates that will be added to Zabbix 8 |
| `encrypted_hosts.txt` | Hosts that will need `zabbix_psk_apply.sh` |
| `secret_macros.csv` | Secret macros to re-enter by hand |
| `exports/` | The YAML exports, for inspection |

## Step 4: Pilot, then full run

```bash
DRY_RUN=0 INCLUDE_REGEX='^some-test-host$' bash scripts/zabbix7to8_migrate.sh   # one host
DRY_RUN=0 bash scripts/zabbix7to8_migrate.sh                                    # everything
```

Re-running is safe: hosts that already exist on Zabbix 8 are updated, never duplicated or deleted. A failed batch is retried host by host; failures and their reasons go to `failed_hosts.txt`.

### Options

| Variable | Default | Meaning |
|---|---|---|
| `DRY_RUN` | `1` | `0` performs the import |
| `INCLUDE_REGEX` | `.*` | Only migrate matching host names |
| `EXCLUDE_REGEX` | `^Zabbix server$` | Host names to skip |
| `BATCH_SIZE` | `25` | Hosts per export and import call |
| `UPDATE_EXISTING_TEMPLATES` | `0` | `1` overwrites same-named templates on Zabbix 8 with the Zabbix 7 versions |
| `INSECURE` | `0` | `1` accepts self-signed HTTPS certificates |
| `WORKDIR` | `./zbx-migration-<date-time>` | Where logs and exports go |

## Step 5: Agent encryption keys (PSK)

Zabbix never returns PSK keys through its API or exports. Hosts that use encryption show **"Connection reset by peer"** on Zabbix 8 until their keys are applied. The keys are stored in the Zabbix 7 database, so they can be copied in bulk.

**On the Zabbix 7 server**, export the encryption settings:

```bash
mysql -uroot -p -B -r zabbix -e "SELECT host, tls_connect, tls_accept, tls_issuer, tls_subject,
  tls_psk_identity, tls_psk FROM hosts
  WHERE status IN (0,1) AND (tls_connect > 1 OR tls_accept > 1)" > psk_hosts.tsv
```

**Copy the file** to the machine that runs the scripts, then apply:

```bash
bash scripts/zabbix_psk_apply.sh psk_hosts.tsv              # dry run
DRY_RUN=0 bash scripts/zabbix_psk_apply.sh psk_hosts.tsv    # apply
```

Keys are never printed. **Delete `psk_hosts.tsv` everywhere afterwards**: it holds every agent's encryption key.

## Step 6: Users and passwords

Run this after the hosts are migrated, so host groups exist on Zabbix 8 and permissions can be matched to them.

```bash
bash scripts/zabbix_users_migrate.sh                 # dry run
DRY_RUN=0 bash scripts/zabbix_users_migrate.sh       # create media types, roles, groups, users
```

It works in dependency order: media types, then custom roles, then user groups (permissions translated to the matching Zabbix 8 groups by name), then users. Anything that already exists on Zabbix 8 is skipped, so re-running is safe.

| Option | Default | Meaning |
|---|---|---|
| `EXCLUDE_USERS` | `^(Admin\|guest)$` | Usernames to skip; both exist on a fresh install |
| `UPDATE_EXISTING_GROUPS` | `0` | `1` also copies permissions onto same-named groups, such as default groups you customized on Zabbix 7 |

Notes from the run log:

- **Permissions for groups missing on Zabbix 8** are skipped and listed. Usually these are host groups with no hosts left.
- **A role whose rules Zabbix 8 rejects** (for example a menu item that no longer exists) is created with default rules for its type and listed for review under **Users → User roles**.
- **LDAP/SAML users** are skipped: they come back once the directory is configured on Zabbix 8.

### Copying passwords

Zabbix never returns password hashes through its API, so the script creates users with a random password nobody knows. Copy the real hashes from the Zabbix 7 database, and every user keeps their existing password.

**On the Zabbix 7 server:**

```bash
mysql -uroot -p -B -N zabbix -e "SELECT CONCAT('UPDATE users SET passwd=', QUOTE(passwd),
  ' WHERE username=', QUOTE(username), ';') FROM users
  WHERE passwd <> '' AND username NOT IN ('Admin','guest')" > user_passwords.sql
```

Remove `'Admin'` from the list if the Zabbix 8 `Admin` account should also get its old password.

**Copy the file to the Zabbix 8 server, then:**

```bash
sudo mysql zabbix < user_passwords.sql
```

Log in as one migrated user to confirm, then **delete `user_passwords.sql` everywhere**: password hashes can be attacked offline.

## Step 7: Cut over

The simplest cutover gives the new server the old server's IP address, so agents, proxies and firewall rules keep working without changes.

1. On the old server, stop Zabbix for good: `systemctl disable --now zabbix-server`.
2. Power the old VM off and **disconnect its network adapter** (in ESXi: **Edit settings → Network Adapter**, untick **Connected** and **Connect at power on**). It must never come back on the network with the same IP.
3. On the new server, from the VM console, set the old IP in netplan and apply it with `sudo netplan try`.
4. Optional: also move the old MAC address, if something depends on it (DHCP reservation, port security). In ESXi, set the new VM's adapter MAC to **Manual**. If ESXi rejects a MAC outside its `00:50:56` range, edit the `.vmx` file instead:

   ```
   ethernet0.addressType = "static"
   ethernet0.address = "00:0c:29:xx:xx:xx"
   ethernet0.checkMACAddress = "FALSE"
   ```

   Remove any `ethernet0.generatedAddress` lines, then run `vim-cmd vmsvc/reload <vmid>`. If the old VM must ever be powered on again, give it a different MAC first.

If you keep the new IP instead, update `Server=` and `ServerActive=` in every agent's configuration and restart the agents.

## Step 8: After the migration

- [ ] All hosts green under **Monitoring → Hosts**, and **Administration → Queue** near zero
- [ ] Proxies upgraded to 8.0 and showing recent "last seen" times
- [ ] Secret macros re-entered (`secret_macros.csv`)
- [ ] Media type secrets re-entered (SMTP passwords, webhook tokens) and a test message sent
- [ ] Users migrated, passwords copied, one test login done
- [ ] Actions and global macros recreated
- [ ] Integrations that use the API (Grafana, scripts) checked: their user roles need **API access**
- [ ] Old server kept powered off but intact for a few weeks

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `Locale for language "en_US" is not found on the web server` | `sudo locale-gen en_US.UTF-8 && sudo update-locale LANG=en_US.UTF-8`, then restart PHP-FPM |
| `Global script execution on Zabbix server is disabled by server configuration` | Set `EnableGlobalScripts=1` in `/etc/zabbix/zabbix_server.conf` and restart `zabbix-server`. Limit scripts to admin groups. |
| `sudo: I'm sorry zabbix. I'm afraid I can't do that` (Detect operating system script) | The `zabbix` user can't use sudo. Disable the script, or allow a locked-down wrapper around `nmap -O` (never sudo on `nmap` directly) |
| `Get value from agent failed: ... Connection reset by peer` | The agent refuses the server: missing PSK settings (Step 5), or the server address is not in the agent's `Server=` |
| `Zabbix 8 token rejected` | Enable **API access** for the token user's role on Zabbix 8 |
| `Proxies missing on Zabbix 8` | Create them on Zabbix 8 with the same names, then run again |
| `template X does not exist` during import | A template was renamed or retired in 8.0. Run with `UPDATE_EXISTING_TEMPLATES=1`, or import that template by hand |

### Downloading on an ESXi host

ESXi's BusyBox `wget` struggles with modern HTTPS. If you download ISOs directly to a datastore:

- `bad address`: no DNS. Add servers with `esxcli network ip dns server add --server=<dns-ip>`.
- `Cannot assign requested address`: the name resolved to IPv6 and the host has none. Pin the IPv4 address in `/etc/hosts` temporarily.
- `error getting response`: TLS failure. Use `http://` where the site offers it (for example `releases.ubuntu.com`) and verify the SHA256 checksum, or download on a PC and upload.
- Enable outbound HTTP with `esxcli network firewall ruleset set -e true -r httpClient`, and disable it again afterwards.

The Zabbix appliance OVF fails on ESXi with `Missing child element 'VirtualHardwareSection'`. A plain Ubuntu VM with packages is more reliable.

## Security notes

- API tokens grant Super admin access. Pass them as environment variables, never commit them, and revoke them after the migration.
- `psk_hosts.tsv` and the `exports/` folder contain sensitive configuration. The `.gitignore` keeps them out of Git; delete them once done.
- Do not expose the Zabbix frontend or admin ports to the internet without HTTPS and access restrictions.

## References

- [Zabbix 8.0 installation from packages](https://www.zabbix.com/documentation/8.0/en/manual/installation/install/packages)
- [Zabbix 8.0 requirements](https://www.zabbix.com/documentation/8.0/en/manual/installation/requirements)
- [Zabbix release lifecycle](https://www.zabbix.com/life_cycle_and_release_policy)
