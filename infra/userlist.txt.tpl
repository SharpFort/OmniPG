-- Optional PgBouncer userlist role contract (SCRAM passthrough).
-- Note: In the 3-plane architecture, PostgREST x3 and Logto connect directly to PG 5432.
-- If PgBouncer is enabled for auxiliary tooling, generate verifiers from pg_authid via:
--   sudo -u postgres ./scripts/pgbouncer-userlist-scram.sh app_owner,logto \
--     > /etc/pgbouncer/userlist.txt && psql -p 6432 -U app_owner -d pgbouncer -c RELOAD
"app_owner"
"logto"
