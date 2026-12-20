#!/usr/bin/env bash
# Remove Docker's chains from whichever iptables backend Docker is NOT using.
#
# Installed by packer/build_nomad.pkr.hcl as an ExecStartPre on docker.service.
#
# Why this exists. The kernel evaluates the nft and legacy backends BOTH, but
# Docker maintains its rules in only one of them, the one the `iptables`
# alternative points at when dockerd starts. If that alternative ever changes,
# or Docker starts once under the other backend, the abandoned copy is left
# behind, and that copy ends with:
#
#   -A DOCKER ! -i docker0 -o docker0 -j DROP
#
# with no per-port ACCEPT above it, because Docker is no longer adding them
# there. Every externally originated packet to a published port is then
# dropped, while the live backend looks perfectly correct. Nothing logs it.
#
# Observed on nomad03 on 2026-12-17: a container published on :19999 answered
# locally and timed out from every other host. nomad01 and nomad02 had no
# legacy Docker chains at all, so it was one node's drift, not a design fault.
#
# Running this as ExecStartPre is what makes it safe: if the backend detection
# is ever wrong and this prunes the live one, dockerd rebuilds its chains
# immediately afterwards. Tailscale's chains (ts-*) are deliberately untouched;
# containerboot genuinely uses the legacy backend on these nodes.
set -euo pipefail

live="$(readlink -f "$(command -v iptables)" 2>/dev/null || echo /usr/sbin/iptables-nft)"
case "$live" in
  *iptables-nft)    stale=iptables-legacy ;;
  *iptables-legacy) stale=iptables-nft ;;
  *) echo "[docker-prune-stale-iptables] unknown backend '$live', doing nothing" >&2; exit 0 ;;
esac

command -v "$stale" >/dev/null 2>&1 || exit 0

pruned=0
for table in filter nat; do
  # The jumps out of the builtin chains have to go first, or the chains they
  # point at cannot be deleted. Matched on the Docker target or on docker0 so
  # nothing else in a builtin chain is touched.
  while read -r _ chain rest; do
    [ -n "${chain:-}" ] || continue
    # shellcheck disable=SC2086
    "$stale" -t "$table" -D "$chain" $rest 2>/dev/null && pruned=$((pruned + 1)) || true
  done < <("$stale" -t "$table" -S 2>/dev/null \
            | grep -E '^-A (INPUT|OUTPUT|FORWARD|PREROUTING|POSTROUTING) ' \
            | grep -E 'j DOCKER|docker0|172\.17\.')

  # Then flush every Docker chain before deleting any, since they reference
  # each other.
  mapfile -t chains < <("$stale" -t "$table" -S 2>/dev/null | awk '/^-N DOCKER/ {print $2}')
  for c in "${chains[@]:-}"; do [ -n "$c" ] && "$stale" -t "$table" -F "$c" 2>/dev/null || true; done
  for c in "${chains[@]:-}"; do [ -n "$c" ] && "$stale" -t "$table" -X "$c" 2>/dev/null || true; done
  [ "${#chains[@]}" -gt 0 ] && pruned=$((pruned + ${#chains[@]})) || true
done

if [ "$pruned" -gt 0 ]; then
  echo "[docker-prune-stale-iptables] removed $pruned stale Docker rules/chains from $stale (Docker uses $live)"
fi
exit 0
