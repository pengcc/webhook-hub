# Deployment

Production runs on a single VPS (Ubuntu 24.04, arm64) with Docker Compose.
Caddy and Postgres are shared infrastructure in `infra/`; each project joins
two networks from its own compose file. Real secrets exist only in `.env`
files on the VPS and never enter this repository.

## Layout on the VPS

| Path | Contents |
| --- | --- |
| `/opt/webhook-hub` | a clone of this repository, branch `main`, updated with `git pull --ff-only` |
| `/opt/webhook-hub/deploy/infra/.env` | the real secrets for infra: ignored by git, mode 600, never committed |
| `/opt/webhook-hub/deploy/webhook-hub/.env` | the real secrets for the application, same rules |

There is no second copy of the deployment files: infra and the application run
straight from the clone, so the VPS cannot drift from the repository and only
reviewed `main` runs.

## infra

`infra/compose.yaml` runs:

- **Caddy**: terminates TLS (Let's Encrypt, HTTP-01 on port 80) and forwards to
  the application. Only TCP 80 and 443 are published; UDP 443 (HTTP/3) is not
  open in the OCI security list or the host firewall.
- **Postgres 17**: no published ports. `infra/initdb/10-webhook-hub.sh` creates
  the `webhook_hub` role and database on first start (an empty data directory).
  Every project gets its own role and database, and only that role can connect
  to its database.

Both services have memory limits (Caddy 64 MB, Postgres 512 MB) and rotated
logs.

### Networks

| Network | Members | Purpose |
| --- | --- | --- |
| `edge` | Caddy and every application | Caddy forwards requests to applications |
| `db` | Postgres and every application | applications reach the database |

Caddy is not on `db`, so the internet-facing container cannot reach Postgres.
`db` is `internal`: containers on it have no route out of the host unless they
are also on another network.

An application's compose file joins both as external networks and reaches the
database at host `postgres`, port 5432:

```yaml
networks:
  edge: { external: true }
  db: { external: true }
```

Service names on `edge` and `db` are shared by every project, so give each
project's service a unique name (the application is `webhook-hub`, which is
the name the Caddyfile forwards to).

### First start

1. Clone the repository (the repository is public, so no credentials are
   needed). Check `git --version` first and install git with apt if it is
   missing:

   ```bash
   sudo mkdir -p /opt/webhook-hub && sudo chown "$USER": /opt/webhook-hub
   git clone https://github.com/pengcc/webhook-hub.git /opt/webhook-hub
   ```

2. In `/opt/webhook-hub/deploy/infra`, create `.env` from `.env.example` with
   real passwords (`openssl rand -base64 24`) and restrict it with
   `chmod 600 .env`.
3. Optional dry run of certificate issuance: set `ACME_CA` in `.env` to the
   Let's Encrypt staging directory (append the line once; how Compose
   treats a duplicated key was not tested), start, check, then delete that
   line and run `sudo docker compose up -d` again, which recreates only
   Caddy. Staging certificates are not trusted by browsers.
4. From `/opt/webhook-hub/deploy/infra`: `sudo docker compose up -d`.
5. Check: `sudo docker compose ps`, and `curl -I https://lab-2026.duckdns.org`.
   Until the application runs, Caddy answers 502 once it has a certificate
   (confirmed on the VPS), and `http://` redirects to https with a 308.

### Updating

```bash
cd /opt/webhook-hub && git pull --ff-only
cd deploy/infra && sudo docker compose up -d
```

If the Caddyfile changed, also run `sudo docker compose up -d --force-recreate
caddy`: it is bind-mounted as a single file, and git replaces files by writing
a new one, so a running Caddy can keep reading the old one.

Never run `git clean -x` in the clone: it deletes git-ignored files, including
`.env`.

The hostname is set in `infra/Caddyfile`. Changing it later means editing that
file and the dashboard's `VITE_API_BASE`; the certificate is issued again.

### Adding another project's database

The init script runs only on an empty data directory, so a project added later
needs its role and database created by hand. Type the password when prompted
so it never appears in a command line or the shell history (replace
`newproj`; generate the password with `openssl rand -base64 24`):

```bash
read -rs PW && export PW
sudo --preserve-env=PW docker compose exec -T -e PW postgres psql -U postgres -v ON_ERROR_STOP=1 <<'SQL'
\getenv password PW
CREATE ROLE newproj LOGIN PASSWORD :'password';
CREATE DATABASE newproj OWNER newproj;
REVOKE CONNECT ON DATABASE newproj FROM PUBLIC;
SQL
unset PW
```

The `REVOKE` matters: by default every role may connect to every database.

### If the first initialisation fails

Check `sudo docker compose logs postgres`. A failed init script is not run
again: after a restart Postgres starts normally on the partly initialised data
directory, without the role and database, and the application reports
"password authentication failed". While the volume holds no data you care
about, start over from `/opt/webhook-hub/deploy/infra`:

```bash
sudo docker compose down
sudo docker volume rm infra_pgdata
sudo docker compose up -d
```

### Notes

- Postgres initialisation runs once. Changing `WEBHOOK_HUB_DB_PASSWORD` in `.env`
  later does not change the role's password; do that with `ALTER ROLE`.
- Do not run `netfilter-persistent save` after Docker is installed: it would
  write Docker's own rules into `/etc/iptables/rules.v4`.
- Not covered yet: backups (`pg_dump` with a restore drill). The read-only
  role for the read API is in "Read-only role" under webhook-hub.
- Verified locally on a throwaway stack: the network split, the init script and
  the add-a-database procedure (without `sudo`), and the Caddyfile default and
  override for `ACME_CA`.
- Verified on the VPS (2026-11-27): steps 1 and 3 to 5 above, including
  `git clone`, the staging dry run, the switch to the production CA, a
  certificate for `lab-2026.duckdns.org` and the 502 and 308 answers from
  outside, and the init script's output (role, database, `REVOKE`). Step 2
  was done differently: `.env` was written with `umask 077` and two
  `openssl rand -hex 24` passwords. Passwords from `openssl rand -base64 24`
  (step 2 as written) have not been tried on the VPS.
- Not verified: the add-a-database procedure on the VPS (`sudo
  --preserve-env`), and the single-file bind mount behaviour after a
  `git pull`.

## webhook-hub

`webhook-hub/compose.yaml` runs the application. It needs `infra` running first:
it joins the external networks `edge` (Caddy forwards to the service name
`webhook-hub`, port 3000) and `db` (Postgres, host `postgres`). It publishes no
port, so the only way in is through Caddy. The image is built on the VPS from
the clone's `Dockerfile`, so no registry is involved. The service applies the
migrations in `migrations/` when it starts.

Settings (see `webhook-hub/.env.example`): the database password, the
read-only role's password and the Shopify webhook secret come from `.env`. `TRUST_PROXY=1` is set in the compose
file because exactly one proxy, Caddy, is in front: the rate limit then keys on
the address Caddy saw and ignores an `X-Forwarded-For` value the client wrote.
`CORS_ALLOWED_ORIGINS` is empty (no CORS headers) until the dashboard's origin
is known.

### First start

1. `infra` is running (`sudo docker compose ps` in `deploy/infra`).
2. In `/opt/webhook-hub/deploy/webhook-hub`, create `.env`. The database
   password is copied from the infra `.env` without printing it, and the
   Shopify secret is a random test value until there is a Shopify store:

   ```bash
   umask 077
   grep '^WEBHOOK_HUB_DB_PASSWORD=' ../infra/.env > .env
   printf 'SHOPIFY_WEBHOOK_SECRET=%s\n' "$(openssl rand -hex 32)" >> .env
   printf 'WEBHOOK_HUB_READ_DB_PASSWORD=%s\n' "$(openssl rand -hex 24)" >> .env
   ```

3. Build and start. The image is tagged with the current commit and carries it
   as its revision label; always pass `SOURCE_REVISION` like this (a plain
   `docker compose up -d` without it would use the tag `unknown`):

   ```bash
   cd /opt/webhook-hub/deploy/webhook-hub
   sudo env SOURCE_REVISION="$(git rev-parse --short HEAD)" docker compose up -d --build
   ```

   Run it in this directory: `git rev-parse` fails outside the repository, and
   Compose needs the compose file.

4. Check: `sudo docker compose ps` shows `healthy`, and
   `curl -sS https://lab-2026.duckdns.org/healthz` answers `{"status":"ok"}`.
   The service log (`sudo docker compose logs webhook-hub`) shows `migrations
   applied` and `Server listening`.
5. Check that the rate limit sees each visitor's real address, not Caddy's.
   Request `/events` once from your own machine
   (`curl -sS https://lab-2026.duckdns.org/events`), then on the VPS read the
   last such log line:

   ```bash
   cd /opt/webhook-hub/deploy/webhook-hub && sudo docker compose logs --no-log-prefix webhook-hub | grep '"url":"/events"' | tail -1
   ```

   `remoteAddress` must be your machine's public address. An address starting
   with `172.` is Docker's bridge: the app sees Caddy's address, every visitor
   shares one rate-limit bucket, and the dashboard must not be given out until
   that is fixed.
6. Create the read-only role: steps B, C and D of the next section (step A is
   already done above). Until step C the log has `read-only database role
   cannot read events_public` and the read API answers 500; webhooks and
   `/healthz` are not affected.

### Read-only role

The read API (`/events`, `/events/:id`, `/stats`) connects as
`webhook_hub_read`, a role that may only read the `events_public` view: no
payload, no raw error text, no writes. The compose file requires its password
(`WEBHOOK_HUB_READ_DB_PASSWORD` in `.env`), and the role is created by hand
because the init script runs only on an empty data directory. The SQL in step
B can be run again: it creates the role only if it is missing and re-applies
the password, the limits and the grants.

Order:

- **Existing install** (running a revision before migration `003`): step A,
  then Updating (below, `deploy.sh`; migration `003` runs, and the read API answers 500 with
  the error above in the log until step C, while webhooks and `/healthz` keep
  working; no dashboard uses the API yet), then steps B, C and D. Do step A
  first: the compose file refuses to run (`required variable
  WEBHOOK_HUB_READ_DB_PASSWORD is missing a value`) until `.env` has it.
- **Fresh install**: First start already writes the password; then steps B, C
  and D.

Step B refuses to run before migration `003` exists, and step C must come
after step B, so that the service's start-up check tests the final setup.

**Step A: the password.** Added to the application `.env` only if it is not
there yet; nothing is printed:

```bash
cd /opt/webhook-hub/deploy/webhook-hub
umask 077
grep -q '^WEBHOOK_HUB_READ_DB_PASSWORD=' .env || printf 'WEBHOOK_HUB_READ_DB_PASSWORD=%s\n' "$(openssl rand -hex 24)" >> .env
```

**Step B: the role and its grants.** This runs as the Postgres superuser in
the `webhook_hub` database (`-d webhook_hub` matters: grants on the schema, the
view and functions apply to the database you are connected to). The password
goes in through an environment variable, so it never appears in a command
line, and an empty one stops the step instead of clearing the role's password.
Copy the whole block, from `cd` to `unset`, in one go:

```bash
cd /opt/webhook-hub/deploy/infra
PW=$(grep '^WEBHOOK_HUB_READ_DB_PASSWORD=' ../webhook-hub/.env | cut -d= -f2-)
export PW
if [ -z "$PW" ]; then
echo 'WEBHOOK_HUB_READ_DB_PASSWORD is missing in ../webhook-hub/.env: do step A first' >&2
else
sudo --preserve-env=PW docker compose exec -T -e PW postgres psql -U postgres -d webhook_hub -v ON_ERROR_STOP=1 <<'SQL'
\getenv password PW
DO $$
BEGIN
  IF to_regclass('public.events_public') IS NULL THEN
    RAISE EXCEPTION 'events_public does not exist yet: deploy a revision with migration 003 first';
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'webhook_hub_read') THEN
    CREATE ROLE webhook_hub_read LOGIN;
  END IF;
END
$$;
ALTER ROLE webhook_hub_read WITH LOGIN PASSWORD :'password' CONNECTION LIMIT 10;
ALTER ROLE webhook_hub_read SET statement_timeout = '5s';
ALTER ROLE webhook_hub_read SET idle_in_transaction_session_timeout = '30s';
GRANT CONNECT ON DATABASE webhook_hub TO webhook_hub_read;
GRANT USAGE ON SCHEMA public TO webhook_hub_read;
GRANT SELECT ON public.events_public TO webhook_hub_read;
-- Temporary tables are granted to every role by default; nothing here needs
-- them. The owner keeps them through ownership.
REVOKE TEMP ON DATABASE webhook_hub FROM PUBLIC;
-- Advisory locks are open to every role by default. The service takes one to
-- serialise migrations (src/migrate.ts) and waits for it without a timeout,
-- so a session holding it would block every start. Only the owner may take
-- them in this database (function rights are per database).
DO $$
DECLARE f regprocedure;
BEGIN
  FOR f IN
    SELECT p.oid::regprocedure FROM pg_proc p
     WHERE p.pronamespace = 'pg_catalog'::regnamespace
       AND p.proname IN ('pg_advisory_lock', 'pg_advisory_lock_shared',
                         'pg_try_advisory_lock', 'pg_try_advisory_lock_shared',
                         'pg_advisory_xact_lock', 'pg_advisory_xact_lock_shared',
                         'pg_try_advisory_xact_lock', 'pg_try_advisory_xact_lock_shared')
  LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO webhook_hub', f);
  END LOOP;
END
$$;
SQL
fi
unset PW
```

`CONNECT` is needed because the init script revoked it from `PUBLIC`.

**Step C: restart the application** with a new container, so its start-up
check runs against the finished setup and its log starts empty. `--recreate`
does not pull or build; it uses the image of the current commit:

```bash
/opt/webhook-hub/deploy/webhook-hub/deploy.sh --recreate
```

**Step D: check.** Wait first: right after step C the service may still be
migrating, and its start-up check runs after it starts listening (and gives
up after 5 seconds), so an early empty log would prove nothing. The first
lines wait until the container is `healthy` and then a few seconds more, and
print its status. After that, the `grep` prints nothing (neither the fallback
warning nor the start-up error), the `curl` loop prints `200` twice, the
`count(*)` prints a number (the role can connect and read the view), and the
last loop prints four `denied:` lines:

```bash
cd /opt/webhook-hub/deploy/webhook-hub
for i in $(seq 30); do sudo docker compose ps webhook-hub | grep -q '(healthy)' && break; sleep 2; done; sleep 6; sudo docker compose ps webhook-hub
sudo docker compose logs --no-log-prefix webhook-hub | grep -E 'READ_DATABASE_URL|read-only database role'
for p in events stats; do curl -sS -o /dev/null -w "/$p %{http_code}\n" "https://lab-2026.duckdns.org/$p"; done
cd ../infra
sudo docker compose exec -T postgres psql -U webhook_hub_read -d webhook_hub -tAc 'SELECT count(*) FROM events_public'
for q in 'SELECT payload FROM events LIMIT 1' "UPDATE events_public SET status = 'done' WHERE false" 'CREATE TEMP TABLE t (x int)' 'SELECT pg_try_advisory_lock(1)'; do
  if sudo docker compose exec -T postgres psql -U webhook_hub_read -d webhook_hub -tAc "$q" 2>&1 | grep -qE 'permission denied (for (table|view|function)|to create temporary)'; then echo "denied: $q"; else echo "NOT DENIED: $q"; fi
done
```

The loop matches only the errors for the table, the view, temporary tables
and the function. A role that cannot connect at all gives `NOT DENIED` four
times, and the `count(*)` line shows the connection error.

The `psql` checks connect over the container's local socket, which the
Postgres image trusts without a password, so they test the grants; the
start-up check after step C tests the password.

**To undo:** roll back to an image built before commit `6823081` (see Rolling
back): that code does not read `READ_DATABASE_*`. A later image always uses
them, because the compose file requires the password; to put such an image
back on the read-write role, remove the two `READ_DATABASE_*` lines from
`compose.yaml` on the VPS for the time being, and restore the file with
`git checkout -- deploy/webhook-hub/compose.yaml` (from `/opt/webhook-hub`)
before the next update: `git pull --ff-only` refuses to run over a changed
tracked file. Leave the view and the role in
place: the code reads the view in either mode, and migration `003` is recorded
as applied, so a dropped view would not come back.

**Not set: `idle_session_timeout`.** The pools now log a broken idle
connection instead of crashing (`src/pool-errors.ts`), so a Postgres restart no
longer takes the process down. The timeout is still left unset: it would only
add log noise and nothing here needs it.

### Test delivery

A signed test request checks the whole path (signature, idempotent storage,
the worker, the read API) without a Shopify store. The secret stays on the VPS:
it is read from `.env` and never printed. The data is synthetic. `--resolve`
sends the request to Caddy on this machine, so it still goes through TLS and
the proxy without the VPS having to reach its own public address. It leaves one
test event in the database, which a dashboard will show. The script makes a new
`X-Shopify-Webhook-Id` for every run, because a repeated one is stored only
once (step 2 below repeats it on purpose).

The secret goes to `openssl` as an argument, so another local user could read
it from the process list while the command runs. That is acceptable on this
single-user VPS with the random test secret; once `.env` holds a real Shopify
secret, do not copy this pattern onto a shared host.

```bash
cd /opt/webhook-hub/deploy/webhook-hub
SECRET=$(grep '^SHOPIFY_WEBHOOK_SECRET=' .env | cut -d= -f2)
BODY='{"id":1001,"note":"synthetic test order"}'
SIG=$(printf '%s' "$BODY" | openssl dgst -sha256 -hmac "$SECRET" -binary | base64)
URL=https://lab-2026.duckdns.org/webhooks/shopify
ID=vps-test-$(date +%s)
send() { curl -sS -m 15 --resolve lab-2026.duckdns.org:443:127.0.0.1 -w ' http=%{http_code}\n' -X POST "$URL" -H 'Content-Type: application/json' -H "X-Shopify-Hmac-Sha256: $1" -H 'X-Shopify-Topic: orders/create' -H "X-Shopify-Webhook-Id: $ID" -H 'X-Shopify-Shop-Domain: demo.myshopify.com' --data-binary "$BODY"; }
echo "0 stats before:"; curl -sS -m 15 https://lab-2026.duckdns.org/stats; echo
echo "1 valid:";           send "$SIG"
echo "2 same again:";      send "$SIG"
echo "3 wrong signature:"; send "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
sleep 6
echo "4 events (newest first; this run's id is $ID):"; curl -sS -m 15 https://lab-2026.duckdns.org/events | cut -c1-400
echo; echo "5 stats after:"; curl -sS -m 15 https://lab-2026.duckdns.org/stats
unset SECRET SIG ID
```

Expected: `accepted` (200), `duplicate` (200), `invalid signature` (401, nothing
stored). Then the first item of `/events` has this run's id as `event_id`, topic
`orders/create` and status `done` (give it a few seconds if it is still
`pending`), and `total` and `done` in step 5 are each one higher than in
step 0. The pause is 6 seconds because `/stats` is served from memory for 5
seconds; with a shorter pause step 5 can repeat the numbers of step 0.

### Seeding demo data

To fill the read API with synthetic events (for example before a dashboard
goes live), run the simulator once from a throwaway Node container. The VPS has
only Docker, and the simulator is TypeScript that needs `tsx`, so the
container fetches it from npm (the version is pinned to the one
`package.json` asks for as a minimum) and the clone is mounted read-only. The container joins the
`edge` network and talks to the application directly at `http://webhook-hub:3000`.
It downloads the `node:24-slim` image the first time (a few hundred MB).

The secret reaches the container through the environment by name only: it is
not on a command line, and the rest of `.env` stays out of the container.

```bash
cd /opt/webhook-hub
export SHOPIFY_WEBHOOK_SECRET=$(grep '^SHOPIFY_WEBHOOK_SECRET=' deploy/webhook-hub/.env | cut -d= -f2-)
sudo --preserve-env=SHOPIFY_WEBHOOK_SECRET docker run --rm --network edge -e SHOPIFY_WEBHOOK_SECRET -v /opt/webhook-hub:/app:ro -w /app node:24-slim sh -c 'npx --yes tsx@4.23.15 scripts/simulate.ts --url http://webhook-hub:3000 --count 5'
unset SHOPIFY_WEBHOOK_SECRET
```

It prints one `ok` line per delivery and `N/N as expected` at the end. With
`--count 5`, 20 events are stored (the valid, duplicate, invalid-payload and
unknown-topic scenarios; bad signatures are rejected and not stored). The
invalid-payload ones end as `dead`, so the data has a failure state too. The
events stay in the database and the public API shows them (without payloads);
each run adds more, with new ids.

### Updating

Run `deploy.sh` as the normal user that owns the clone, not with `sudo` (it
refuses to run as root, so that `.git` stays owned by that user; it calls
`sudo docker` itself):

```bash
/opt/webhook-hub/deploy/webhook-hub/deploy.sh
```

From your own machine, `pnpm deploy:prod` runs the same command over ssh
(`scripts/deploy-prod.sh`). Set `DEPLOY_HOST` to the VPS host or a
`~/.ssh/config` alias in your shell; the repository holds no host. Arguments go
to `deploy.sh` (`pnpm deploy:prod --recreate`, `pnpm deploy:prod --rollback
<tag>`). It deploys what `origin/main` has, because `deploy.sh` pulls on the
VPS; the VPS clone is `/opt/webhook-hub` unless `DEPLOY_DIR` says otherwise.
If the ssh connection drops while it runs (a sleeping laptop, a network
change), the remote process may stop halfway: do not assume the run finished.
Run it again (or `--recreate`); the lock is released when the process dies, the
steps can be repeated, and the final `healthy` and `/healthz` lines are what
counts.

The first time, the clone does not have the script yet: pull it by hand, then
run it. It still reports everything that changed since the running revision,
not only what its own pull brought:

```bash
cd /opt/webhook-hub && git pull --ff-only && deploy/webhook-hub/deploy.sh
```

It stops at the first problem and changes nothing it has not checked:

1. Refuses unless the clone is on `main` tracking `origin/main`, no tracked file
   is modified, and no other `deploy.sh` is running.
2. Notes the image that runs now, then `git pull --ff-only`.
3. Reports what changed between the running revision and the new one (so a
   manual pull or an earlier failed run hides nothing): new migrations, a
   changed `compose.yaml` or `.env.example`, a changed `deploy.sh` (used from
   the next run on), and keys in `.env.example` that `.env` lacks. A change
   under `deploy/infra` stops it before the build, with the infra commands to
   run (including the Caddy re-create for a changed Caddyfile); after applying
   them, continue with `./deploy.sh --infra-applied`.
4. Checks the compose configuration. A new required variable stops it here,
   before anything is built: the old container keeps running and the checkout
   is already at the new commit, so fix `.env` and run it again.
5. Builds `webhook-hub:<short SHA>`, starts a new container and waits up to 150
   seconds for Docker's health check; a crash loop (for example a failed
   migration) fails within seconds.
6. Requests `/healthz` through Caddy (TLS and the `edge` network, like Test
   delivery) and prints the status of `/stats` for information only.
7. Records the revision as one that passed every check (the last 20 are kept
   in `.git/deploy-good-revisions`) and prints the rollback command for the
   newest other one whose image still exists, plus the disk use. A failed
   deploy leaves its container behind, so the revision that ran before a
   re-run can be the broken one; the record avoids suggesting it. Until the
   record has an entry, it suggests the image that ran before the run.

On failure it prints the container status, the last 30 log lines and the
rollback command, and exits non-zero. It never rolls back by itself.

`./deploy.sh --recreate` starts a new container from the current commit's image
without pulling or building, for example after a database change the service
only notices at start-up (Read-only role, step C).

`deploy.sh` succeeding does not prove the read API works: `/healthz` only tests
the read-write pool. Infra (`deploy/infra`) is never touched by it.

It runs docker with a clean environment (through `sudo`, or `env -i` for a user
in the `docker` group, keeping only `DOCKER_HOST`, `DOCKER_CONTEXT` and
`DOCKER_CONFIG`), and pins the Compose project name, so variables such as
`COMPOSE_PROJECT_NAME` in your shell do not change what runs. It takes one
option at a time and refuses extra arguments, and the commands it prints use
absolute paths, so they can be copied from any directory. Run it as the
user that owns the clone: for another user git reports "dubious ownership";
do not add a `safe.directory` exception for it.

The manual equivalent, if the script itself is the problem:

```bash
cd /opt/webhook-hub && git pull --ff-only
cd deploy/webhook-hub
sudo env SOURCE_REVISION="$(git rev-parse --short HEAD)" docker compose up -d --build --force-recreate
```

### Rolling back

Every build keeps its own tag, so the previous image is still there. `deploy.sh`
prints the rollback command after each deploy; list the images with `sudo
docker images webhook-hub`. A rollback checks that the tag is a revision tag
and that the image exists, never builds or pulls, waits for health, checks
`/healthz` through Caddy, and confirms the running image. It does not touch
the git checkout, so the next `deploy.sh` deploys `main` again:

```bash
/opt/webhook-hub/deploy/webhook-hub/deploy.sh --rollback <previous-tag>
```

The manual equivalent. Keep `--no-build`: without it, a tag that does not exist
(a typo, or an image you already removed) makes Compose build the current
checkout and tag it with that name, so you would run the current code under an
old revision's label. With it, a missing image is an error:

```bash
sudo env SOURCE_REVISION=<previous-tag> docker compose up -d --no-build --pull never --force-recreate
```

A rollback swaps only the image. The service applies `migrations/` when it
starts and never undoes them, and the compose file and its settings come from
the current checkout, not from the old revision. So it is safe only across
releases that added no migration, or only additive ones; an older image running
against a newer schema can fail. Otherwise fix forward, or restore a backup
(not set up yet).

To see which commit a running container was built from:
`sudo docker inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' webhook-hub-webhook-hub-1`.

Images pile up with every update; remove old ones with `sudo docker image rm
webhook-hub:<old-tag>` once you no longer need them.

### Notes

- Verified locally on a throwaway stack (networks `edge` and `db`, a temporary
  Postgres, a Caddy in front, test values): the required-variable errors, the
  image build, a healthy container, the migrations applying over the `db`
  network with the password from `PGPASSWORD`, no published ports, the memory
  limit and restart policy, `/healthz` and `/events` through the proxy, and
  that 63 requests with 63 different spoofed `X-Forwarded-For` values hit the
  limit (60 allowed, then 429) with no proxy warning in the log. Also locally:
  the image tag and the revision label follow `SOURCE_REVISION` (two builds
  gave two tags with their own labels, and `unknown` without it).
- Verified on the VPS (2026-11-27): First start steps 1 to 5 and the test
  delivery. The image built on arm64 in about 27 seconds as
  `webhook-hub:<short SHA>`, the container became healthy, the migrations
  applied over the `db` network, `/healthz`, `/events` and `/stats` answered 200
  from outside with a valid certificate, and the log showed a client's real
  address behind the production Caddy (`TRUST_PROXY=1` works for IPv4). The
  test delivery gave `accepted`, `duplicate` and 401 for a wrong signature, and
  the worker finished the event in under 100 ms. Step 3 failed once with `fatal:
  not a git repository`, most likely because it ran outside the repository (not
  confirmed); it now starts with the `cd`.
- `deploy.sh`, verified in a local simulation, not on the VPS: run as a
  normal user without Docker access (so through `sudo`) in an Ubuntu 24.04
  container (git 2.43, util-linux `flock`) against a throwaway clone with its
  own origin, Postgres from the same init script, and a Caddy in front. Covered:
  first deploy, an update (previous revision and rollback command printed;
  infra, migration and deploy.sh changes reported), `--recreate` (new
  container), `--rollback` (running image confirmed), refusal as root, as
  another user (git's "dubious ownership" shown), on another branch, on a
  detached HEAD, with a modified tracked file (rollback only warns), while
  another run holds the lock, for a bad or missing tag; a new required variable
  stops before the build with the old container unchanged, also when re-run; a
  broken migration fails within a second with the log and the rollback
  command. After the PR #18 review: changes are reported after a manual pull;
  an infra change stops the run and `--infra-applied` continues; after two
  failed runs and a recovery the rollback hint names the last good revision,
  not the broken image; a one-off `compose run` container is ignored;
  `COMPOSE_PROJECT_NAME` in the shell of a user with direct docker access has
  no effect; a failing proxy check says so. After the re-review: extra
  arguments are refused; printed commands are absolute paths (run from
  `/tmp`); a README-only change prints no "need attention" header; with a
  hand-tagged image running, an infra change stops the run and a plain re-run
  stops again; a valid `DOCKER_HOST` uses the direct path and an invalid one
  falls back to `sudo`. Not covered there: the real hostname and
  certificate, passwordless `sudo` on the VPS, arm64 build time and memory,
  Compose 5.8 (the simulation had 2.40).
- Not verified on the VPS: the rollback and the image cleanup commands, IPv6 clients (the
  hostname has only an A record, and how Docker passes an IPv6 source address
  is untested), whether both containers come back after a reboot, memory use
  under load against the 256 MB limit, and the real Shopify signature header
  against a Shopify store.
