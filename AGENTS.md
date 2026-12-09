# Repository guidelines

- Use English for scripts, diagnostics, documentation and Conventional Commits.
- Preserve the archive format and restore support for existing backups.
- Run the scripts under Alpine BusyBox. Keep credentials out of logs, process arguments and artifacts.
- Stage plaintext on tmpfs. Publish only verified archives and preserve immutable archive and marker keys.
- Test shell changes with `IMAGE=db-backup:test bash tests/integration.sh` after building the image.
- Before committing, run ShellCheck, Hadolint, actionlint and `git diff --check`. See the README for local commands.
