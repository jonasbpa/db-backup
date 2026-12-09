# Changelog

## [0.1.1](https://github.com/jonasbpa/db-backup/compare/v0.1.0...v0.1.1) (2026-12-09)


### Documentation

* align the README, community files and repository config ([#5](https://github.com/jonasbpa/db-backup/issues/5)) ([eda6e88](https://github.com/jonasbpa/db-backup/commit/eda6e880ef45bc1e95e3da412d418bf439a56b94))

## 0.1.0 (2026-12-09)


### Features

* **backup:** consolidate PostgreSQL and Redis recovery workflows ([fc919d5](https://github.com/jonasbpa/db-backup/commit/fc919d5963e8a5be125f30217ad6239a76cf1140))
* encrypted backup and restore image ([90812bc](https://github.com/jonasbpa/db-backup/commit/90812bc8668b623eec0585b51246bdb2864e2d78))
* encrypted database backup image ([12d8f2a](https://github.com/jonasbpa/db-backup/commit/12d8f2abfc50f79992452cdbe2c8ff01ce891d12))


### Bug Fixes

* **backup:** coordinate shared bucket budget writes ([7389f66](https://github.com/jonasbpa/db-backup/commit/7389f6629ffeec8d4c491a9d3eecf27f7d3a5f75))
* **backup:** preserve recoverable archives across retries ([11a8b30](https://github.com/jonasbpa/db-backup/commit/11a8b30853ca0c31fc67fd8531e3b553e93a403e))
* budget check on a local target that does not exist yet ([1d26c96](https://github.com/jonasbpa/db-backup/commit/1d26c961fda3789780bbb1cd8414f9656f8565dd))
* keep Healthchecks and webhook URLs out of process arguments ([5609e1c](https://github.com/jonasbpa/db-backup/commit/5609e1c2e291b3bab9dcbe79125997095a0a69fb))
* retries, latest selection and restores that survive partial failures ([75bf227](https://github.com/jonasbpa/db-backup/commit/75bf2275720e0ce3c3c1688814a44280a908f5bc))
* verified publication, safe names, bounded runs and staged restores ([58cfc97](https://github.com/jonasbpa/db-backup/commit/58cfc9703da8e4b0ab25873ef1f3e10af8e8478e))


### Documentation

* configuration, R2 layout, monitoring and restore ([dc1e86b](https://github.com/jonasbpa/db-backup/commit/dc1e86b1af9dd00324248c94e3d4c8fbd3e75d1f))
* **project:** prepare the backup image for public releases ([c026f97](https://github.com/jonasbpa/db-backup/commit/c026f9708f5217b5caff041b0ae85a591819f824))
* restore folder, marker reuse, budget and delivery rules ([0aba47b](https://github.com/jonasbpa/db-backup/commit/0aba47bc22c40ba1c74c9f3e843cd4b44c949e1c))
* tmpfs staging, verified archives, guardrails and full restore ([de0e90a](https://github.com/jonasbpa/db-backup/commit/de0e90a2e8b8b0ca1f11230f5023fc9a0f1d6bd4))
