# Far production

Far releases are manual. A push to Far's `main` does nothing. From a clean,
up-to-date Far `main`, run `just deploy prod` (see Far's `DEPLOY.md`). The
command tests that revision, publishes only `far/version.env` to homelab main,
then requests `sudo -n ./deploy.sh far <full-sha>` over SSH. Where installed,
`homelab-deploy.timer` also reconciles the pin. `FAR_SHA=` skips the stack; it does not stop containers.

## Before the first release

1. Land the homelab setup with the pin **empty** and let the VM pull it before
   using the Far command. Verify `/opt/homelab` tracks homelab main, the deploy
   user can run the scoped command non-interactively, and the VM's deployment
   account can read both repositories and push to loopback Zot. Use Docker
   Engine 28+, Compose 2.33+, Bash 4+ and `flock` on Linux.
2. Follow Far's `DEPLOY.md` for **fresh** data directories, UID/GID permissions,
   age identity and encrypted credentials only. For an existing installation,
   reuse the paths and ownership. Never regenerate an existing identity. Stop
   any standalone scheduler and wait for its updater to exit before switching.
3. In `/opt/homelab/far`, `cp -n .env.example .env` and check the absolute
   paths, IDs and origin. Do not put credentials in `.env`. The dashboard has
   no login: keep it on loopback. Use `ssh -N -L 8111:127.0.0.1:8111
   ubuntu@homelab` and open `http://127.0.0.1:8111`. For an existing private
   reverse proxy, preserve its gateway network alias and disabled host ports
   in the untracked `far/docker-compose.override.yml` and keep the original
   `PORTFOLIO_ORIGIN`. Never expose the dashboard publicly.
4. Release from Far. The VM builds the `app` and `gateway` Dockerfile targets
   at the same SHA, pushes missing images to Zot and waits up to 120 seconds
   for Compose health. The dashboard starts the refresh worker as a dependency.
   Only the worker and one-shot updater get the identity. The worker has no
   bank session mount; page loads skip MyInvestor. Schedule
   `/opt/homelab/far/update.sh` as root at the existing refresh cadence instead
   of running Compose directly. It shares the deployment lock and skips a
   mismatched or unhealthy dashboard. Deployments never refresh providers.

Keep this stack's mounts, networks and provider allowlist in sync with Far's
`compose.yaml` and `gateway.cfg` when those change.

## Failure and rollback

A failed build leaves running containers alone. After publication the timer may
retry even if SSH or verification failed. Check `journalctl -u homelab-deploy`
and retry `just deploy prod` for the same Far revision, or run the scoped VM
command with the published SHA. A different pin fails before applying Far.
To roll back, revert the bump in homelab main and push, then reconcile the
restored SHA. For a release predating --watch-refresh, stop the refresh
worker and revert the worker configuration too. This does not undo data changes. There is no automatic rollback.

Offline checks: `bash far/test-release.sh` with Bash 4+ on `PATH`. No production
access, registry or running Docker daemon is required.
