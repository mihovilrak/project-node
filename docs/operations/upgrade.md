# Upgrade

Upgrades replace the application image; the `migrate` service updates the database schema on start. This page covers upgrading and rolling back.

Releases are published as `ghcr.io/mihovilrak/project-node:<version>` for every `v*` tag, signed with cosign.

## Steps

1. Read the release notes for the versions between yours and the target.
2. Back up the database, uploaded files and secrets. See [Backup and restore](/operations/backup-restore).

   ```sh
   docker compose exec backup sh /app/db/backup.sh
   ```

3. Check out the matching release of the repository, so `docker-compose.yml` and `.env.example` match the image:

   ```sh
   git fetch --tags
   git checkout v1.1.0
   ```

4. Compare `.env.example` with your `.env` and add any new variables.
5. Set the image in `.env`:

   ```sh
   APP_IMAGE=ghcr.io/mihovilrak/project-node:1.1.0
   ```

6. Pull and restart:

   ```sh
   docker compose pull
   docker compose up -d
   ```

7. Check that `migrate` succeeded and the services are healthy:

   ```sh
   docker compose logs migrate
   docker compose ps -a
   ```

8. Sign in and spot-check a project and a task.

## PostgreSQL major upgrade

The data files of one PostgreSQL major (e.g. 18) can't be read by the next (19). When a release moves `db` to a new major, the steps above migrate the data on their own: before `db` starts, two one-shot services run [db/pg-upgrade.sh](https://github.com/mihovilrak/project-node/blob/main/db/pg-upgrade.sh):

1. `db-upgrade-dump` starts the previous major on the old data, without network access, and dumps it to `/var/lib/postgresql/upgrade/pg<old>.dump` in the `db_data` volume.
2. `db-upgrade-restore` restores the dump into a new cluster for the new major. `migrate` then re-creates the app role and its grants.

Both exit straight away when there is nothing to migrate. Check them after the upgrade:

```sh
docker compose logs db-upgrade-dump db-upgrade-restore
```

The old cluster and the dump (renamed to `pg<old>-to-pg<new>.dump`) stay in the volume, so rolling back only needs the previous release. Once the app checks out, free the space (replace `18` with the old major):

```sh
docker compose run --rm --no-deps --entrypoint rm db -rf /var/lib/postgresql/18 /var/lib/postgresql/upgrade
```

Limits:

- Only the previous major is migrated. To skip a major (18 to 20), upgrade through a release that runs the one in between.
- After rolling back and using the old release, remove the new cluster before upgrading again, or the new release keeps its older copy of the data: `docker compose run --rm --no-deps --entrypoint rm db -rf /var/lib/postgresql/19`.

## Verify the image signature (optional)

```sh
cosign verify ghcr.io/mihovilrak/project-node:1.1.0 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github.com/mihovilrak/project-node/'
```

## Build from source instead

1. Check out the release tag as above.
2. Build and start:

   ```sh
   docker compose up -d --build
   ```

## Roll back

Schema migrations only move forward, so an older image may not work with an upgraded database.

1. Stop the stack: `docker compose down` (without `-v`).
2. Set `APP_IMAGE` back to the previous version and check out the previous tag.
3. Start only the database: `docker compose up -d db`.
4. Restore the dump taken before the upgrade. See [Restore the database](/operations/backup-restore#restore-the-database).
5. Start everything: `docker compose up -d`.
