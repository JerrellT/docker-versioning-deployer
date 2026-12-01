# docker-versioning-deployer — Operations & Incident Runbook

Generic operational runbook for applications deployed with `docker-versioning-deployer` (split Docker Compose data/app stacks, digest-pinned GHCR images, and Horizon/scheduler background profiles).

## 1. Operator Decision Guide

| Situation | First action | Next action / restriction |
|---|---|---|
| Everything appears normal | `./status.sh` | No changes needed if healthy. |
| Publish a new app release | Confirm CI passed and immutable candidate manifest | `./deploy.sh releases/<commit>.env` (or CI trigger) then `./status.sh`. |
| Bad application release; data still healthy | Check failed marker, pending jobs, and migration compatibility | Use `./rollback.sh` **only** when safe. |
| Pending Redis jobs during rollback to sync mode | **Do not clear the queue** | Let rollback protection reject transition; drain/process jobs and retry after reconciliation. |
| `failed-release.env` exists | **Do not delete immediately** | Investigate failed operation and reconcile actual containers, release manifest, queues, and HTTP. |
| PostgreSQL or Redis unhealthy | Do not repeatedly deploy/recreate containers | Inspect data project and volumes; preserve backups; investigate before any restore. |
| HTTP unhealthy, application containers running | Check `./status.sh` and app/webserver logs | Restore compatible prior release if appropriate; avoid changing data stack. |
| Disk full or unexpected restart | Preserve logs and inspect disk, mounts, and Docker health | Do not prune volumes or run blind cleanup. |

## 2. Hard Safety Rules

1. **Never** use `docker compose down -v`, `docker volume prune`, or `docker system prune --volumes` to fix an app issue.
2. **Never** run a second PostgreSQL container against the same PostgreSQL volume.
3. **Never** delete outstanding Redis jobs just to force a rollback to sync mode.
4. **Never** assume image rollback reverses database migrations. Routine migrations must be backward-compatible (expand-and-contract).
5. **Never** commit `shared/.env`, OAuth keys, or database dumps into Git.
6. Preserve `failed-release.env` until the running state is reconciled and verified.
7. Do not nest lock-owning scripts inside another deployment lock; never delete `.deploy.lock` while a deployment is running.

## 3. Normal Operations

```bash
cd /opt/<app>/<env>

# Health & status
./status.sh

# Deploy an immutable manifest
./deploy.sh releases/<short-sha>.env

# Rollback to previous-release.env (skips migrations; enforces queue guard)
./rollback.sh

# Inspect Horizon & scheduler
sudo docker exec --user 1000:1000 <deployment-name>-horizon-1 php artisan horizon:status
sudo docker exec --user 1000:1000 <deployment-name>-horizon-1 php artisan horizon:supervisors
sudo docker exec --user 1000:1000 <deployment-name>-scheduler-1 php artisan schedule:list
```

## 4. Incident Playbooks

### 4.1 Deploy Failed or `failed-release.env` Exists
1. Inspect `./status.sh || true`, `ls -l release.env previous-release.env failed-release.env`, container status, and `php`/`webserver` logs.
2. Confirm whether automatic rollback restored `release.env`.
3. Only remove `failed-release.env` after verifying containers, HTTP `/up`, queues, and DB schema match the accepted active release.

### 4.2 PostgreSQL or Redis Unhealthy
Inspect the independent data project (`<deployment-name>-data`) and volumes (`<deployment-name>_postgres_data`, `<deployment-name>_redis_data`) without removing volumes. Any disaster recovery restore must target isolated volumes first, be validated, and then cut over during a planned window.
