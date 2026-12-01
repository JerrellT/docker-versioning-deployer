# docker-versioning-deployer

Server-agnostic, immutable Docker Compose deployment runner, Laravel + Horizon preset, root CI wrapper, and reusable GitHub Actions workflows.

## Key Properties

- **Immutable `@sha256:` image digests** — never deploys mutable `:latest` tags.
- **Split data & application stacks** — `compose.data.yml` (PostgreSQL + Redis) is independent of `compose.yml` so application deploys and rollbacks never recreate data containers or touch persistent volumes.
- **Safe rollbacks & queue drain guard** — `failed-release.env` interlock, automatic verified rollback on activation failure, offline rollback using locally cached images, and sequential graceful shutdown + Redis queue drain check before disabling background workers.
- **Versioned server installation** — install tagged releases under `/opt/docker-versioning-deployer/vX.Y.Z/` so upgrading one app's runner never affects other apps on the same host.
- **Reusable GitHub Actions workflows** — `reusable-build-laravel.yml` and `reusable-deploy-ssh.yml` keep each consuming project's workflow to ~50 lines.

## Repository Layout

```text
docker-versioning-deployer/
├── runner/                         # Generic split-stack Docker Compose runner
│   ├── deploy.sh                   # Supports --dir <deploy-dir>
│   ├── rollback.sh
│   ├── status.sh
│   ├── provision.sh
│   └── lib/common.sh
├── presets/
│   └── laravel-horizon/            # Laravel + Postgres + Redis + Horizon preset
│       ├── compose.yml
│       ├── compose.data.yml
│       ├── deployment.env.example
│       ├── release.env.example
│       └── hooks/{env,pre-up,post-up}.sh
├── server/
│   ├── docker-versioning-ci-deploy # Single root-owned wrapper for scoped sudoers
│   └── init-env.sh                 # Bootstraps /opt/<app>/<env> with pinned shims
├── tests/
│   └── behavioral-test.sh          # 26-scenario behavioral & wrapper test suite
├── .github/workflows/
│   ├── tests.yml
│   ├── reusable-build-laravel.yml
│   └── reusable-deploy-ssh.yml
└── RUNBOOK.md
```

## Server Installation (One-Time per Host)

1. Install a tagged release on your server:
   ```bash
   sudo git clone --branch v1.0.0 --depth 1 \
     https://github.com/<owner>/docker-versioning-deployer.git \
     /opt/docker-versioning-deployer/v1.0.0
   ```
2. Install the root-owned CI wrapper:
   ```bash
   sudo install -o root -g root -m 0750 \
     /opt/docker-versioning-deployer/v1.0.0/server/docker-versioning-ci-deploy \
     /usr/local/sbin/docker-versioning-ci-deploy
   ```

## Onboarding a New App Environment on the Server

1. Scaffold the environment directory:
   ```bash
   sudo /opt/docker-versioning-deployer/v1.0.0/server/init-env.sh \
     --dir /opt/pos-sys/staging \
     --name pos-sys-staging \
     --port 18081 \
     --preset laravel-horizon
   ```
2. Create `/opt/pos-sys/staging/shared/.env` (`chmod 640`) and set ownership on `shared/storage` (`chown -R 1000:1000`).
3. Provision the data stack:
   ```bash
   cd /opt/pos-sys/staging
   ./provision.sh --create
   ```
4. Create a restricted SSH deploy user (not in `docker` or `sudo`) and grant a tightly scoped sudoers rule in `/etc/sudoers.d/pos-sys-deploy`:
   ```sudoers
   pos-sys-deploy ALL=(root) NOPASSWD: /usr/local/sbin/docker-versioning-ci-deploy /opt/pos-sys/staging
   ```

## Consuming the Reusable Workflows

> **GitHub visibility note:** For personal GitHub accounts, `docker-versioning-deployer` must be **public** for cross-repository `workflow_call` to work. (Private reusable workflows require a GitHub Organization.)

```yaml
jobs:
  ci:
    uses: ./.github/workflows/tests.yml

  build:
    needs: ci
    uses: JerrellT/docker-versioning-deployer/.github/workflows/reusable-build-laravel.yml@v1
    with:
      cache_scope_prefix: pos-sys
      artifact_name_prefix: pos-sys-release

  deploy-staging:
    needs: build
    if: github.ref == 'refs/heads/staging'
    uses: JerrellT/docker-versioning-deployer/.github/workflows/reusable-deploy-ssh.yml@v1
    with:
      environment: staging
      artifact_name: ${{ needs.build.outputs.artifact_name }}
      expected_deploy_user: pos-sys-deploy
      deploy_command: /usr/local/sbin/docker-versioning-ci-deploy /opt/pos-sys/staging
      healthcheck_url: ${{ vars.STAGING_HEALTHCHECK_URL }}
    secrets:
      VPS_HOST: ${{ secrets.VPS_HOST }}
      VPS_USER: ${{ secrets.VPS_USER }}
      VPS_SSH_KEY: ${{ secrets.VPS_SSH_KEY }}
      SSH_KNOWN_HOSTS: ${{ secrets.SSH_KNOWN_HOSTS }}
```

## Running Tests Locally

```bash
./tests/behavioral-test.sh
```
