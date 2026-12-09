# Repository guidelines

db-backup is a container image that makes encrypted, verified backups of PostgreSQL, Redis, files and S3 buckets, and restores them. Production services pin its releases by digest. Overview: `README.md`; variables: `docs/configuration.md`; restores and archive layout: `docs/restore.md`; releases: `docs/releasing.md`.

## Layout

- `src/entrypoint.sh`: command dispatch and the scheduler. `src/common.sh`: shared helpers.
- `src/backup.sh`: validation, locks, deadlines, retries and alerts for one run. It starts `src/capture.sh`, which captures, encrypts, publishes and prunes.
- `src/restore.sh`: download, verify and unpack. `src/pg-restore-all.sh` and `src/pg-restore-db.sh`: load the result into PostgreSQL.
- `tests/integration.sh`: end-to-end test against disposable containers. It also runs `tests/regressions.sh` inside the image.

## Rules

- Use English for scripts, diagnostics, documentation and Conventional Commits.
- Preserve the archive format and restore support for existing backups.
- Run the scripts under Alpine BusyBox. Keep credentials out of logs, process arguments and artifacts.
- Stage plaintext on tmpfs. Publish only verified archives and preserve immutable archive and marker keys.
- Keep variables and defaults in `docs/configuration.md` in step with `src/`.
- This repository is public. Use synthetic data and placeholders, never real hosts, accounts or credentials.

## Checks

- Test shell changes with `IMAGE=db-backup:test bash tests/integration.sh` after building the image with `docker build -t db-backup:test .`.
- Before committing, run ShellCheck, Hadolint, actionlint and `git diff --check`. See `CONTRIBUTING.md` for the commands.
- A new file in `src/` or `tests/` must be added to the ShellCheck step in `.github/workflows/ci.yml`, which lists files by name.
