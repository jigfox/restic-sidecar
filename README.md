# restic-sidecar

Simple restic image for kubernetes, published as `ghcr.io/jigfox/restic-sidecar`
(`linux/amd64`, `linux/arm64`). Fork of
[klauserber/restic-kubernetes](https://github.com/klauserber/restic-kubernetes)
(Docker Hub `isi006/restic-kubernetes`) without the bundled exporter and InfluxDB CLI.

Every release publishes `:X.Y.Z` and `:latest` (see "Development and
releases" below).

- Meant to be added as sidecar container in kubernetes deployment, statefulset, or daemonset
- Used for backing up kubernetes PVC/PV data to some form of external storage
    - External storage can be:
        - kubernetes PVC backed by NFS or hostPath
        - Supported restic storage (S3, B2, etc) - see restic documentation, https://restic.readthedocs.io/en/stable/030_preparing_a_new_repo.html
- Also handles restores itself via `RESTIC_RESTORE=1`  as a initContainer (see below)

## Image contents

Based on `restic/restic` (alpine, multi-arch: amd64/arm64) — restic comes from the base image:

- supercronic, tini

Nothing else: hook scripts in `RESTIC_SCRIPTS_DIR` only have restic, busybox and
what the base image ships (e.g. jq, ssh). Up to 2.9 the image also carried kubectl,
curl and the MySQL client.

## Behavior

On startup the container:

1. Runs `restic unlock`
2. Checks the repository at `RESTIC_REPOSITORY` and initializes it (`restic init`) if it does not exist (restic exit code 10). Any other error (network, credentials, lock) exits non-zero, so a temporarily unreachable repository is never mistaken for a new one
3. Then, depending on configuration:
    - `RESTIC_RESTORE=1`: restores `RESTIC_RESTORE_SNAPSHOT` (default `latest`) into `/`, unless the marker file `${RESTIC_DATA_DIR}/restic-restored.txt` already exists (restore already happened). If the repository is missing, or has no snapshot for `RESTIC_HOST`, the marker is written instead and the container exits (fresh start, nothing to restore). A failed restore exits non-zero without writing the marker, so the initContainer is retried instead of the app starting on partial data
    - `RESTIC_INSTANT_BACKUP=1`: runs a single backup and exits
    - default: starts supercronic with `BACKUP_CRON`/`CHECK_CRON` (job output goes to the container log)

Additional behavior:

- `RESTIC_BACKUP_ON_EXIT=1` (default): runs a final backup on SIGTERM (pod shutdown)
- Hook scripts: `*.sh` files in `${RESTIC_SCRIPTS_DIR}/{pre,post}-backup.d` and `${RESTIC_SCRIPTS_DIR}/{pre,post}-restore.d` are executed around backup/restore (mount e.g. `configmap`/`emptyDir` at `RESTIC_SCRIPTS_DIR`)
- Marker files (in `${RESTIC_DATA_DIR}${RESTIC_MARKER_FILE_SUBDIR}`):
    - `restic-restored.txt` — written after a successful restore; delete it to force a full restore on next start
    - `restic-restore-inprogress.txt` — written while a restore runs; concurrent backup/restore processes wait for it to disappear

Occasionally check container logs to see backup results.

The image runs as root by default but works as any user (e.g. `securityContext.runAsUser` matching the app's files): cron, the crontab and the restic cache only use `/tmp`.

## Environment variables

| Variable | Default | Description |
|---|---|---|
| `BACKUP_SOURCE` | `/data` | Folder to be backed up |
| `RESTIC_REPOSITORY` | `/repo` | Restic repository (backup storage location, any restic-supported backend) |
| `RESTIC_PASSWORD` | - | **Required** (or `RESTIC_PASSWORD_FILE`/`RESTIC_PASSWORD_COMMAND`): password for the restic repository. Without one every script exits with an error; there is no default |
| `BACKUP_CRON` | `0 0 * * *` | Cron expression for backup timing |
| `CHECK_CRON` | `00 04 * * 1` | Cron expression for `restic check` |
| `RESTIC_FORGET_ARGS` | `--keep-last 7` | Arguments for `restic forget`; set to `""` to never run forget |
| `RESTIC_BACKUP_OPTIONS` | `""` | Extra arguments for `restic backup` |
| `RESTIC_BACKUP_TIMEOUT` | `""` | Kill `restic backup` (SIGKILL) after this long, e.g. `2h` (busybox `timeout` duration: `s`, `m`, `h`, `d`); empty or `0` = no limit. A backup stuck on an unreachable source (hard NFS mount) otherwise holds its repository lock indefinitely and every `restic forget` on a shared repository fails behind it. Size it well above the longest regular backup, including the first full one |
| `RESTIC_RESTORE_OPTIONS` | `""` | Extra arguments for `restic restore` |
| `RESTIC_HOST` | `localhost` | Host name used for `--host` in backup/restore/snapshots (identifies the source host in the repository). Defaults to the stable name `localhost` so all pods of a workload share one snapshot line — set it explicitly (e.g. per PVC) when multiple sources share a repository |
| `RESTIC_RESTORE` | `0` | `1`: restore on startup (see behavior above) |
| `RESTIC_RESTORE_SNAPSHOT` | `latest` | Snapshot to restore |
| `RESTIC_INSTANT_BACKUP` | `0` | `1`: run a single backup on startup and exit (no cron) |
| `RESTIC_BACKUP_ON_EXIT` | `1` | `1`: run a final backup on SIGTERM |
| `RESTIC_DATA_DIR` | `/data` | Where marker files are stored |
| `RESTIC_MARKER_FILE_SUBDIR` | `/` | Subdirectory for marker files within `RESTIC_DATA_DIR` |
| `RESTIC_SCRIPTS_DIR` | `/restic-scripts` | Directory containing hook script subdirectories |
| `RESTIC_CACHE_DIR` | `/tmp/restic-cache` | restic cache directory (writable for any user) |
| `CRONTAB_FILE` | `/tmp/crontab` | Where the generated crontab is written |
| `NICE_ADJUST` | `10` | Nice priority adjustment for backup/check runs |
| `IONICE_CLASS` | `2` | ionice scheduling class (best-effort) |
| `IONICE_PRIO` | `7` | ionice priority (lowest) |

The defaults are set in `scripts/init.inc.sh`, not in the image. An empty
variable gets its default too, except `RESTIC_FORGET_ARGS`,
`RESTIC_BACKUP_OPTIONS` and `RESTIC_RESTORE_OPTIONS`, where `""` is kept.

Note: ionice/nice are applied to `restic backup`, `restic forget` and `restic check`.

## Ad-hoc operations (kubectl exec)

The scripts in `/` can be executed directly in a running container for ad-hoc backups, snapshot listings and restores:

```bash
kubectl exec -it <pod> -- ./backup.sh                      # one-off backup (incl. forget + marker file)
kubectl exec -it <pod> -- ./snapshots.sh                   # list snapshots of this host
kubectl exec -it <pod> -- ./restore.sh latest --target /
kubectl exec -it <pod> -- ./restore.sh 062d760a --target / --include 'config/*'
```

- Environment: `kubectl exec` inherits the container environment (`RESTIC_PASSWORD`, `RESTIC_REPOSITORY`, ...). `RESTIC_HOST` falls back to `localhost`, the same host name the cron backups use, so ad-hoc commands stay on the same snapshot line
- `restore.sh` passes all arguments verbatim to `restic restore` (snapshot id, `--target`, `--include`, `--exclude`, ...); without a snapshot id, `restic restore` defaults to the latest snapshot
- Notes:
    - `restore.sh` writes the marker file `restic-restored.txt` — the automatic restore on the next container start is then skipped
    - `restore.sh` sets the `restic-restore-inprogress.txt` marker while running; concurrent backup/restore processes wait for it to disappear
    - restic repository lock: an ad-hoc command running at the same time as a cron backup/check may report `repo already locked` — just retry
    - the scripts assume CWD `/` (they source `./init.inc.sh`), which is the image WORKDIR and the default for `kubectl exec`

## Prometheus metrics

Unlike upstream, this image ships no exporter. Run one
[restic-exporter](https://github.com/ngosang/restic-exporter) per repository
instead of one per sidecar; it also brings a Grafana dashboard and alert rules.

## Usage

### Sidecar (continuous backup)

```yaml
containers:
  - name: app
    image: myapp
    volumeMounts:
      - name: data
        mountPath: /data
  - name: restic
    image: ghcr.io/jigfox/restic-sidecar:latest
    env:
      - name: RESTIC_REPOSITORY
        value: s3:my-bucket/backups
      - name: RESTIC_PASSWORD
        valueFrom:
          secretKeyRef:
            name: restic
            key: password
    volumeMounts:
      - name: data
        mountPath: /data
volumes:
  - name: data
    persistentVolumeClaim:
      claimName: my-data
```

### One-shot restore (initContainer)

```yaml
initContainers:
  - name: restore
    image: ghcr.io/jigfox/restic-sidecar:latest
    env:
      - name: RESTIC_RESTORE
        value: "1"
      - name: RESTIC_REPOSITORY
        value: s3:my-bucket/backups
      - name: RESTIC_PASSWORD
        valueFrom:
          secretKeyRef:
            name: restic
            key: password
    volumeMounts:
      - name: data
        mountPath: /data
```

The restore is skipped automatically on subsequent starts (marker file), so the initContainer is a no-op after the first successful restore.

### Instant backup (Job/CronJob)

Set `RESTIC_INSTANT_BACKUP=1` — the container runs one backup and exits with the backup's exit code.

## Building

```bash
mise run docker:build    # local build (restic-sidecar:dev, or IMG)
mise run docker:buildx   # multi-arch amd64/arm64 via buildx, pushes IMG
```

Releases are built by CI, see "Development and releases".

## Local testing

`mise run test` builds the image and runs the smoke tests (`test/smoke.sh`)
against it: password check, backup with hooks, forget, snapshots and check,
restore and its skip, and cron mode with the backup on SIGTERM. CI runs the
same on every PR (job `Test`).

To try it by hand:

```bash
mise run dev            # cron mode
mise run dev instant    # one backup, then exit
mise run dev restore    # restore mode
mise run dev shell      # shell in the image
```

Each builds `restic-sidecar:dev` first and runs it with the repository in
`test/repo`, the data in `test/data` (both gitignored) and the hook scripts
from `test/hooks`, with the password `local-test` unless `RESTIC_PASSWORD` is
set.

## Kyverno Policies

Injects the sidecar and init Container automatically via a [kyverno](https://kyverno.io) policy (`[% ... %]` are special Jinja2 placeholders):

```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: [% policy_name %]
spec:
  rules:
    - name: [% policy_name %]
      match:
        resources:
          kinds:
            - Pod
      preconditions:
        - key: "{{ request.object.metadata.annotations.\"restic-backup.isium.de/inject\" || 'disabled' }}"
          operator: Equals
          value: "enabled"
      mutate:
        patchStrategicMerge:
          spec:
            volumes:
              - name: restic-sshkey
                secret:
                  secretName: restic-sshkey
            initContainers:
              - name: restic-restore-init
                command:
                  - /bin/sh
                  - -c
                  - |
                    mkdir -p /root/.ssh
                    cp /root/ssh/* /root/.ssh/
                    chmod 600 /root/.ssh/*
                    /entry.sh
                image: ghcr.io/jigfox/restic-sidecar:latest
                securityContext:
                  runAsUser: 0
                  runAsGroup: 0
                envFrom:
                  - secretRef:
                      name: restic-restore-secret
                env:
                  - name: RESTIC_REPOSITORY
                    value: "[% restic_policies_repository %]{{ request.object.metadata.annotations.\"restic-backup.isium.de/backup-name\" }}"
                resources:
                  limits:
                    cpu: 500m
                    memory: 1G
                  requests:
                    cpu: 10m
                    memory: 256M
                volumeMounts:
                  - name: "{{ request.object.metadata.annotations.\"restic-backup.isium.de/data-volume-name\" || 'data' }}"
                    mountPath: /data
                  - name: restic-sshkey
                    mountPath: /root/ssh
                    readOnly: true

            containers:
              - name: restic-backup-sidecar
                image: ghcr.io/jigfox/restic-sidecar:latest
                command:
                  - /bin/sh
                  - -c
                  - |
                    mkdir -p /root/.ssh
                    cp /root/ssh/* /root/.ssh/
                    chmod 600 /root/.ssh/*
                    /entry.sh
                securityContext:
                  runAsUser: 0
                  runAsGroup: 0
                envFrom:
                  - secretRef:
                      name: restic-backup-secret
                env:
                  - name: RESTIC_REPOSITORY
                    value: "[% restic_policies_repository %]{{ request.object.metadata.annotations.\"restic-backup.isium.de/backup-name\" }}"
                resources:
                  limits:
                    cpu: 500m
                    memory: 1G
                  requests:
                    cpu: 10m
                    memory: 256M
                volumeMounts:
                  - name: "{{ request.object.metadata.annotations.\"restic-backup.isium.de/data-volume-name\" || 'data' }}"
                    mountPath: /data
                  - name: restic-sshkey
                    mountPath: /root/ssh
                    readOnly: true
```

This is only an example (with a ssh repo) as a starting point. In this case a Secret for the env vars are also needed:

```yaml

---
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: [% policy_name %]
spec:
  rules:
    - name: [% policy_name %]-sshkey
      match:
        any:
          - resources:
              kinds:
                - Namespace
      generate:
        generateExisting: true
        synchronize: true
        apiVersion: v1
        kind: Secret
        name: restic-sshkey
        namespace: "{{ request.object.metadata.name }}"

        data:
          data:
            id_ed25519: [% restic_policies_sshkey_private_b64 %]
            config: SG9zdCAqCiAgU3RyaWN0SG9zdEtleUNoZWNraW5nIG5vCiAgVXNlcktub3duSG9zdHNGaWxlIC9kZXYvbnVsbAo=

    - name: [% policy_name %]-restore
      match:
        any:
          - resources:
              kinds:
                - Namespace
      generate:
        generateExisting: true
        synchronize: true
        apiVersion: v1
        kind: Secret
        name: restic-restore-secret
        namespace: "{{ request.object.metadata.name }}"

        data:
          stringData:
            RESTIC_PASSWORD: [% restic_policies_password %]
            RESTIC_HOST: localhost
            RESTIC_RESTORE: "1"

    - name: [% policy_name %]-backup
      match:
        any:
          - resources:
              kinds:
                - Namespace
      generate:
        generateExisting: true
        synchronize: true
        apiVersion: v1
        kind: Secret
        name: restic-backup-secret
        namespace: "{{ request.object.metadata.name }}"

        data:
          stringData:
            RESTIC_PASSWORD: [% restic_policies_password %]
            RESTIC_HOST: localhost
            REFRESH_INTERVAL: "900"
            BACKUP_CRON: "30 * * * *"
            RESTIC_FORGET_ARGS: "--keep-last 12 --keep-daily 7 --keep-weekly 4 --keep-monthly 3 --keep-yearly 100 --prune"
```

## Development and releases

Changes reach `main` only through pull requests, merged with **rebase merge**
(every commit of the PR lands on `main` as it is). A PR needs green checks
(Lint, Build, Conventional commits) and an
up-to-date branch.

Every commit must be a [Conventional Commit](https://www.conventionalcommits.org)
(`type(scope): description`, `!` or a `BREAKING CHANGE:` footer for breaking
changes) with one of the types `feat`, `fix`, `perf`, `docs`, `test`,
`chore`, `ci`, `build`, `refactor`, `style` or `revert`, a header of at most
89 and a description of at most 72 characters. The rules are in
[`hk.pkl`](hk.pkl) (the `commit-msg` steps) and enforced by hk; the check
fails the PR otherwise.

On every push to `main` the Release workflow looks at the commits since the
last `v*` tag and, if they warrant it, tags, builds and publishes a release
(multi-arch image `ghcr.io/jigfox/restic-sidecar:<version>` and `:latest`
and generated release notes on the GitHub release). If nothing
is releasable the workflow ends without a release.

| Commit type | Release |
| --- | --- |
| `feat` | minor |
| `fix`, `perf` | patch |
| breaking (`!` / `BREAKING CHANGE:`) | minor while the version is 0.x, major from 1.0 on |
| `docs`, `test`, `chore`, `ci`, `build`, `refactor`, `style` | none |

Renovate uses `fix(deps)` for the base image and the Alpine packages (they end
up in the image and release) and `chore(deps)` for GitHub Actions and mise tools.

A PR from this repository (not a fork) with the label `prerelease` gets a
pre-release `v<next version>-pr.<PR number>.<run number>` on every push to the
branch: image tag and GitHub pre-release, never `:latest`. When the PR is
closed its pre-releases and tags are deleted (the images stay).

`mise install` also installs the git hooks of [hk](https://hk.jdx.dev)
(`hk.pkl`, or `hk install --mise` by hand): hygiene checks and linters on the
staged files before every commit, the commit message rules on commit and every
commit since `origin/main` on push, with the same rules as CI. `hk check --all
--profile ci` reproduces CI's lint job, `hk fix` applies whitespace and newline
fixes.

The same logic runs locally (release versions by git-cliff, configured in
`cliff.toml`; commit rules by hk):

```sh
mise run release:next             # next version, empty if nothing is releasable (--or-patch: at least a patch)
mise run release:notes -- 0.3.0   # release notes of the unreleased commits
mise run commits:check            # all commits in origin/main..HEAD allowed by hk.pkl? (optional base branch argument)
hk check --all                    # shellcheck, hadolint, actionlint, zizmor, gitleaks (CI: --profile ci)
mise run docker:build             # build the image locally (IMG, IMAGE_VERSION)
mise run docker:buildx            # build and push a multi-arch image (IMG required)
```
