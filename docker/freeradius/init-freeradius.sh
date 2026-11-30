#!/bin/bash
# Executable process script for daloRADIUS FreeRADIUS docker image
# GitHub: https://github.com/lirantal/daloradius
#
# Decoupled: docker/freeradius/init-freeradius.sh (stage 3a)
# Base: upstream + Docker Secrets helpers (stage 3a). Evolutivos: 3b (SQL profiles/groups),
# 3c (VLAN post-auth), 3d (EAP certs), 3e (security hardening) - ver plan 19.
set -euo pipefail

RADIUS_PATH=/etc/freeradius
# Directory with fork SQL artifacts (mounted from docker/freeradius/migrations)
RADIUS_ARTIFACTS_DIR=/app/migrations
MYSQL_HOST=${MYSQL_HOST:-localhost}
MYSQL_PORT=${MYSQL_PORT:-3306}
MYSQL_DATABASE=${MYSQL_DATABASE:-raddb}
MYSQL_USER=${MYSQL_USER:-raduser}
MYSQL_WAIT_INTERVAL=${MYSQL_WAIT_INTERVAL:-5}
FREERADIUS_SQL_TLS=${FREERADIUS_SQL_TLS:-disabled}

# ---------------------------------------------------------------------------
# Docker Secrets helper
# ---------------------------------------------------------------------------
read_secret_or_env() {
	local secret_name="$1"
	local env_name="$2"
	local default="${3:-}"
	local secret_file="/run/secrets/${secret_name}"

	if [ -f "$secret_file" ]; then
		cat "$secret_file"
	elif [ -n "${!env_name:-}" ]; then
		echo "${!env_name}"
	else
		echo "$default"
	fi
}

# Resolve sensitive values: secret file > env var (NO hardcoded fallback - must come from .env or Docker secrets)
MYSQL_PASSWORD="$(read_secret_or_env "MYSQL_PASSWORD" "MYSQL_PASSWORD")"
[ -z "$MYSQL_PASSWORD" ] && { echo "FATAL: MYSQL_PASSWORD not set. Define it in .env or as a Docker secret." >&2; exit 1; }

DEFAULT_CLIENT_SECRET="$(read_secret_or_env "DEFAULT_CLIENT_SECRET" "DEFAULT_CLIENT_SECRET")"
[ -z "$DEFAULT_CLIENT_SECRET" ] && { echo "FATAL: DEFAULT_CLIENT_SECRET not set. Define it in .env or as a Docker secret." >&2; exit 1; }

MYSQL_DEFAULTS_FILE=""

function cleanup_mysql_defaults {
	if [ -n "$MYSQL_DEFAULTS_FILE" ]; then
		rm -f "$MYSQL_DEFAULTS_FILE"
	fi
}
trap cleanup_mysql_defaults EXIT

function create_mysql_defaults_file {
	MYSQL_DEFAULTS_FILE=$(mktemp)
	chmod 600 "$MYSQL_DEFAULTS_FILE"
	{
		printf '[client]\n'
		printf 'host=%s\n' "$MYSQL_HOST"
		printf 'port=%s\n' "$MYSQL_PORT"
		printf 'user=%s\n' "$MYSQL_USER"
		printf 'password=%s\n' "$MYSQL_PASSWORD"
	} > "$MYSQL_DEFAULTS_FILE"
}

function escape_sed_replacement {
	printf '%s' "$1" | sed -e 's/[\/&|\\]/\\&/g'
}

function sql_escape {
	printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e "s/'/''/g"
}

function mysql_radius {
	mysql --defaults-extra-file="$MYSQL_DEFAULTS_FILE" "$MYSQL_DATABASE" "$@"
}

function table_exists {
	local table_name="$1"
	local escaped_table_name
	local count

	escaped_table_name=$(printf '%s' "$table_name" | sed -e "s/'/''/g")
	count=$(mysql_radius --batch --skip-column-names <<EOSQL
SELECT COUNT(*)
FROM information_schema.tables
WHERE table_schema = DATABASE()
  AND table_name = '$escaped_table_name';
EOSQL
)

	test "$count" -gt 0
}

function tables_exist {
	local table_name

	for table_name in "$@"; do
		table_exists "$table_name" || return 1
	done
}

function sql_config_set {
	local key="$1"
	local value
	value=$(escape_sed_replacement "$2")
	sed -i "s|^#\s*$key = .*|$key = \"$value\"|" "$RADIUS_PATH/mods-available/sql"
}

function configure_sql_pool {
	# FreeRADIUS 3.2 pools SQL connections through a "pool { ... }" block
	# whose defaults are taken from thread[pool]. If left unbounded, the
	# SQL module instances (sql, sqlcounter, sqlippool) can exhaust
	# MariaDB max_connections under authentication bursts. Cap it
	# explicitly and give connections a finite lifetime.
	local conf="$RADIUS_PATH/mods-available/sql"
	[ -f "$conf" ] || return 0
	sed -i '/^[[:space:]]*pool[[:space:]]*{/,/^[[:space:]]*}/{
		s|^\([[:space:]]*\)start[[:space:]]*=.*|\1start = 2|
		s|^\([[:space:]]*\)min[[:space:]]*=.*|\1min = 2|
		s|^\([[:space:]]*\)max[[:space:]]*=.*|\1max = 20|
		s|^\([[:space:]]*\)spare[[:space:]]*=.*|\1spare = 5|
		s|^\([[:space:]]*\)lifetime[[:space:]]*=.*|\1lifetime = 3600|
		s|^\([[:space:]]*\)idle_timeout[[:space:]]*=.*|\1idle_timeout = 60|
	}' "$conf"
}

function configure_sql_tls {
	case "$FREERADIUS_SQL_TLS" in
		disabled)
			sed -i 's|ca_file = "/etc/ssl/certs/my_ca.crt"|#ca_file = "/etc/ssl/certs/my_ca.crt"|' "$RADIUS_PATH/mods-available/sql"
			sed -i 's|ca_path = "/etc/ssl/certs/"|#ca_path = "/etc/ssl/certs/"|' "$RADIUS_PATH/mods-available/sql"
			sed -i 's|certificate_file = "/etc/ssl/certs/private/client.crt"|#certificate_file = "/etc/ssl/certs/private/client.crt"|' "$RADIUS_PATH/mods-available/sql"
			sed -i 's|private_key_file = "/etc/ssl/certs/private/client.key"|#private_key_file = "/etc/ssl/certs/private/client.key"|' "$RADIUS_PATH/mods-available/sql"
			sed -i 's|tls_required = yes|tls_required = no|' "$RADIUS_PATH/mods-available/sql"
			;;
		require)
			;;
		*)
			echo "Invalid FREERADIUS_SQL_TLS value '$FREERADIUS_SQL_TLS'. Use 'disabled' or 'require'." >&2
			exit 1
			;;
	esac
}

function prepare_freeradius_logs {
	mkdir -p /var/log/freeradius
	chown -R freerad:33 /var/log/freeradius
	find /var/log/freeradius -type d -exec chmod 2750 {} +
	find /var/log/freeradius -type f -exec chmod 0640 {} +
}

# Fix: prioritize IPv4 over IPv6 when writing/reading NAS IP in SQL queries.
# MikroTik NAS devices send IPv6 link-local addresses (e.g. fe80::... 25 chars)
# in NAS-IPv6-Address, which overflows nasipaddress varchar(15) -> ERROR 1406
# -> Login incorrect -> clients (mainly iPhones) can't connect.
# Swap the fallback order from '%{%{NAS-IPv6-Address}:-%{NAS-IP-Address}}'
# to '%{%{NAS-IP-Address}:-%{NAS-IPv6-Address}}' in queries.conf.
function fix_nas_ipv4_priority {
	local queries_conf="$RADIUS_PATH/mods-config/sql/main/mysql/queries.conf"
	if [ -f "$queries_conf" ]; then
		sed -i "s|'%{%{NAS-IPv6-Address}:-%{NAS-IP-Address}}'|'%{%{NAS-IP-Address}:-%{NAS-IPv6-Address}}'|g" "$queries_conf"
		echo "Fixed NAS IP priority to IPv4-first in $queries_conf"
	fi
}

# Seed the external certificate volumes on first boot (Spec 015).
#
# The Debian snakeoil pair lives inside the image, so a rebuilt container gets
# a brand-new self-signed certificate and every client fails with "unknown CA"
# until the certificate is redistributed. Copying the pair into the bind-mount
# volumes on the first boot makes it persistent: later rebuilds reuse the same
# certificate instead of minting a new one.
#
# Never overwrites an operator-provided certificate: seeding only happens when
# the volumes do not already contain a server certificate.
function seed_external_certs_from_snakeoil {
	local cert_ext_path="$1"
	local private_ext_path="$2"

	[ -d "$cert_ext_path" ] && [ -d "$private_ext_path" ] || return 0

	if [ -f "$cert_ext_path/server.pem" ] || [ -f "$cert_ext_path/ca.pem" ] || [ -f "$private_ext_path/server.key" ]; then
		return 0
	fi

	local snakeoil_cert=/etc/ssl/certs/ssl-cert-snakeoil.pem
	local snakeoil_key=/etc/ssl/private/ssl-cert-snakeoil.key
	[ -f "$snakeoil_cert" ] && [ -f "$snakeoil_key" ] || return 0

	if ! cp "$snakeoil_cert" "$cert_ext_path/server.pem" 2>/dev/null; then
		echo "WARNING: $cert_ext_path is not writable; the snakeoil certificate will not survive a rebuild." >&2
		return 0
	fi
	cp "$snakeoil_cert" "$cert_ext_path/ca.pem" 2>/dev/null || true
	cp "$snakeoil_key" "$private_ext_path/server.key" 2>/dev/null || true
	echo "Seeded the external certificate volumes with the Debian snakeoil pair (now persistent)."
}

# Explain which certificate file is missing when the operator provided an
# incomplete set (Spec 015). Without this, a deployment that forgot ca.pem gets
# the generic "External certs not found" message and silently runs on a pair
# that does not survive a rebuild.
function report_missing_cert_files {
	local cert_ext_path="$1"
	local private_ext_path="$2"
	local missing=""

	[ -f "$cert_ext_path/server.pem" ] || missing="$missing $cert_ext_path/server.pem"
	[ -f "$cert_ext_path/ca.pem" ] || missing="$missing $cert_ext_path/ca.pem"
	[ -f "$private_ext_path/server.key" ] || missing="$missing $private_ext_path/server.key"

	echo "WARNING: certificate volumes are incomplete; missing:$missing" >&2
	echo "WARNING: falling back to a certificate pair inside the image, which does NOT survive a container rebuild." >&2
}

# Configure EAP/TLS certificates following the preference chain:
#   0. Seed cert_ext/ + private_ext/ from snakeoil on first boot   ← persistence
#   1. External certs mounted in cert_ext/ + private_ext/  ← if present
#   2. Debian snakeoil (valid until 2035)                  ← fallback
#   3. Default FreeRADIUS example certs                    ← last resort
#
# External certs live in host bind-mount volumes, so they SURVIVE container
# rebuilds. Placing files in these paths and restarting is enough; no image
# rebuild required.
#
# Must run on EVERY container start (not only first init) because rebuilding the
# container resets /etc/freeradius to the image defaults.
function configure_external_certs {
	local eap_file="$RADIUS_PATH/mods-available/eap"
	local cert_ext_path="/etc/freeradius/certs/cert_ext"
	local private_ext_path="/etc/freeradius/certs/private_ext"
	local default_cert_dir="$RADIUS_PATH/certs"

	seed_external_certs_from_snakeoil "$cert_ext_path" "$private_ext_path"

	if [ -d "$cert_ext_path" ] && [ -d "$private_ext_path" ] && \
	   [ -f "$cert_ext_path/server.pem" ] && [ -f "$cert_ext_path/ca.pem" ] && \
	   [ -f "$private_ext_path/server.key" ]; then
		echo "External certificates found in $cert_ext_path and $private_ext_path, configuring EAP..."
		chown -R freerad:freerad "$cert_ext_path" "$private_ext_path"
		chmod -R 640 "$cert_ext_path"/*.pem "$private_ext_path"/*.key
		sed -i 's|private_key_file = .*|private_key_file = '"$private_ext_path"'/server.key|' "$eap_file"
		sed -i 's|certificate_file = .*|certificate_file = '"$cert_ext_path"'/server.pem|' "$eap_file"
		sed -i 's|ca_file = .*|ca_file = '"$cert_ext_path"'/ca.pem|' "$eap_file"
		echo "EAP configured to use external certificates."
	else
		# Incomplete external set: say exactly what is missing instead of the
		# generic "not found" message (Spec 015).
		if [ -f "$cert_ext_path/server.pem" ] || [ -f "$cert_ext_path/ca.pem" ] || [ -f "$private_ext_path/server.key" ]; then
			report_missing_cert_files "$cert_ext_path" "$private_ext_path"
		fi

		# Fallback: use Debian snakeoil certificates (valid for 10 years, part of ssl-cert package)
		if [ -f /etc/ssl/certs/ssl-cert-snakeoil.pem ] && [ -f /etc/ssl/private/ssl-cert-snakeoil.key ]; then
			echo "External certs not found — configuring EAP to use snakeoil certificates."
			# Ensure freerad user can read the private key
			usermod -aG ssl-cert freerad 2>/dev/null || true
			sed -i 's|private_key_file = .*|private_key_file = /etc/ssl/private/ssl-cert-snakeoil.key|' "$eap_file"
			sed -i 's|certificate_file = .*|certificate_file = /etc/ssl/certs/ssl-cert-snakeoil.pem|' "$eap_file"
			sed -i 's|ca_file = .*|ca_file = /etc/ssl/certs/ssl-cert-snakeoil.pem|' "$eap_file"
			echo "EAP configured to use snakeoil certificates."
		else
			echo "No external or snakeoil certificates found, using default FreeRADIUS certs."
			# Restore default certificate paths (in case they were previously set to external)
			sed -i 's|private_key_file = .*|private_key_file = '"$default_cert_dir"'/server.key|' "$eap_file"
			sed -i 's|certificate_file = .*|certificate_file = '"$default_cert_dir"'/server.pem|' "$eap_file"
			sed -i 's|ca_file = .*|ca_file = '"$default_cert_dir"'/ca.pem|' "$eap_file"
		fi
	fi
}

function init_freeradius {
	# Enable SQL in freeradius
	sed -i 's|driver = "rlm_sql_null"|driver = "rlm_sql_mysql"|' "$RADIUS_PATH/mods-available/sql"
	sed -i 's|dialect = "sqlite"|dialect = "mysql"|' "$RADIUS_PATH/mods-available/sql"
	sed -i 's|dialect = ${modules.sql.dialect}|dialect = "mysql"|' "$RADIUS_PATH/mods-available/sqlcounter" # avoid instantiation error
	configure_sql_tls
	sed -i 's|#\s*read_clients = yes|read_clients = yes|' "$RADIUS_PATH/mods-available/sql"
	# read_profiles/read_groups are required for daloRADIUS group management and
	# dynamic VLAN assignment (Tunnel-* attributes come from radgroupreply).
	sed -i 's|#\s*read_profiles = yes|read_profiles = yes|' "$RADIUS_PATH/mods-available/sql"
	sed -i 's|#\s*read_groups = yes|read_groups = yes|' "$RADIUS_PATH/mods-available/sql"
	fix_nas_ipv4_priority
	ln -sf "$RADIUS_PATH/mods-available/sql" "$RADIUS_PATH/mods-enabled/sql"
	ln -sf "$RADIUS_PATH/mods-available/sqlcounter" "$RADIUS_PATH/mods-enabled/sqlcounter"
	ln -sf "$RADIUS_PATH/mods-available/sqlippool" "$RADIUS_PATH/mods-enabled/sqlippool"
	enable_noresetcounter
	sed -i 's|instantiate {|instantiate {\nsql|' "$RADIUS_PATH/radiusd.conf" # mods-enabled does not ensure the right order

	# Enable tunneled reply so VLAN attributes travel inside the EAP/PEAP/TTLS tunnel
	# (required for WiFi Enterprise dynamic VLAN assignment).
	sed -i 's|use_tunneled_reply = no|use_tunneled_reply = yes|' "$RADIUS_PATH/mods-available/eap"

	# Enable dynamic VLAN assignment via post-auth (from radgroupreply)
	enable_vlan_post_auth

	# Log authentication request in radius-log file
	sed -i 's|auth = no|auth = yes|' "$RADIUS_PATH/radiusd.conf"
	# Sane default log setings for authentication
	sed -i 's|#\s*msg_goodpass =.*|msg_goodpass = "authenticationtype:\\"%{control:Auth-Type}\\";nasipv4address:\\"%{request:NAS-IP-Address}\\";nasipv6address:\\"%{request:NAS-IPv6-Address}\\";nasid:\\"%{request:NAS-Identifier}\\";srcipaddress:\\"%{request:Packet-Src-IP-Address}\\";nasport:\\"%{request:NAS-Port-Id}\\";nasporttype:\\"%{request:NAS-Port-Type}\\";vlan:\\"%{reply:Tunnel-Private-Group-Id}\\";calledstationid:\\"%{request:Called-Station-Id}\\";callingstationid:\\"%{request:Calling-Station-Id}\\";session_timeout:\\"%{reply:Session-Timeout}\\""|' \
	"$RADIUS_PATH/radiusd.conf"
	sed -i 's|#\s*msg_badpass =.*|msg_badpass = "authenticationtype:\\"%{control:Auth-Type}\\";nasipv4address:\\"%{request:NAS-IP-Address}\\";nasipv6address:\\"%{request:NAS-IPv6-Address}\\";nasid:\\"%{request:NAS-Identifier}\\";srcipaddress:\\"%{request:Packet-Src-IP-Address}\\";nasport:\\"%{request:NAS-Port-Id}\\";nasporttype:\\"%{request:NAS-Port-Type}\\";calledstationid:\\"%{request:Called-Station-Id}\\";callingstationid:\\"%{request:Calling-Station-Id}\\""|' \
	"$RADIUS_PATH/radiusd.conf"

	# Enable status in freeadius
	ln -sf "$RADIUS_PATH/sites-available/status" "$RADIUS_PATH/sites-enabled/status"

	# Set Database connection
	sql_config_set "server" "$MYSQL_HOST"
	sql_config_set "port" "$MYSQL_PORT"
	sed -i "1,\$s/radius_db.*/radius_db=\"$(escape_sed_replacement "$MYSQL_DATABASE")\"/g" "$RADIUS_PATH/mods-available/sql"
	sql_config_set "password" "$MYSQL_PASSWORD"
	sql_config_set "login" "$MYSQL_USER"

	# Cap the SQL connection pool (prevent exhausting MariaDB max_connections)
	configure_sql_pool

	if [ -n "$DEFAULT_CLIENT_SECRET" ]; then
		sed -i "s|testing123|$(escape_sed_replacement "$DEFAULT_CLIENT_SECRET")|" "$RADIUS_PATH/mods-available/sql"
	fi

	chown root:freerad "$RADIUS_PATH/mods-available/sql"
	chmod 0640 "$RADIUS_PATH/mods-available/sql"
	echo "freeradius initialization completed."
}

function enable_noresetcounter {
	local freeradius_default_tmp
	freeradius_default_tmp=$(mktemp) || {
		echo "Failed to create temporary file."
		exit 1
	}

	# Enforce Max-All-Session limits through FreeRADIUS sqlcounter.
	# The sqlcounter module must run in authorize; enabling mods-enabled/sqlcounter alone is not enough.
	if grep -q "^[[:space:]]*noresetcounter[[:space:]]*$" "$RADIUS_PATH/sites-available/default"; then
		rm -f "$freeradius_default_tmp"
		return
	fi

	if ! awk '
		BEGIN { in_authorize = 0; added = 0 }
		/^authorize[[:space:]]*[{]/ { in_authorize = 1 }
		in_authorize && !added && /^[[:space:]]*-sql$/ {
			print
			print "\tnoresetcounter"
			added = 1
			next
		}
		/^authenticate[[:space:]]*[{]/ { in_authorize = 0 }
		{ print }
		END { exit added ? 0 : 1 }
	' "$RADIUS_PATH/sites-available/default" > "$freeradius_default_tmp"; then
		rm -f "$freeradius_default_tmp"
		echo "Failed to add noresetcounter to FreeRADIUS authorize section."
		exit 1
	fi
	mv "$freeradius_default_tmp" "$RADIUS_PATH/sites-available/default"
}
function enable_sql_session_tracking {
	local freeradius_default_tmp
	freeradius_default_tmp=$(mktemp) || {
		echo "Failed to create temporary file."
		exit 1
	}

	# Enforce Simultaneous-Use limits with SQL-backed session tracking.
	# The SQL module must run in the session section; enabling mods-enabled/sql
	# alone is not enough. sql_session_start creates an accounting row at
	# Access-Accept time to reduce the race before Accounting-Start arrives.
	if ! awk '
		BEGIN { in_session = 0; in_post_auth = 0; session_sql = 0; sql_session_start = 0 }
		/^session[[:space:]]*[{]/ { in_session = 1 }
		in_session && /^[[:space:]]*#[[:space:]]*sql[[:space:]]*$/ {
			print "	sql"
			session_sql = 1
			next
		}
		in_session && /^[[:space:]]*sql[[:space:]]*$/ { session_sql = 1 }
		in_session && /^}/ { in_session = 0 }

		/^post-auth[[:space:]]*[{]/ { in_post_auth = 1 }
		in_post_auth && /^[[:space:]]*#[[:space:]]*sql_session_start[[:space:]]*$/ {
			print "	sql_session_start"
			sql_session_start = 1
			next
		}
		in_post_auth && /^[[:space:]]*sql_session_start[[:space:]]*$/ { sql_session_start = 1 }
		in_post_auth && /^}/ { in_post_auth = 0 }

		{ print }
		END { exit (session_sql && sql_session_start) ? 0 : 1 }
	' "$RADIUS_PATH/sites-available/default" > "$freeradius_default_tmp"; then
		rm -f "$freeradius_default_tmp"
		echo "Failed to enable SQL session tracking in FreeRADIUS."
		exit 1
	fi
	mv "$freeradius_default_tmp" "$RADIUS_PATH/sites-available/default"
}


function enable_group_nas_restrictions {
	local freeradius_default_tmp
	freeradius_default_tmp=$(mktemp) || {
		echo "Failed to create temporary file."
		exit 1
	}

	# Enforce daloRADIUS group/profile NAS restrictions stored in radgroupcheck.
	# FreeRADIUS uses radgroupcheck to decide whether group reply items apply; it
	# does not automatically reject a user who already authenticated via radcheck.
	# This policy rejects users when their SQL group has NAS-IP-Address == rows
	# and the request NAS-IP-Address does not match any of those allowed values.
	if grep -q "daloRADIUS group NAS restriction policy" "$RADIUS_PATH/sites-available/default"; then
		rm -f "$freeradius_default_tmp"
		return
	fi

	if ! awk '
		BEGIN { added = 0 }
		{
			print
			if (!added && /^[[:space:]]*noresetcounter[[:space:]]*$/) {
				print ""
				print "\t\t# daloRADIUS group NAS restriction policy"
				print "\t\t# Enforce radgroupcheck NAS-IP-Address == restrictions as an"
				print "\t\t# authentication deny rule for users assigned to SQL groups."
				print "\t\tif (&request:NAS-IP-Address) {"
				print "\t\t\tif (\"%{sql:SELECT COUNT(*) FROM radusergroup ug JOIN radgroupcheck gc ON gc.groupname = ug.groupname WHERE ug.username = '\''%{User-Name}'\'' AND gc.attribute = '\''NAS-IP-Address'\'' AND gc.op = '\''=='\''}\" != \"0\") {"
				print "\t\t\t\tif (\"%{sql:SELECT COUNT(*) FROM radusergroup ug JOIN radgroupcheck gc ON gc.groupname = ug.groupname WHERE ug.username = '\''%{User-Name}'\'' AND gc.attribute = '\''NAS-IP-Address'\'' AND gc.op = '\''=='\'' AND gc.value = '\''%{NAS-IP-Address}'\''}\" == \"0\") {"
				print "\t\t\t\t\treject"
				print "\t\t\t\t}"
				print "\t\t\t}"
				print "\t\t}"
				added = 1
			}
		}
		END { exit added ? 0 : 1 }
	' "$RADIUS_PATH/sites-available/default" > "$freeradius_default_tmp"; then
		rm -f "$freeradius_default_tmp"
		echo "Failed to add daloRADIUS group NAS restriction policy to FreeRADIUS authorize section."
		exit 1
	fi
	mv "$freeradius_default_tmp" "$RADIUS_PATH/sites-available/default"
}

# ---------------------------------------------------------------------------
# VLAN post-auth - Dynamic VLAN assignment from radgroupreply
# Uses sed to add VLAN block inside post-auth section.
# ---------------------------------------------------------------------------
function enable_vlan_post_auth {
	# Remove any previously inserted block first, so re-running is idempotent
	# and picks up attributes added to the block over time.
	sed -i '/^[[:space:]]*# VLAN CONFIG/,/^[[:space:]]*Post-Auth-Type REJECT/{
		/^[[:space:]]*Post-Auth-Type REJECT/!d
	}' "$RADIUS_PATH/sites-available/default"

	# Insert VLAN block before the first Post-Auth-Type section inside post-auth
	sed -i '/^[[:space:]]*Post-Auth-Type REJECT/{
		i\
	# VLAN CONFIG - Dynamic VLAN assignment from radgroupreply\n\
	if (reply:Tunnel-Private-Group-Id) {\n\
		# already set by authorize/sql\n\
	} else {\n\
		update reply {\n\
			Tunnel-Private-Group-Id := "%{sql:SELECT value FROM radgroupreply WHERE attribute='\''Tunnel-Private-Group-Id'\'' AND groupname = (SELECT groupname FROM radusergroup WHERE username = '\''%{User-Name}'\'' LIMIT 1)}"\n\
		}\n\
	}\n\
	if ("%{sql:SELECT value FROM radgroupreply WHERE attribute='\''Session-Timeout'\'' AND groupname = (SELECT groupname FROM radusergroup WHERE username = '\''%{User-Name}'\'' LIMIT 1)}" != "") {\n\
		update reply {\n\
			Session-Timeout := "%{sql:SELECT value FROM radgroupreply WHERE attribute='\''Session-Timeout'\'' AND groupname = (SELECT groupname FROM radusergroup WHERE username = '\''%{User-Name}'\'' LIMIT 1)}"\n\
		}\n\
	}\n\
	if ("%{sql:SELECT value FROM radgroupreply WHERE attribute='\''Acct-Interim-Interval'\'' AND groupname = (SELECT groupname FROM radusergroup WHERE username = '\''%{User-Name}'\'' LIMIT 1)}" != "") {\n\
		update reply {\n\
			Acct-Interim-Interval := "%{sql:SELECT value FROM radgroupreply WHERE attribute='\''Acct-Interim-Interval'\'' AND groupname = (SELECT groupname FROM radusergroup WHERE username = '\''%{User-Name}'\'' LIMIT 1)}"\n\
		}\n\
	}\n\
\n\
	update reply {\n\
		Tunnel-Type := VLAN\n\
		Tunnel-Medium-Type := IEEE-802\n\
		Tunnel-Private-Group-Id := "%{reply:Tunnel-Private-Group-Id}"\n\
	}\n
	}' "$RADIUS_PATH/sites-available/default"

	echo "VLAN post-auth enabled."
}

# ---------------------------------------------------------------------------
# Fork evolutives are applied via SQL artifacts (ADR-0008 - init only calls):
#   - docker/freeradius/migrations/001-nas-client.sql    (NAS auto-register, owner: FreeRADIUS)
#   - docker/daloradius/migrations/NNN-radhuntgroup.sql  (daloRADIUS table, owner: daloRADIUS, commit 4d)
# The init reads each artifact, substitutes runtime variables, and executes it.
# ---------------------------------------------------------------------------
function apply_fork_migrations {
	local migrations_dir="$1"
	[ -d "$migrations_dir" ] || return 0

	for sql_file in "$migrations_dir"/*.sql; do
		[ -f "$sql_file" ] || continue
		echo "Applying fork migration: $(basename "$sql_file")"

		local tmpfile
		tmpfile=$(mktemp) || { echo "Failed to create temp file." >&2; exit 1; }
		sed -e "s|\${CONTAINER_CIDR}|$(escape_sed_replacement "${container_cidr:-}")|g" \
		    -e "s|\${CLIENT_SECRET}|$(escape_sed_replacement "$DEFAULT_CLIENT_SECRET")|g" \
		    "$sql_file" > "$tmpfile"
		mysql_radius < "$tmpfile"
		rm -f "$tmpfile"
	done
}

function init_database {
	# Standard FreeRADIUS schemas (upstream) - keep them pristine.
	mysql_radius < "$RADIUS_PATH/mods-config/sql/main/mysql/schema.sql"
	mysql_radius < "$RADIUS_PATH/mods-config/sql/ippool/mysql/schema.sql"

	# Fork evolutives as SQL artifacts (ADR-0008 - init only calls):
	#   - docker/freeradius/migrations/001-nas-client.sql (NAS auto-register)
	apply_fork_migrations "$RADIUS_ARTIFACTS_DIR"

	echo "Database initialization for freeradius completed."
}

function wait_for_mysql {
	while ! mysqladmin --defaults-extra-file="$MYSQL_DEFAULTS_FILE" ping --silent; do
		echo "Waiting for mysql ($MYSQL_HOST)..."
		sleep "$MYSQL_WAIT_INTERVAL"
	done
}

echo "Starting freeradius..."
create_mysql_defaults_file
wait_for_mysql

# Container network info (needed by the NAS client artifact)
container_ip_address=$(ifconfig eth0 2>/dev/null | awk '/inet /{ print $2; exit }')
container_netmask=$(ifconfig eth0 2>/dev/null | awk '/netmask/{ print $4; exit }')
container_cidr=$(ipcalc "$container_ip_address" "$container_netmask" 2>/dev/null | awk '/Network/{ print $2; exit }')

INIT_LOCK=/data/.freeradius_init_done
if test -f "$INIT_LOCK"; then
	# Lock file exists, but verify that FreeRADIUS is actually configured
	# This handles the case where containers are recreated but volumes persist
	if test -L "$RADIUS_PATH/mods-enabled/sql" && grep -q "rlm_sql_mysql" "$RADIUS_PATH/mods-available/sql" 2>/dev/null; then
		enable_noresetcounter
		ln -sf "$RADIUS_PATH/sites-available/status" "$RADIUS_PATH/sites-enabled/status"
		echo "Init lock file exists and FreeRADIUS is properly configured, skipping initial setup."
	else
		echo "Init lock file exists but FreeRADIUS configuration is missing, reinitializing..."
		rm -f "$INIT_LOCK"
		init_freeradius
		date > "$INIT_LOCK"
	fi
else
	init_freeradius
	date > "$INIT_LOCK"
fi

# Apply SQL pool limits on every start. The init lock file (persisted in
# /data and carried over from old deployments) makes the block above skip
# init_freeradius, so this must run unconditionally to survive rebuilds.
configure_sql_pool

# Re-apply the VLAN post-auth block on every start for the same reason: it
# carries Tunnel-* plus Session-Timeout and Acct-Interim-Interval read from
# radgroupreply.
enable_vlan_post_auth

# Ensure Max-All-Session is enforced before FreeRADIUS starts, including after
# lock-file and reinitialization paths.
if test -L "$RADIUS_PATH/mods-enabled/sqlcounter"; then
	enable_noresetcounter
fi

if test -L "$RADIUS_PATH/mods-enabled/sql"; then
	enable_sql_session_tracking
	enable_group_nas_restrictions
fi

DB_LOCK=/data/.db_init_done
if test -f "$DB_LOCK"; then
	echo "Database lock file exists, skipping initial setup of mysql database."
	# Always apply fork migrations (idempotent) so new artifacts apply after upgrades.
	apply_fork_migrations "$RADIUS_ARTIFACTS_DIR"
else
	if tables_exist "radcheck" "radacct" "nas"; then
		echo "Existing FreeRADIUS database schema detected, skipping initial setup of mysql database."
		apply_fork_migrations "$RADIUS_ARTIFACTS_DIR"
	else
		init_database
	fi
	date > "$DB_LOCK"
fi

prepare_freeradius_logs

# Apply EAP cert config on every start (survives container rebuilds)
# Cadena de preferencia: externos (cert_ext/private_ext) → snakeoil → default
configure_external_certs

# start freeradius in foreground mode
freeradius -f "$@" &
RADIUS_PID=$!

# Record the PID so the logrotate policy can send SIGHUP to reopen the log.
mkdir -p /var/run
echo "$RADIUS_PID" > /var/run/radiusd.pid

# Start the periodic logrotate runner (Spec 014). Containers have no cron.
/app/logrotate-loop.sh &
LOGROTATE_PID=$!

# Start the orphan-session cleanup runner (Spec 012). The cleanup script itself
# is idempotent and serialized with a database advisory lock.
/app/scripts/session-cleanup-loop.sh &
CLEANUP_PID=$!

tail -F /var/log/freeradius/radius.log &
TAIL_PID=$!

# trap SIGINT/SIGTERM and forward to both processes
_term() {
  echo "Caught signal - shutting down..."
  kill -TERM "$RADIUS_PID" 2>/dev/null
  kill -TERM "$TAIL_PID" 2>/dev/null
  kill -TERM "$LOGROTATE_PID" 2>/dev/null
  kill -TERM "$CLEANUP_PID" 2>/dev/null
  wait "$RADIUS_PID"
  wait "$TAIL_PID"
  exit 0
}
trap _term INT TERM

set +e
wait "$RADIUS_PID"
RADIUS_STATUS=$?
set -e
# if freeradius dies, kill the tail and exit with its code
kill -TERM "$TAIL_PID" 2>/dev/null
kill -TERM "$LOGROTATE_PID" 2>/dev/null
kill -TERM "$CLEANUP_PID" 2>/dev/null
wait "$TAIL_PID" 2>/dev/null
exit "$RADIUS_STATUS"
