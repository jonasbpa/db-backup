# Contributing to db-backup

Everyone taking part in the project follows the [Code of Conduct](CODE_OF_CONDUCT.md). Use [GitHub Discussions Q&A](https://github.com/jonasbpa/db-backup/discussions/categories/q-a) for help and [Ideas](https://github.com/jonasbpa/db-backup/discussions/categories/ideas) to propose changes. Use [Issues](https://github.com/jonasbpa/db-backup/issues) for bugs and accepted work.

## Local setup

You need Docker, Bash and Git. Fork the repository and work on a topic branch.

| Path | Contents |
| --- | --- |
| `Dockerfile` | The image: Alpine, PostgreSQL clients, age, rclone, Redis tools and Zstandard |
| `src/` | The scripts in the image, run by BusyBox `sh` |
| `tests/integration.sh` | End-to-end test with disposable PostgreSQL 16, Redis and MinIO containers |
| `tests/regressions.sh` | Fault-injection cases that the integration test runs inside the image |

## Checks

Run these from the repository root before opening a pull request:

```sh
docker build -t db-backup:test .
IMAGE=db-backup:test bash tests/integration.sh

docker run --rm -v "$PWD:/mnt:ro" -w /mnt \
  koalaman/shellcheck@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d \
  src/*.sh tests/*.sh
docker run --rm -v "$PWD:/mnt:ro" -w /mnt \
  hadolint/hadolint@sha256:27086352fd5e1907ea2b934eb1023f217c5ae087992eb59fde121dce9c9ff21e \
  hadolint Dockerfile
docker run --rm -v "$PWD:/repo:ro" -w /repo \
  rhysd/actionlint@sha256:887a259a5a534f3c4f36cb02dca341673c6089431057242cdc931e9f133147e9 -color
git diff --check
```

[CI](.github/workflows/ci.yml) uses the same linter digests (newer linter releases can report more) and runs the integration test on native amd64 and arm64 runners.

## Pull requests

- Keep commits atomic and use [Conventional Commits](https://www.conventionalcommits.org/). Releases follow these commits. `feat` bumps the minor version, `fix` the patch, and before 1.0 a breaking change bumps the minor version. [Release process](docs/releasing.md)
- Add regression coverage for backup or restore behavior. Existing archives must stay restorable.
- Update [the configuration reference](docs/configuration.md) when you add or change a variable.
- Use synthetic data and credentials in tests, logs and reproduction steps.
- Describe what changed and how you tested it.

Contributions are licensed under [MIT](LICENSE). Report vulnerabilities through the [private reporting process](SECURITY.md).
