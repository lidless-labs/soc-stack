# Proxmox deployment gotchas

See the [legacy deployment notes](archive/operations/legacy-deployment-gotchas.md) for Hyper-V, cloud-init, and retired setup procedures.

## TheHive

### Password changes

Send `POST /api/v1/user/<login>/password/change` with the `currentPassword` and `password` fields. A `PATCH /api/v1/user/<login>` request can return 204 without changing the password. The installer verifies the rotation with a fresh login.

### Startup takes time

The installer waits for Cassandra to accept CQL connections, then polls TheHive's `/api/status` endpoint. TheHive polling allows up to 1,200 seconds of retry delays on the first boot.

## Cortex

### CSRF protection

For session-authenticated requests that change state, sign in and fetch the Cortex root page to get the `CORTEX-XSRF-TOKEN` cookie. Send the cookie and its value in the `X-CORTEX-XSRF-TOKEN` header on subsequent writes. A missing token can produce HTTP 403. API clients with a Cortex API key use bearer authentication.

## MISP

### MariaDB memory on small containers

The installer sets `INNODB_BUFFER_POOL_SIZE=512M` and passes `--innodb-buffer-pool-size=512M` to MariaDB to avoid startup failures from memory pressure in the 4 GB standard preset.

### Advanced authkeys

The installer generates MISP's API key through the Cake CLI inside the `misp-core` service. If the database is still initializing, the installer retries every 15 seconds for up to 180 seconds.

```bash
docker compose exec -T misp-core /var/www/MISP/app/Console/cake user change_authkey admin@admin.test
```

The installer creates the administrator as `admin@admin.test` (`MISP_ADMIN_EMAIL` in `scripts/components/misp/deploy.sh`). Run the command with the component's Compose file.

## General

### Docker Compose v2

MISP and TheHive+Cortex install `docker-compose-plugin` inside their LXC containers and invoke it as `docker compose`.

### Passwords in shell commands

In an interactive Bash shell with history expansion enabled, a literal `!` can be expanded inside double quotes. Build the request body with a JSON encoder and have curl read it from standard input using `--data @-`.
