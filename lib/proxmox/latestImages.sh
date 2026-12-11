#!/usr/bin/env bash
# =============================================================================
# Discover the latest published cloud image for each base distro
#
# packer/variables.pkr.hcl pins a known-good version per distro. Those pins are
# the baseline a normal rebuild (d22/d23) uses, and they only move in a commit.
# This file answers the other question: what is current RIGHT NOW upstream?
#
# Each distro gets its own authoritative source, never a directory-listing
# guess at which release is newest:
#
#   ubuntu  changelogs.ubuntu.com/meta-release-lts - the LTS feed apt itself
#           uses for release upgrades. We take the newest entry with
#           "Supported: 1", so a release is picked up only once Canonical
#           supports it, and an EOL one drops out on its own.
#   debian  deb.debian.org/debian/dists/stable/Release - Codename and Version
#           of whatever is stable today, so a release transition needs no edit
#           here.
#   fedora  the highest numbered directory under dl.fedoraproject.org's
#           releases/, then that release's own Generic qcow2 filename. Fedora
#           has no LTS and no stable pointer, and the compose suffix (-1.7)
#           changes per release, so it has to be read from the index.
#
# dl.fedoraproject.org is used for DISCOVERY because it is canonical;
# download.fedoraproject.org is used in the resulting URL because it is the
# mirror redirector and downloads faster.
# =============================================================================

# discoverLatestImage <ubuntu|debian|fedora>
# Prints "<version> <url>" on success. All diagnostics go to stderr so the
# caller can capture stdout directly.
function discoverLatestImage() {
  local distro="$1"
  case "$distro" in
    ubuntu) _latestUbuntuImage ;;
    debian) _latestDebianImage ;;
    fedora) _latestFedoraImage ;;
    *) echo "Unknown distro '$distro'" >&2; return 1 ;;
  esac
}

function _latestUbuntuImage() {
  local feed dist version
  feed=$(curl -sf --max-time 25 https://changelogs.ubuntu.com/meta-release-lts 2>/dev/null) || {
    echo "Could not reach changelogs.ubuntu.com" >&2; return 1
  }

  # Blocks are newest-last. Keep Dist/Version only while Supported is 1, and
  # emit the final such pair. Version reads "26.04.1 LTS" - we want "26.04".
  read -r dist version <<<"$(printf '%s\n' "$feed" | awk '
    /^Dist:/    { d=$2 }
    /^Version:/ { split($2, p, "."); v=p[1] "." p[2] }
    /^Supported:[[:space:]]*1/ { ld=d; lv=v }
    END { if (ld != "") print ld, lv }
  ')"

  [ -n "$dist" ] && [ -n "$version" ] || { echo "No supported LTS in the Ubuntu feed" >&2; return 1; }
  printf '%s https://cloud-images.ubuntu.com/%s/current/%s-server-cloudimg-amd64.img\n' \
    "$version" "$dist" "$dist"
}

function _latestDebianImage() {
  local release codename major
  release=$(curl -sf --max-time 25 https://deb.debian.org/debian/dists/stable/Release 2>/dev/null) || {
    echo "Could not reach deb.debian.org" >&2; return 1
  }
  codename=$(printf '%s\n' "$release" | sed -n 's/^Codename: *//p' | head -1)
  # "13.8" is the point release; the image filename carries the major only.
  major=$(printf '%s\n' "$release" | sed -n 's/^Version: *//p' | head -1 | cut -d. -f1)

  [ -n "$codename" ] && [ -n "$major" ] || { echo "Could not parse the Debian stable Release file" >&2; return 1; }
  printf '%s https://cloud.debian.org/images/cloud/%s/latest/debian-%s-genericcloud-amd64.qcow2\n' \
    "$major" "$codename" "$major"
}

function _latestFedoraImage() {
  local base="https://dl.fedoraproject.org/pub/fedora/linux/releases"
  local version image

  version=$(curl -sf --max-time 25 "$base/" 2>/dev/null \
            | grep -oE 'href="[0-9]+/"' | grep -oE '[0-9]+' | sort -n | tail -1)
  [ -n "$version" ] || { echo "Could not list Fedora releases" >&2; return 1; }

  image=$(curl -sf --max-time 25 "$base/$version/Cloud/x86_64/images/" 2>/dev/null \
          | grep -oE "Fedora-Cloud-Base-Generic-$version[0-9.-]*\.x86_64\.qcow2" | sort -u | head -1)
  [ -n "$image" ] || { echo "Fedora $version has no Generic cloud image published yet" >&2; return 1; }

  printf '%s https://download.fedoraproject.org/pub/fedora/linux/releases/%s/Cloud/x86_64/images/%s\n' \
    "$version" "$version" "$image"
}
