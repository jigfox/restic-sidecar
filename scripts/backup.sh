#!/bin/sh

set -eu

. ./init.inc.sh

echo "Starting backup at $(date +"%Y-%m-%d %H:%M:%S") (image version ${IMAGE_VERSION}))"
echo "Current dir: $(pwd)"

waitForRestoreCompleted

start=`date +%s`

runScripts pre-backup.d

# RESTIC_BACKUP_TIMEOUT: a backup that hangs (e.g. on an unreachable hard NFS
# mount) keeps its repository lock, and every `restic forget` of the shared
# repository fails behind it. SIGKILL works even in uninterruptible NFS waits.
# Empty or 0 means no limit (busybox `timeout 0` would kill at once).
TIMEOUT=""
case "${RESTIC_BACKUP_TIMEOUT:-}" in
  ""|0) ;;
  *) TIMEOUT="timeout -s KILL ${RESTIC_BACKUP_TIMEOUT}" ;;
esac

# `if cmd; then :; else` keeps cmd's status in $? (`if ! cmd` would reset it)
# shellcheck disable=SC2086 # word splitting of the option lists is intended
if ${TIMEOUT} nice -n ${NICE_ADJUST} ionice -c ${IONICE_CLASS} -n ${IONICE_PRIO} \
    restic backup ${BACKUP_SOURCE} \
    --host ${RESTIC_HOST} \
    --exclude ${RESTORE_IN_PROGRESS_MARKER_FILENAME} \
    ${RESTIC_BACKUP_OPTIONS}; then
    :
else
    BACKUP_RESULT=$?
    if [ "${BACKUP_RESULT}" = 137 ] && [ -n "${TIMEOUT}" ]; then
        echo "Backup killed after RESTIC_BACKUP_TIMEOUT=${RESTIC_BACKUP_TIMEOUT}"
    else
        echo "Backup failed with status ${BACKUP_RESULT}"
    fi
    # removes only stale locks, i.e. the one the killed process left behind
    restic unlock || true
    exit 1
fi

if [ -n "${RESTIC_FORGET_ARGS}" ]; then
    # a lock left by a killed process (pod deleted mid-run, SIGKILL above)
    # would otherwise block forget, which needs the repository exclusively,
    # until the pod that wrote it restarts; unlock removes only stale locks
    restic unlock || true
    # shellcheck disable=SC2086
    if nice -n ${NICE_ADJUST} ionice -c ${IONICE_CLASS} -n ${IONICE_PRIO} restic forget ${RESTIC_FORGET_ARGS} --host ${RESTIC_HOST}; then
        :
    else
        echo "Snapshot pruning failed with status $?"
        restic unlock || true
        exit 1
    fi
fi

# a volume that has been backed up counts as restored; only create the
# marker, never rewrite it, so a non-root sidecar needs no write access to a
# marker another user has written
[ -f "${RESTORED_MARKER_FILE}" ] || markRestored

end=`date +%s`
echo "Finished backup at $(date +"%Y-%m-%d %H:%M:%S") after $((end-start)) seconds"

runScripts post-backup.d
