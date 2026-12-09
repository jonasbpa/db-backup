# Releasing

Releases are cut by [Release Please](https://github.com/googleapis/release-please) in `.github/workflows/release.yml`. On every push to `main` it updates a release pull request with the next version and its `CHANGELOG.md` entry when there are changes to release. Merging that pull request tags `vX.Y.Z`, publishes the GitHub Release and starts `.github/workflows/images.yml`, which builds the image for amd64 and arm64, pushes it to GHCR and attests its build provenance.

After a release, update the version and digest in the README and [restore guide](restore.md) examples.

## GitHub App

Release Please can act through a GitHub App instead of `GITHUB_TOKEN`. GitHub does not start workflows for events made with `GITHUB_TOKEN`, so the app is what lets CI run on the release pull request and the release event start the image build.

1. Create a GitHub App (Settings → Developer settings → GitHub Apps → New GitHub App) owned by the account that owns the repository. It needs no webhook (uncheck "Active") and no callback URL.
2. Grant these repository permissions and nothing else:

   | Permission | Access |
   | --- | --- |
   | Contents | Read and write |
   | Pull requests | Read and write |
   | Issues | Read and write |
   | Metadata | Read-only |

3. Generate a private key and install the app on this repository only ("Only select repositories").
4. In the repository settings (Secrets and variables → Actions) add:

   | Kind | Name | Value |
   | --- | --- | --- |
   | Variable | `RELEASE_APP_ID` | The app's App ID (its Client ID also works) |
   | Secret | `RELEASE_APP_PRIVATE_KEY` | The full contents of the `.pem` private key |

## Without the app

Without the variable or the secret, the workflow falls back to `GITHUB_TOKEN` and logs a "Release app not configured" warning. Releases still work, with two differences:

- CI does not run on the release pull request. Close and reopen it to start the checks.
- `release.yml` calls `images.yml` directly after a release, since the release event does not start it.

The fallback needs **Allow GitHub Actions to create and approve pull requests** in the repository's Actions settings.

## Rebuilding the image

Run the Images workflow by hand (Actions → Images → Run workflow) with an existing tag. A rebuild moves the version tag to a new digest. Deployments pinned to the earlier digest keep using that image.

## Image in the release notes

After the image is pushed, the Images workflow appends its pinned reference and platforms to the release notes, between `<!-- db-backup-image:start -->` and `<!-- db-backup-image:end -->`. Each run replaces that section and leaves the notes from Release Please as they are. To add or refresh it without building anything:

```sh
gh workflow run images.yml --repo jonasbpa/db-backup -f tag=v0.1.0 -f notes_only=true
```

## Forks

The first release creates the GHCR package as private. Set its visibility to **Public** in the package settings to allow anonymous pulls. The release notes step also needs a public package.
