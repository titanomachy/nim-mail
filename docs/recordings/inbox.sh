#!/bin/sh
# Run from the repository root after compiling examples/local_inbox.nim.
# Pace the local demo's output for the README recording.
set -eu
output=$(build/local_inbox)
if [ -z "${ASCIINEMA_SESSION:-}" ]; then
  trap 'printf "\033[?25h"' EXIT
fi
printf '\033[?25l\n  \033[1;36m$\033[0m build/local_inbox\n'
printf '%s\n' "$output" | tr -d '\r' | while IFS= read -r line; do
  case "$line" in
    '') printf '\n' ;;
    From:*|Subject:*) sleep 0.35; printf '  \033[36m%s:\033[0m%s\n' "${line%%:*}" "${line#*:}" ;;
    *unread) sleep 0.9; printf '  \033[1;32m%s\033[0m\n' "$line" ;;
    *) sleep 0.55; printf '  %s\n' "$line" ;;
  esac
done
