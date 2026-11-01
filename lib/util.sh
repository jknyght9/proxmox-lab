#!/usr/bin/env bash

# Colors for terminal outputs
C_RESET="\033[0m"
C_RED="\033[0;31m"
C_GREEN="\033[0;32m"
C_YELLOW="\033[1;33m"
C_BLUE="\033[0;34m"
C_CYAN="\033[0;36m"
C_DIM="\033[2m"
C_BOLD="\033[1m"

# Debug mode — set via --debug flag in setup.sh
DEBUG_MODE="${DEBUG_MODE:-false}"
LOG_FILE="${LOG_FILE:-/tmp/proxmox-lab-$(date +%Y%m%d-%H%M%S).log}"

# Functions for colorized output
function info()         { echo -e "${C_BLUE}[+] $*${C_RESET}"; }
function doing()        { echo -e "${C_BLUE}[>] $*${C_RESET}"; }
function success()      { echo -e "${C_GREEN}[✓] $*${C_RESET}"; }
function error()        { echo -e "${C_RED}[✗] $*${C_RESET}"; }
function warn()         { echo -e "${C_YELLOW}[!] $*${C_RESET}"; }
function question()     { echo -e "  ${C_YELLOW}[?] $*${C_RESET}"; }

# Run a command with a spinner (suppressed output unless --debug)
# Usage: run_step "Description" command arg1 arg2 ...
# In debug mode: shows full output. In normal mode: spinner + log to file.
function run_step() {
  local description="$1"
  shift

  if [ "$DEBUG_MODE" = "true" ]; then
    doing "$description"
    "$@"
    local rc=$?
    [ $rc -eq 0 ] && success "$description" || error "$description (exit $rc)"
    return $rc
  fi

  # Normal mode: spinner with output captured to log file
  printf "  ${C_CYAN}⟳${C_RESET} %s..." "$description"

  "$@" >> "$LOG_FILE" 2>&1 &
  local pid=$!
  local spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  local i=0

  while kill -0 "$pid" 2>/dev/null; do
    printf "\r  ${C_CYAN}%s${C_RESET} %s..." "${spin:i++%${#spin}:1}" "$description"
    sleep 0.1
  done

  wait "$pid"
  local rc=$?

  if [ $rc -eq 0 ]; then
    printf "\r  ${C_GREEN}✓${C_RESET} %s\n" "$description"
  else
    printf "\r  ${C_RED}✗${C_RESET} %s ${C_DIM}(see %s)${C_RESET}\n" "$description" "$LOG_FILE"
  fi
  return $rc
}

# Check for required tools and Docker Engine
function checkRequirements() {
  # Check if sshpass is installed
  if ! command -v sshpass >/dev/null 2>&1; then
    error "'sshpass' is not installed. Please install it and try again."
    echo "  Debian/Ubuntu: sudo apt install sshpass"
    echo "  macOS (Homebrew): brew install hudochenkov/sshpass/sshpass"
    echo "  Fedora: sudo dnf install sshpass"
    exit 1
  fi
  
  # Check if jq is installed
  if ! command -v jq >/dev/null 2>&1; then
    error "'jq' is not installed. Please install it and try again."
    echo "  Debian/Ubuntu: sudo apt install jq"
    echo "  macOS (Homebrew): brew install jq"
    echo "  Fedora: sudo dnf install jq"
    exit 1
  fi

  # Check if yq is installed (mikefarah/yq — Go implementation)
  # The Python yq (kislyuk/yq) has incompatible expression syntax and
  # will silently return empty strings for our queries.
  if ! command -v yq >/dev/null 2>&1; then
    error "'yq' is not installed. Please install mikefarah/yq (Go) and try again."
    echo "  Debian/Ubuntu: sudo wget -qO /usr/local/bin/yq https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64 && sudo chmod +x /usr/local/bin/yq"
    echo "  macOS (Homebrew): brew install yq"
    echo "  Fedora: sudo dnf install yq"
    exit 1
  fi
  if ! yq --version 2>&1 | grep -qiE 'mikefarah|github\.com/mikefarah'; then
    error "Detected an incompatible 'yq'. This project requires mikefarah/yq (Go), not Python yq."
    echo "  Found: $(yq --version 2>&1)"
    echo "  Install Go yq from https://github.com/mikefarah/yq/releases"
    exit 1
  fi

  # Check if Docker Engine is installed
  if ! command -v docker >/dev/null 2>&1; then
    error "'docker' is not installed. Please install Docker Engine."
    echo "  https://docs.docker.com/engine/install/"
    exit 1
  fi

  # Check if Docker Engine is running
  if ! docker info >/dev/null 2>&1; then
    error "Docker Engine is installed but not running or not accessible."
    echo "  Make sure the docker service is started:"
    echo "    sudo systemctl start docker"
    echo "  Or check permissions (your user may need to be in the 'docker' group)."
    exit 1
  fi

  success "All requirements met: sshpass, jq, yq, and Docker are available and running."
}

# Display a header banner
function header() {
  clear
  echo -e "${C_CYAN}"
  cat << "EOF"
   ___                                       __       _
  / _ \_ __ _____  ___ __ ___   _____  __   / /  __ _| |__
 / /_)/ '__/ _ \ \/ / '_ ` _ \ / _ \ \/ /  / /  / _` | '_ \
/ ___/| | | (_) >  <| | | | | | (_) >  <  / /__| (_| | |_) |
\/    |_|  \___/_/\_\_| |_| |_|\___/_/\_\ \____/\__,_|_.__/
EOF
  echo -e "${C_RESET}"
  echo -e "  ${C_DIM}Infrastructure-as-Code for Proxmox VE${C_RESET}"
  echo
}

# SSH command wrapper with common options (simple command)
# Uses enterprise key for Proxmox node administration (default use case)
# Arguments: $1 - user, $2 - host, $3 - command
# -n matters: without it ssh inherits and CONSUMES the caller's stdin. The
# command is passed as an argument here, so stdin is never wanted — but a loop
# of sshRun calls inside a script being driven from a pipe (./setup.sh fed
# menu answers, CI) has its remaining answers eaten by the first ssh, and the
# script then dies on an unexpected EOF. Use sshScript when stdin IS the
# payload.
function sshRun() {
  ssh -n -i "$ENTERPRISE_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR -o ConnectTimeout=5 "$1@$2" "$3"
}

# SSH command wrapper using admin key (for VMs/containers)
# Arguments: $1 - user, $2 - host, $3 - command
function sshRunAdmin() {
  ssh -n -i "$ADMIN_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR -o ConnectTimeout=5 "$1@$2" "$3"
}

# SSH command wrapper using password (for early setup before keys are distributed)
# Arguments: $1 - user, $2 - host, $3 - command
# Requires: PROXMOX_PASS to be set
function sshRunWithPassword() {
  sshpass -p "$PROXMOX_PASS" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR -o ConnectTimeout=10 "$1@$2" "$3"
}

# SSH with heredoc/multiline script support (reads from stdin)
# Uses enterprise key for Proxmox node administration (default use case)
# Arguments: $1 - user, $2 - host, remaining args passed to remote bash
# Usage: sshScript user host <<'SCRIPT' ... SCRIPT
#    or: sshScript user host < script.sh
function sshScript() {
  local user="$1"
  local host="$2"
  shift 2
  ssh -i "$ENTERPRISE_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR -o ConnectTimeout=5 "$user@$host" bash -s "$@"
}

# SSH with heredoc/multiline script support using admin key (for VMs/containers)
# Arguments: $1 - user, $2 - host, remaining args passed to remote bash
function sshScriptAdmin() {
  local user="$1"
  local host="$2"
  shift 2
  ssh -i "$ADMIN_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR -o ConnectTimeout=5 "$user@$host" bash -s "$@"
}

# SCP wrapper for copying files to Proxmox hosts (enterprise key)
# Arguments: $1 - local path, $2 - user, $3 - host, $4 - remote path
function scpTo() {
  scp -i "$ENTERPRISE_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR "$1" "$2@$3:$4"
}

# SCP wrapper for copying files to VMs/containers (admin key)
# Arguments: $1 - local path, $2 - user, $3 - host, $4 - remote path
function scpToAdmin() {
  scp -i "$ADMIN_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR "$1" "$2@$3:$4"
}

# Prompt user to press any key to continue
# function pressAnyKey()  { read -n 1 -s -p "$(question "Press any key to continue")"; echo; }
function pressAnyKey() { :; }  # Disabled for automated testing