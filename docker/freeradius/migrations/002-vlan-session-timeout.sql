-- 002-vlan-session-timeout.sql - default Session-Timeout for the VLAN groups
--
-- Owner: FreeRADIUS service (docker/freeradius/)
-- Purpose: give the VLAN groups a default one-hour session limit so that
--          clients cannot keep a session open for days. Without it,
--          003-interim-interval.sql finds no group with Session-Timeout and
--          does nothing, and the reply carries an empty Session-Timeout.
--
-- Scope: every group whose name starts with VLAN. The deployment names groups
--        descriptively (e.g. "VLAN10 (Administracion Cardenales)",
--        "VLAN20 (Prensa)"), so matching an exact list of bare "VLANnn" names
--        never matches. A group that does not exist is NOT created: this only
--        fills in the timeout for groups the operator already created.
--
-- Idempotent: a group that already has Session-Timeout (any value) is skipped,
--             so an operator override wins.
--
-- Applied by: docker/freeradius/init-freeradius.sh (apply_fork_migrations)
-- Order: *.sql is applied alphabetically, so this runs before
--        003-interim-interval.sql and 003 sees the rows created here.

INSERT INTO radgroupreply (groupname, attribute, op, value)
SELECT DISTINCT g.groupname, 'Session-Timeout', ':=', '3600'
FROM radgroupreply AS g
WHERE g.groupname LIKE 'VLAN%'
  AND NOT EXISTS (
    SELECT 1
    FROM radgroupreply AS existing
    WHERE existing.groupname = g.groupname
      AND existing.attribute = 'Session-Timeout'
);
