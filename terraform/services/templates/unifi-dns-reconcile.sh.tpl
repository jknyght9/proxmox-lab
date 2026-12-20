#!/usr/bin/env bash
# Rendered by terraform templatefile() and executed on nomad01 (the only host
# allowed to reach the UniFi controller :443). Reconciles the lab's local DNS
# A-records into UniFi's static-dns store, SCOPED so it only ever deletes
# records it previously created (tracked in $STATE), never app/hand-added ones.
#
# terraform vars (single $): ${unifi_address} ${unifi_site} ${desired_json}
# bash vars are written with $ so templatefile emits a literal $.
set -euo pipefail

BASE_URL="https://${unifi_address}/proxy/network/v2/api/site/${unifi_site}/static-dns"
DESIRED_JSON='${desired_json}'

: "$${UNIFI_API_KEY:?UNIFI_API_KEY env var required}"
STATE_DIR=/opt/unifi-dns-tf
STATE="$STATE_DIR/managed.json"
mkdir -p "$STATE_DIR"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Serialize against every other UniFi DNS writer (coordinated with lab-templates'
# modules/dns-unifi). The UDM API has no transaction semantics, so concurrent
# reconciles can race on a stale GET — one writer deleting a record another just
# created. All writers take the same host lock on nomad01; -w 30 so a wedged
# writer fails rather than queueing forever. Lock is held (fd 9) until exit.
exec 9>/var/lock/unifi-dns-tf.lock
flock -w 30 9 || { echo "[!] could not acquire /var/lock/unifi-dns-tf.lock within 30s" >&2; exit 1; }

curl_api() {
  # $1=method  $2=path-suffix  $3=json-body(optional)
  local method="$1" path="$2" data="$${3:-}" code
  if [ -n "$data" ]; then
    code="$(curl -sk -m 15 -o "$TMP/resp" -w '%%{http_code}' -X "$method" \
      -H "X-API-KEY: $UNIFI_API_KEY" -H 'Content-Type: application/json' -H 'Accept: application/json' \
      "$BASE_URL$path" -d "$data")"
  else
    code="$(curl -sk -m 15 -o "$TMP/resp" -w '%%{http_code}' -X "$method" \
      -H "X-API-KEY: $UNIFI_API_KEY" -H 'Accept: application/json' "$BASE_URL$path")"
  fi
  if [ "$code" -ge 400 ]; then
    echo "[!] UniFi API $method $BASE_URL$path -> HTTP $code" >&2
    cat "$TMP/resp" >&2 2>/dev/null || true; echo >&2
    return 1
  fi
  cat "$TMP/resp"
}

echo "[+] Fetching existing UniFi static-dns records..."
curl_api GET "" > "$TMP/existing.json"

echo "$DESIRED_JSON" > "$TMP/desired.json"
mapfile -t DESIRED < <(jq -r '.[] | "\(.key)|\(.value)"' "$TMP/desired.json" | sort -u)

# Index existing A-records: "key|value" -> _id
declare -A EXISTING_ID
while IFS='|' read -r k v id; do
  [ -n "$k" ] && EXISTING_ID["$k|$v"]="$id"
done < <(jq -r '.[] | select(.record_type=="A") | "\(.key)|\(.value)|\(._id)"' "$TMP/existing.json")

# Create desired records that don't already exist
created=0
for kv in "$${DESIRED[@]:-}"; do
  [ -z "$kv" ] && continue
  if [ -n "$${EXISTING_ID[$kv]:-}" ]; then continue; fi
  key="$${kv%%|*}"; value="$${kv##*|}"
  body="$(jq -nc --arg k "$key" --arg v "$value" '{key:$k, record_type:"A", value:$v, enabled:true}')"
  curl_api POST "" "$body" >/dev/null
  echo "  + created $key -> $value"
  created=$((created + 1))
done

# Scoped prune: delete only records WE previously created (in $STATE) that are
# no longer desired. Records added via the app/UI are absent from $STATE and
# are left untouched.
deleted=0
declare -A DESIRED_SET
for kv in "$${DESIRED[@]:-}"; do [ -n "$kv" ] && DESIRED_SET["$kv"]=1; done
if [ -f "$STATE" ]; then
  mapfile -t PRIOR < <(jq -r '.[]' "$STATE" 2>/dev/null | sort -u)
  for kv in "$${PRIOR[@]:-}"; do
    [ -z "$kv" ] && continue
    if [ -z "$${DESIRED_SET[$kv]:-}" ]; then
      id="$${EXISTING_ID[$kv]:-}"
      if [ -n "$id" ]; then
        curl_api DELETE "/$id" >/dev/null
        echo "  - deleted $kv"
        deleted=$((deleted + 1))
      fi
    fi
  done
fi

# Persist the new managed set (= desired)
printf '%s\n' "$${DESIRED[@]:-}" | jq -R . | jq -s 'map(select(length > 0))' > "$STATE"

echo "[+] UniFi DNS reconcile complete: $created created, $deleted deleted, $${#DESIRED[@]} desired."

# =============================================================================
# AD zone forward (optional)
#
# Samba AD publishes its discovery records under underscore labels
# (_ldap._tcp, _kerberos._udp, _msdcs and the per-DC GUID CNAMEs beneath it).
# UniFi cannot hold them and cannot forward them by name either: the
# FORWARD_DOMAIN validator rejects any domain containing an underscore label,
#   domain="_msdcs.example.net" -> 400 "domain must be valid domain"
# so there is no way to forward just the AD subtree. Verified on Network
# 11.1.61, 2026-12-17.
#
# Forwarding the WHOLE zone works instead, and is safe because dnsmasq answers
# from its local host-records first and consults a forward only for names it
# has no local answer for. So the lab's own A records above keep being served
# by UniFi, while everything else under the zone (the entire AD tree) comes
# from a DC. Measured: with the forward active, vault.<zone> still resolved to
# the Traefik VIP from UniFi even though the DC answers NXDOMAIN for it.
#
# This is why the forward is the right shape and static SRV records are not:
# nothing here needs regenerating when a DC is added, removed or rebuilt.
#
# Each write reloads dnsmasq and the gateway stops answering for 1-2s, and a
# new forward takes ~13s to become observable, so this only ever writes when
# something is actually missing.
# =============================================================================
FORWARD_ZONE='${ad_forward_zone}'
FORWARD_IPS='${ad_forward_ips}'
FWSTATE="$STATE_DIR/forwards.json"

if [ -n "$FORWARD_ZONE" ] && [ -n "$FORWARD_IPS" ]; then
  echo "[+] Reconciling AD zone forward for $FORWARD_ZONE..."
  INT_BASE="https://${unifi_address}/proxy/network/integration/v1"

  int_api() {
    local method="$1" path="$2" data="$${3:-}" code
    if [ -n "$data" ]; then
      code="$(curl -sk -m 15 -o "$TMP/iresp" -w '%%{http_code}' -X "$method" \
        -H "X-API-KEY: $UNIFI_API_KEY" -H 'Content-Type: application/json' -H 'Accept: application/json' \
        "$INT_BASE$path" -d "$data")"
    else
      code="$(curl -sk -m 15 -o "$TMP/iresp" -w '%%{http_code}' -X "$method" \
        -H "X-API-KEY: $UNIFI_API_KEY" -H 'Accept: application/json' "$INT_BASE$path")"
    fi
    if [ "$code" -ge 400 ]; then
      echo "[!] UniFi integration API $method $path -> HTTP $code" >&2
      cat "$TMP/iresp" >&2 2>/dev/null || true; echo >&2
      return 1
    fi
    cat "$TMP/iresp"
  }

  # The integration API keys sites by UUID, not by the short name the v2 API
  # uses, so look it up rather than taking it as another terraform input.
  SITE_ID="$(int_api GET "/sites" | jq -r --arg n "${unifi_site}" \
    '.data[] | select(.internalReference == $n or .name == $n) | .id' | head -1)"
  if [ -z "$SITE_ID" ]; then
    echo "[!] could not resolve integration siteId for site '${unifi_site}' - skipping the AD forward" >&2
  else
    POLICIES="$(int_api GET "/sites/$SITE_ID/dns/policies?limit=200")"

    # The controller accepts duplicate domains without complaint, so match on
    # the (domain, ipAddress) pair and keep the ids we created in state. A
    # create-if-absent keyed on domain alone would accumulate duplicates on
    # every run.
    NEW_IDS=""
    for ip in $FORWARD_IPS; do
      existing="$(echo "$POLICIES" | jq -r --arg d "$FORWARD_ZONE" --arg ip "$ip" \
        '.data[] | select(.type == "FORWARD_DOMAIN" and .domain == $d and .ipAddress == $ip) | .id' | head -1)"
      if [ -n "$existing" ]; then
        echo "    forward $FORWARD_ZONE -> $ip already present"
        NEW_IDS="$NEW_IDS $existing"
        continue
      fi
      body="$(jq -nc --arg d "$FORWARD_ZONE" --arg ip "$ip" \
        '{type:"FORWARD_DOMAIN", enabled:true, domain:$d, ipAddress:$ip}')"
      id="$(int_api POST "/sites/$SITE_ID/dns/policies" "$body" | jq -r '.id // empty')"
      if [ -n "$id" ]; then
        echo "  + created forward $FORWARD_ZONE -> $ip"
        NEW_IDS="$NEW_IDS $id"
      fi
    done

    # Scoped prune: drop only forwards THIS script created that are no longer
    # wanted (a DC was removed or re-addressed). Hand-added ones are not in
    # state and are left alone.
    if [ -f "$FWSTATE" ]; then
      for old in $(jq -r '.[]' "$FWSTATE" 2>/dev/null); do
        case " $NEW_IDS " in *" $old "*) continue ;; esac
        int_api DELETE "/sites/$SITE_ID/dns/policies/$old" >/dev/null 2>&1 \
          && echo "  - deleted stale forward $old"
      done
    fi
    printf '%s\n' $NEW_IDS | jq -R . | jq -s 'map(select(length > 0))' > "$FWSTATE"
  fi
fi
