#!/usr/bin/env bash
# TLS for a second Vault/OpenBao dev server, for the cert auth method tests in test/auth.sh: a CA, a server certificate
# for 127.0.0.1 and localhost, a listener config, and two client certificates: client (signed by the CA, which the
# cert role trusts) and stranger (self-signed). Two listeners: PORT asks for a client certificate, PORT+1 requires one
# on every request (a token revoke too).
#   test/fixtures/vault/tls.sh DIR PORT [DIR_AS_THE_SERVER_SEES_IT]
# The server: <vault|bao> server -dev -dev-root-token-id=root -dev-listen-address=127.0.0.1:<another port> -config=DIR/tls.hcl
# Throwaway keys, readable by everyone: the server may run as another user (in a container).
set -euo pipefail
d=$1 port=$2 seen=${3:-$1}
mkdir -p "$d"
cd "$d"
q() { "$@" >/dev/null 2>&1 || { echo "failed: $*" >&2; exit 1; }; }
q openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=ci-steps-test-ca -keyout ca.key -out ca.pem
printf 'subjectAltName = IP:127.0.0.1, DNS:localhost\nextendedKeyUsage = serverAuth\n' >server.ext
printf 'extendedKeyUsage = clientAuth\n' >client.ext
q openssl req -newkey rsa:2048 -nodes -subj /CN=localhost -keyout server.key -out server.csr
q openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile server.ext -out server.pem
q openssl req -newkey rsa:2048 -nodes -subj /CN=ci-steps-client -keyout client.key -out client.csr
q openssl x509 -req -in client.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile client.ext -out client.pem
q openssl req -newkey rsa:2048 -nodes -subj /CN=stranger -keyout stranger.key -out stranger.csr
q openssl x509 -req -in stranger.csr -signkey stranger.key -days 2 -extfile client.ext -out stranger.pem
chmod 644 ./*.key
cat >tls.hcl <<EOF
listener "tcp" {
  address       = "127.0.0.1:$port"
  tls_cert_file = "$seen/server.pem"
  tls_key_file  = "$seen/server.key"
}
listener "tcp" {
  address                            = "127.0.0.1:$((port + 1))"
  tls_cert_file                      = "$seen/server.pem"
  tls_key_file                       = "$seen/server.key"
  tls_require_and_verify_client_cert = true
  tls_client_ca_file                 = "$seen/ca.pem"
}
disable_mlock = true
EOF
