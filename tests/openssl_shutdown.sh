#!/bin/sh
# Run from the repository root. Keep the two OpenSSL runtimes in separate processes.
set -eu
mkdir -p build
cc -std=c11 -Wall -Wextra -o build/shutdown_server tests/shutdown_server.c -lssl -lcrypto
nim c -d:ssl --outdir:build tests/test_openssl_shutdown.nim
probe="$PWD/build/test_openssl_shutdown"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -nodes -subj /CN=localhost -addext subjectAltName=IP:127.0.0.1 \
  -keyout server.key -out server.pem
"$probe"
