#!/bin/bash
# Replicate SYSVOL from the PDC emulator.
#
# Managed by terraform/services/samba-ad-sysvol.tf. Do not edit on the host;
# the next apply overwrites it.
#
# Samba replicates the directory but not SYSVOL's file contents, so without
# this a replica DC serves GPOs and NETLOGON scripts that are not there. See
# the header of samba-ad-sysvol.tf for the full reasoning.
set -euo pipefail

SOURCE_HOST="${source_host}"
DEST="${dest_path}"
DC_NAME="${dc_name}"
KEY=/etc/sysvol-sync/id_ed25519
KNOWN_HOSTS=/etc/sysvol-sync/known_hosts

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"; }

CID=$(docker ps -q --filter name=samba-ad | head -1)

# Never pull onto the PDC emulator. If that role is transferred here, the local
# tree becomes the authoritative one and pulling would overwrite it with the
# previous holder's now-stale copy.
if [ -n "$CID" ]; then
  if docker exec "$CID" samba-tool fsmo show 2>/dev/null \
     | grep -q "PdcEmulationMasterRole owner: CN=NTDS Settings,CN=$DC_NAME,"; then
    log "$DC_NAME holds the PDC emulator role - its sysvol is authoritative, nothing to pull"
    exit 0
  fi
fi

if [ ! -d "$DEST" ]; then
  log "destination $DEST does not exist - is this DC provisioned?"
  exit 1
fi

log "pulling sysvol from $SOURCE_HOST"

# -X carries user.NTACL, which is where the NT ACLs live; -A carries the POSIX
# ACLs; --numeric-ids keeps the Samba idmap owners (3000000 and friends) intact
# instead of resolving them against this host's passwd database, which does not
# know them.
rsync -a -H -X -A --numeric-ids --delete \
  -e "ssh -i $KEY -o IdentitiesOnly=yes -o UserKnownHostsFile=$KNOWN_HOSTS -o StrictHostKeyChecking=yes" \
  "root@$SOURCE_HOST:/" "$DEST/"

# A fresh replica's sysvol root arrives mode 0755 root:root with no ACL at all,
# and a file written to the source outside Samba (the logon script) has no
# NTACL xattr to copy. sysvolreset rebuilds both from the directory.
if [ -n "$CID" ]; then
  if ! docker exec "$CID" samba-tool ntacl sysvolcheck > /dev/null 2>&1; then
    log "sysvolcheck reported a mismatch - reapplying ACLs from the directory"
    docker exec "$CID" samba-tool ntacl sysvolreset
  fi
fi

log "sysvol in sync"
