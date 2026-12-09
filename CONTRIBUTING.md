# Contributing to db-backup

Open an issue for a bug or feature and describe the affected version, backend and expected behavior. Follow the [Code of Conduct](CODE_OF_CONDUCT.md). Use the [security policy](SECURITY.md) for private reports.

To work on a change, fork the repository and use a topic branch. Add regression coverage for backup or restore behavior and keep test credentials and data synthetic.

```sh
docker build -t db-backup:test .
IMAGE=db-backup:test bash tests/integration.sh
git diff --check
```

Run the pinned ShellCheck, Hadolint and actionlint commands from [the CI workflow](.github/workflows/ci.yml). Open a pull request with the reason for the change and the checks you ran. Use Conventional Commits.
