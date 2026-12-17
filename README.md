# Keycloak anonymized dump: Clever Cloud task

A Clever Cloud **Linux** application in **task** mode that:

1. dumps the linked PostgreSQL add-on (Keycloak database) with [Greenmask](https://greenmask.io), transforming rows **on the fly** (no clear-text data written to disk);
2. uploads the result to the linked **Cellar** add-on with `s3cmd`.

Then the instance stops. Everything is configured with environment variables.

## Files

| File | Role |
|---|---|
| `mise.toml` | Installs Greenmask (GitHub release) during the Clever Cloud build |
| `run.sh` | Task entrypoint (`CC_RUN_COMMAND`) |
| `greenmask.yml` | Anonymization rules, driven by `GM_*` variables computed by `run.sh` |

## Deployment

```bash
# 1. Application in task mode (the command becomes CC_RUN_COMMAND)
clever create --type linux --task "./run.sh" keycloak-anon-dump

# 2. Link the add-ons: Keycloak database + Cellar
clever service link-addon <keycloak-postgresql-addon>
clever service link-addon <cellar-addon>

# 3. Settings
clever env set GREENMASK_GLOBAL_SALT "$(openssl rand -hex 32)"   # keep a copy in your vault
clever env set CELLAR_BUCKET keycloak-dumps

# 4. The bucket must exist (a new Cellar add-on has none)
s3cmd mb s3://keycloak-dumps        # with the add-on's s3cfg, or via the Cellar explorer in the Console

# 5. Deploy = first run
clever deploy
```

To run it again: `clever restart --app <app_id>`. To schedule it, use a cron job in **another** application (`clevercloud/cron.json` is not executed for tasks):

```json
["0 3 * * * bash -l -c 'clever restart --app $TASK_APP_ID --quiet'"]
```

That application needs `CLEVER_TOKEN`, `CLEVER_SECRET` and `TASK_APP_ID`. `CC_RUN_SUCCEEDED_HOOK` and `CC_RUN_FAILED_HOOK` can be used for notifications.

## Environment variables

### Provided by the linked add-ons

| Variable | Used for |
|---|---|
| `POSTGRESQL_ADDON_URI` | Database to dump (default for `SRC_URI`) |
| `CELLAR_ADDON_HOST`, `CELLAR_ADDON_KEY_ID`, `CELLAR_ADDON_KEY_SECRET` | Upload with s3cmd |

### Required

| Variable | Description |
|---|---|
| `GREENMASK_GLOBAL_SALT` | Hash salt, ≥ 32 hex characters. Same salt = same pseudonyms from one dump to the next. |
| `CELLAR_BUCKET` | Existing bucket in the Cellar add-on |

### Optional

| Variable | Default | Description |
|---|---|---|
| `SRC_URI` | `$POSTGRESQL_ADDON_URI` | Source database. **Recommended**: the URI of a read-only user (Greenmask only reads). |
| `KC_SCHEMA` | `public` | Keycloak schema |
| `CELLAR_PREFIX` | `keycloak-anon` | Prefix (folder) in the bucket |
| `UPLOAD_FORMAT` | `tar` | `tar`: Greenmask dump (pg_dump directory format) in one `.tar` object. `sql`: gzipped plain SQL script (`.sql.gz`), loadable with `psql`; needs `pg_restore` on the instance. |
| `PG_BIN_PATH` | directory of `pg_dump` in `PATH` | Location of `pg_dump` (and `pg_restore` for `UPLOAD_FORMAT=sql`) |

> ⚠️ Greenmask maps environment variables onto its configuration keys. Never define a variable named `DUMP`, `RESTORE`, `STORAGE`, `LOG`, `COMMON` or `VALIDATE`: it would replace a whole configuration section. `run.sh` refuses to start if one is set.

## Result in Cellar

```
s3://<bucket>/keycloak-anon/
├── keycloak-anon-20261217T030000Z-1797542979689.tar         # UPLOAD_FORMAT=tar
└── keycloak-anon-20261219T030000Z-1797715781912.sql.gz      # UPLOAD_FORMAT=sql
```

A `.sql.gz` dump loads into an **empty** database (it does not contain `CREATE SCHEMA public`, nor owners or grants):

```bash
gunzip -c keycloak-anon-….sql.gz | psql -v ON_ERROR_STOP=1 "$DEV_URI"
```

Names start with a UTC timestamp. Old dumps are never deleted: clean up the bucket yourself.

## What is anonymized

- **Users**: deterministic pseudonyms `user_<hash>` and `user_<hash>@example.invalid`, plus fake first and last names. Service accounts keep their name.
- **User attributes**: allow-list (`locale`, `is_temporary_admin`, `terms_and_conditions`), all others are masked. Edit the list in `greenmask.yml` (`&attr_masked`).
- **Passwords**: replaced by the hash of `anonymized`. OTP and WebAuthn are deleted.
- **Federated identities**: hashed, tokens emptied.
- **Realm keys**: removed. Keycloak regenerates them on first use.
- **Secrets**: client (`anonymized-client-secret`), IdP, SMTP and LDAP secrets are replaced.
- **Runtime data**: sessions, revoked tokens, JGroups data, and user and admin events are never exported.

**Not changed**: UUIDs, and group, organization and client names.

**Not exported**: the rows of extension tables such as PostGIS's `spatial_ref_sys` (often installed in `public` on managed PostgreSQL). The dump does not recreate the extension, so loading those rows would fail with `relation "public.spatial_ref_sys" does not exist`.

## Admin access after loading a dump

Master realm admins are pseudonymized like every other user, so the original admin accounts no longer exist under their real names. After loading a dump, create a temporary admin with Keycloak's [bootstrap admin recovery](https://www.keycloak.org/server/bootstrap-admin-recovery), on the database that holds the dump:

```bash
export KC_BOOTSTRAP_ADMIN_PASSWORD='<password>'
kc.sh bootstrap-admin user --username tmp-admin --password:env KC_BOOTSTRAP_ADMIN_PASSWORD
```

Run it with the same database settings as the server (`--db-url`, `KC_DB_*`…). Add `--optimized` if the server image is already built. Delete the temporary admin once a permanent one exists. Pseudonymized master admins can also still log in with the password `anonymized`, if their pseudonym is known.

## Before the first production run

Clever Cloud's documentation does not say whether `pg_dump` is installed on Linux instances, nor which version. `run.sh` stops with an explicit message if `pg_dump` is missing. `pg_dump` must not be older than the server (pg_dump refuses to run otherwise). If needed, install the client tools yourself and set `PG_BIN_PATH`.
