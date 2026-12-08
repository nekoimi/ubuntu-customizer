#!/usr/bin/env bash
# Local command-line entry. GitHub Actions and a Runner are not required.
set -euo pipefail
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
usage() {
    cat <<'EOF'
Usage: bash build.sh [command] [options]

  setup                 Install build dependencies (uses sudo if needed)
  check [--profile FILE] Check host tools, resources and output paths; no writes
  check-downloads       Check GitHub downloads with build proxy settings; no ISO build
  test                  Run safety tests and script static checks
  vm-test [options]     Run a file-backed QEMU/KVM installation test (Linux)
  build [options]       Build the ISO (default command; uses sudo if needed)
  help                  Show this help

Examples:
  bash build.sh setup
  bash build.sh check
  bash build.sh build
  bash build.sh build --build-id local-001
  bash build.sh build --config /path/to/build.json
  bash build.sh build --profile profiles/debian-server.json

Password: config/local.env INITIAL_PASSWORD (legacy UBUNTU_INITIAL_PASSWORD accepted).
Build proxy: HTTP_PROXY / HTTPS_PROXY / NO_PROXY in config/local.env or environment.
Unattended install: UNATTENDED_INSTALL=true in config/local.env (default false).
Default ISO: /srv/ubuntu-customizer/releases/<build-id>/ubuntu-custom-server.iso
EOF
}
as_root() {
    if [[ $EUID == 0 ]]; then
        exec "$@"
    fi
    command -v sudo >/dev/null || { echo 'sudo is required, or run this command as root.' >&2; exit 1; }
    exec sudo --preserve-env=INITIAL_PASSWORD,UBUNTU_INITIAL_PASSWORD,UNATTENDED_INSTALL,HTTP_PROXY,HTTPS_PROXY,NO_PROXY,http_proxy,https_proxy,no_proxy,NTFY_URL,NTFY_TOPIC,NTFY_TOKEN -- "$@"
}
command=${1:-build}
if (($#)); then shift; fi
case "$command" in
    help|-h|--help) usage ;;
    setup)
        (($# == 0)) || { usage >&2; exit 2; }
        as_root bash "$repo/scripts/setup-host.sh"
        ;;
    check) exec python3 "$repo/scripts/build.py" --check "$@" ;;
    check-downloads) exec python3 "$repo/scripts/build.py" --check-downloads "$@" ;;
    vm-test) exec python3 "$repo/scripts/vm_test.py" "$@" ;;
    test)
        (($# == 0)) || { usage >&2; exit 2; }
        exec bash "$repo/scripts/check.sh"
        ;;
    build)
        if [[ ${1:-} == --help || ${1:-} == -h ]]; then
            exec python3 "$repo/scripts/build.py" --help
        fi
        as_root bash "$repo/scripts/build.sh" "$@"
        ;;
    *) echo "Unknown command: $command" >&2; usage >&2; exit 2 ;;
esac
