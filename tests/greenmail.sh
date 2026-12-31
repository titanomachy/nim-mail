#!/bin/sh
# Run from the repository root with GreenMail standalone in build/.
set -eu
jar=build/greenmail-standalone-2.1.3.jar
echo "9457fdaf45ded6c87bf84a321a5ced4b4b5e72b1d03686b778df381378afc4c8  $jar" | sha256sum -c -
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
keytool -genkeypair -alias localhost -keyalg RSA -keysize 2048 -validity 1 \
  -dname CN=localhost -ext SAN=ip:127.0.0.1 -storetype PKCS12 \
  -keystore "$tmp/server.p12" -storepass test-password
keytool -exportcert -rfc -alias localhost -keystore "$tmp/server.p12" \
  -storepass test-password -file "$tmp/server.pem"
nim c --hints:off -d:ssl --outdir:build tests/test_greenmail.nim
java -cp "$jar" -Dgreenmail.tls.keystore.file="$tmp/server.p12" \
  -Dgreenmail.tls.keystore.password=test-password \
  tests/GreenMailInterop.java build/test_greenmail "$tmp/server.pem"
