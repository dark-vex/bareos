# bareos-packages — Bareos .deb builder from source

Builds Bareos `.deb` packages from upstream [bareos/bareos](https://github.com/bareos/bareos)
release tags for (Bareos version, Ubuntu codename) combinations that
`download.bareos.org` does not publish.

## Why

`download.bareos.org/current/` only serves the latest upstream build (26.x pre-releases as of late 2026), so 25 is built from source too.
Versioned upstream repos exist only for Bareos 20 and 21. This builder covers the gap:

| Artifact bucket | Upstream ref     | Ubuntu codename | Published by upstream? |
|-----------------|------------------|-----------------|------------------------|
| bareos-23       | Release/23.1.10  | jammy (22.04)   | no — build from source |
| bareos-24       | Release/24.0.13  | noble (24.04)   | no — build from source |
| bareos-25       | Release/25.1.3   | noble (24.04)   | no — build from source |

## Build locally

```bash
# Build the jammy builder image
docker build -f Dockerfile.builder.jammy -t bareos-builder:jammy .

# Build Bareos 23 packages for jammy (takes 20–40 min on 4 cores)
mkdir -p ../artifacts
docker run --rm \
  -v "$(pwd)/../artifacts:/artifacts" \
  -e BAREOS_BRANCH=bareos-23 \
  -e BAREOS_REF=Release/23.1.10 \
  -e UBUNTU_CODENAME=jammy \
  bareos-builder:jammy

# Packages land in: ../artifacts/bareos-23/jammy/*.deb
ls ../artifacts/bareos-23/jammy/
```

Replace `jammy`, `bareos-23`, and `Release/23.1.10` with the matching matrix values for other variants.

## CI / GitHub Actions

Workflow: `.github/workflows/build-bareos-packages.yml`

- **Manual trigger** (`workflow_dispatch`): builds every matrix cell.
- **Scheduled**: Sundays at 04:00 UTC to rebuild the pinned upstream release tags.
- **On push** to `bareos-packages/**`: rebuilds on builder file changes.

Artifacts are uploaded (30-day retention) as `debs-<branch>-<codename>`.

## Publishing a GitHub Release

Tag the repo with `pkg/bareos-packages-vN` after a successful workflow run.
The `release` job rebuilds the matrix and attaches all package tarballs to the
same GitHub Release:

```bash
git tag pkg/bareos-packages-v2
git push origin pkg/bareos-packages-v2
```

## Consuming packages in component Dockerfiles

Once a release exists, component Dockerfiles can install from it:

```dockerfile
ARG BAREOS_PKG_RELEASE=pkg%2Fbareos-packages-v2
ARG BAREOS_PKG_REPO=https://github.com/Dark-Vex/bareos

ADD ${BAREOS_PKG_REPO}/releases/download/${BAREOS_PKG_RELEASE}/bareos-23-jammy.tar.gz /tmp/bareos-pkgs.tar.gz

RUN mkdir -p /tmp/bareos-debs \
 && tar -xzf /tmp/bareos-pkgs.tar.gz -C /tmp/bareos-debs \
 && apt-get update -qq \
 && apt-get install -qq -y --no-install-recommends \
    tzdata postgresql-client \
    /tmp/bareos-debs/bareos-common_*.deb \
    /tmp/bareos-debs/bareos-filedaemon_*.deb \
    /tmp/bareos-debs/bareos-tools_*.deb \
 && rm -rf /tmp/bareos-pkgs.tar.gz /tmp/bareos-debs \
 && apt-get clean && rm -rf /var/lib/apt/lists/*
```

Package names per component (from the bareos debian/ tree):

| Component      | .deb packages to install                                                          |
|----------------|-----------------------------------------------------------------------------------|
| client (fd)    | `bareos-common`, `bareos-filedaemon`, `bareos-tools`                              |
| storage (sd)   | `bareos-common`, `bareos-storage`, `bareos-storage-tape`, `bareos-tools`          |
| director-pgsql | `bareos-common`, `bareos-director`, `bareos-database-common`,                     |
|                | `bareos-database-postgresql`, `bareos-database-tools`                             |
| webui          | `bareos-webui` (23/24); `bareos-webui` + `bareos-webui-php` (25+; `bareos-webui` is a compat metapackage that depends on `-php`) |

Use the `.claude/skills/add-bareos-version` skill to generate component directories once
a release is published — it handles the Dockerfile template and entrypoint wiring.

## Notes

- `bareos-storage-droplet` (S3 plugin) may not appear in all version branches; skip if absent.
- Build time: 20–40 min per matrix cell on a 4-core runner.
- Alpine source-build is deferred; no upstream APKBUILD exists for Bareos.
