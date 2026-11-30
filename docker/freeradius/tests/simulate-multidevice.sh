#!/usr/bin/env bash
# simulate-multidevice.sh - Reproduce multi-device scenarios against FreeRADIUS.
#
# Purpose: prove that a user WITHOUT a per-user Simultaneous-Use limit can open
# several concurrent sessions (multi-device) without connection errors, and that
# a user WITH Simultaneous-Use=1 is rejected on the second device. It also
# exercises the SQL connection pool under a burst.
#
# Run from the server (host with docker access), not inside the container:
#   bash docker/freeradius/tests/simulate-multidevice.sh
#
# Environment overrides:
#   RADIUS_CT=radius MYSQL_CT=radius-mysql MYSQL_DB=radius MYSQL_USER=radius
#   MYSQL_PASS_FILE=/srv/daloradius/secrets/db/mysql_password
#   DEVICES=5 BURST=50
#
# The script creates temporary users (`sim_multi_ok`, `sim_multi_limit`) and
# removes them (users, group links, accounting, post-auth) on exit.

set -uo pipefail

RADIUS_CT=${RADIUS_CT:-radius}
MYSQL_CT=${MYSQL_CT:-radius-mysql}
MYSQL_DB=${MYSQL_DB:-radius}
MYSQL_USER=${MYSQL_USER:-radius}
MYSQL_PASS_FILE=${MYSQL_PASS_FILE:-/srv/daloradius/secrets/db/mysql_password}
RADIUS_AUTH=${RADIUS_AUTH:-127.0.0.1:1812}
RADIUS_ACCT=${RADIUS_ACCT:-127.0.0.1:1813}
DEVICES=${DEVICES:-5}
BURST=${BURST:-50}

USER_OK=sim_multi_ok
USER_LIMIT=sim_multi_limit
PASS_OK=SimPass123
PASS_LIMIT=SimPass456

fail() { echo "ERROR: $*" >&2; exit 1; }

[ -r "$MYSQL_PASS_FILE" ] || fail "no puedo leer $MYSQL_PASS_FILE"
MYSQL_PASS=$(cat "$MYSQL_PASS_FILE")

sql() { docker exec -i "$MYSQL_CT" mariadb -N -B -u "$MYSQL_USER" -p"$MYSQL_PASS" "$MYSQL_DB" -e "$1"; }
sqlq() { docker exec -i "$MYSQL_CT" mariadb -N -B -u "$MYSQL_USER" -p"$MYSQL_PASS" "$MYSQL_DB" -e "$1" 2>/dev/null; }

SECRET=$(docker exec "$RADIUS_CT" sh -c "awk '/^client localhost/,/^}/' /etc/freeradius/clients.conf | sed -n 's/.*secret[[:space:]]*=[[:space:]]*//p' | head -1 | tr -d '\"'" 2>/dev/null)
[ -n "${SECRET:-}" ] || SECRET=testing123

rad_auth() { # user pass calling-id nas-port
	printf 'User-Name=%s,User-Password=%s,Calling-Station-Id=%s,NAS-Port-Id=%s\n' "$1" "$2" "$3" "$4" \
		| docker exec -i "$RADIUS_CT" radclient -r 1 -t 3 "$RADIUS_AUTH" auth "$SECRET" 2>&1
}
rad_acct() { # user status sessionid calling-id
	printf 'User-Name=%s,Acct-Status-Type=%s,Acct-Session-Id=%s,Calling-Station-Id=%s\n' "$1" "$2" "$3" "$4" \
		| docker exec -i "$RADIUS_CT" radclient -r 1 -t 3 "$RADIUS_ACCT" acct "$SECRET" 2>&1
}

cleanup() {
	sqlq "DELETE FROM radcheck WHERE username IN ('$USER_OK','$USER_LIMIT');" >/dev/null
	sqlq "DELETE FROM radusergroup WHERE username IN ('$USER_OK','$USER_LIMIT');" >/dev/null
	sqlq "DELETE FROM radacct WHERE username IN ('$USER_OK','$USER_LIMIT');" >/dev/null
	sqlq "DELETE FROM radpostauth WHERE username IN ('$USER_OK','$USER_LIMIT');" >/dev/null
	rm -rf "${TMPDIR_SIM:-}" 2>/dev/null
}
TMPDIR_SIM=$(mktemp -d)
trap cleanup EXIT

echo "== 1. Estado de Simultaneous-Use =="
_GLOBAL=$(sqlq "SELECT COUNT(*) FROM radgroupcheck WHERE attribute='Simultaneous-Use';")
echo "   radgroupcheck (global): ${_GLOBAL:-0} filas (0 = no global)"
echo "   radcheck (por usuario): $(sqlq "SELECT COUNT(*) FROM radcheck WHERE attribute='Simultaneous-Use';") filas"

echo "== 2. Creando usuarios de prueba =="
sql "INSERT INTO radcheck (username,attribute,op,value) VALUES
  ('$USER_OK','Cleartext-Password',':=','$PASS_OK'),
  ('$USER_LIMIT','Cleartext-Password',':=','$PASS_LIMIT')
  ON DUPLICATE KEY UPDATE value=VALUES(value);"
sql "INSERT INTO radcheck (username,attribute,op,value) VALUES ('$USER_LIMIT','Simultaneous-Use',':=','1')
  ON DUPLICATE KEY UPDATE value='1';"
sql "INSERT INTO radusergroup (username,groupname,priority) VALUES
  ('$USER_OK','VLAN20',1),('$USER_LIMIT','VLAN20',1);"
echo "   creados: $USER_OK (sin límite), $USER_LIMIT (Simultaneous-Use=1)"

echo "== 3. $DEVICES dispositivos concurrentes para $USER_OK (sin límite) =="
for i in $(seq 1 "$DEVICES"); do
	( rad_auth "$USER_OK" "$PASS_OK" "AA-BB-CC-DD-EE-0$i" "dev$i" > "$TMPDIR_SIM/ok$i.out" 2>&1 ) &
done
wait
OK_ACCEPT=$(grep -l 'Access-Accept' "$TMPDIR_SIM"/ok*.out 2>/dev/null | wc -l | tr -d ' ')
echo "   Access-Accept: $OK_ACCEPT / $DEVICES"
grep -h 'Received' "$TMPDIR_SIM"/ok*.out 2>/dev/null | sed 's/^/   /'

echo "== 4. Accounting-Start por dispositivo (sesiones quedan abiertas) =="
for i in $(seq 1 "$DEVICES"); do
	( rad_acct "$USER_OK" Start "sim-ok-$i" "AA-BB-CC-DD-EE-0$i" > "$TMPDIR_SIM/acct$i.out" 2>&1 ) &
done
wait
OPEN=$(sqlq "SELECT COUNT(*) FROM radacct WHERE username='$USER_OK' AND acctstoptime IS NULL;")
echo "   sesiones abiertas en radacct: ${OPEN:-0}"

echo "== 5. Re-auth con sesiones abiertas (no debe rechazar) =="
for i in 1 2; do
	rad_auth "$USER_OK" "$PASS_OK" "AA-BB-CC-DD-EE-1$i" "extra$i" | grep 'Received' | sed 's/^/   /'
done

echo "== 6. Usuario CON Simultaneous-Use=1 (debe rechazar el 2do dispositivo) =="
rad_acct "$USER_LIMIT" Start "sim-lim-1" "AA-BB-CC-DD-EE-20" > /dev/null 2>&1
sleep 1
echo -n "   dispositivo 1: "; rad_auth "$USER_LIMIT" "$PASS_LIMIT" "AA-BB-CC-DD-EE-20" "lim1" | grep 'Received'
echo -n "   dispositivo 2: "; rad_auth "$USER_LIMIT" "$PASS_LIMIT" "AA-BB-CC-DD-EE-21" "lim2" | grep 'Received'

echo "== 7. Burst de $BURST auths para $USER_OK =="
: > "$TMPDIR_SIM/burst_results"
for i in $(seq 1 "$BURST"); do
	( rad_auth "$USER_OK" "$PASS_OK" "AA-BB-CC-DD-EE-$i" "burst$i" | grep -c 'Access-Accept' >> "$TMPDIR_SIM/burst_results" ) &
	if [ $((i % 10)) -eq 0 ]; then wait; fi
done
wait
BURST_OK=$(awk '{s+=$1} END{print s+0}' "$TMPDIR_SIM/burst_results")
echo "   Access-Accept en burst: $BURST_OK / $BURST"

echo "== 8. Pool y conexiones tras burst =="
sqlq "SHOW STATUS LIKE 'Threads_connected'; SHOW STATUS LIKE 'Max_used_connections'; SHOW VARIABLES LIKE 'max_connections';" | sed 's/^/   /'
POOL_ERR=$(docker logs "$RADIUS_CT" --since 10m 2>&1 | grep -ciE 'no connections available|too many connections' || true)
echo "   errores de pool en logs (10m): ${POOL_ERR}"

echo "== 9. Resultado =="
STATUS=0
if [ "$OK_ACCEPT" -eq "$DEVICES" ]; then echo "   PASS: $USER_OK aceptó los $DEVICES dispositivos"; else echo "   FAIL: $USER_OK aceptó $OK_ACCEPT/$DEVICES"; STATUS=1; fi
if [ "${OPEN:-0}" -ge "$DEVICES" ]; then echo "   PASS: $OPEN sesiones abiertas conviven"; else echo "   FAIL: solo $OPEN sesiones abiertas"; STATUS=1; fi
if [ "$BURST_OK" -eq "$BURST" ]; then echo "   PASS: burst $BURST/$BURST sin errores"; else echo "   FAIL: burst $BURST_OK/$BURST"; STATUS=1; fi
if [ "${POOL_ERR:-0}" -eq 0 ]; then echo "   PASS: sin errores de pool"; else echo "   WARN: $POOL_ERR errores de pool"; fi

exit "$STATUS"
