#!/bin/bash
set -euo pipefail

# k3s dynamiclistener generates ECDSA P-256 API serving certificates and has no
# option to select a curve. Replace the k3s-serving secret with an ECDSA P-384
# certificate signed by the cluster's existing server CA, preserving the SANs
# recorded in the listener.cattle.io/cn-* annotations. dynamiclistener watches
# this secret and reloads the live API listener without restarting k3s.

KUBECTL="${KUBECTL:-kubectl}"
NAMESPACE="${NAMESPACE:-kube-system}"
SECRET="${SECRET:-k3s-serving}"
TLS_DIR="${TLS_DIR:-/var/lib/rancher/k3s/server/tls}"
CA_CERT="$TLS_DIR/server-ca.crt"
CA_KEY="$TLS_DIR/server-ca.key"

if [[ ! -r "$CA_CERT" || ! -r "$CA_KEY" ]]; then
  echo "k3s server CA not found in $TLS_DIR; skipping"
  exit 0
fi

secret_json=""
for _ in $(seq 1 30); do
  secret_json="$("$KUBECTL" -n "$NAMESPACE" get secret "$SECRET" -o json 2>/dev/null)" && break
  secret_json=""
  sleep 5
done
if [[ -z "$secret_json" ]]; then
  echo "secret $NAMESPACE/$SECRET not available" >&2
  exit 1
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
chmod 700 "$tmpdir"

printf '%s' "$(jq -r '.data["tls.crt"] // empty' <<<"$secret_json")" | base64 -d > "$tmpdir/current.crt"
if [[ ! -s "$tmpdir/current.crt" ]]; then
  echo "secret $NAMESPACE/$SECRET has no tls.crt" >&2
  exit 1
fi

algorithm="$(openssl x509 -in "$tmpdir/current.crt" -noout -text 2>/dev/null | awk '/Public Key Algorithm:/{print $4; exit}' || true)"
curve="$(openssl x509 -in "$tmpdir/current.crt" -noout -text 2>/dev/null | awk '/ASN1 OID:/{print $3; exit}' || true)"
if [[ "$algorithm" == "id-ecPublicKey" && "$curve" == "secp384r1" ]]; then
  exit 0
fi

sans="$(jq -r '.metadata.annotations // {} | to_entries[] | select(.key | startswith("listener.cattle.io/cn-")) | .value' <<<"$secret_json" | awk 'BEGIN { n = 0 } { if ($0 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ || $0 ~ /:/) t = "IP:"; else t = "DNS:"; printf "%s%s%s", (n++ ? "," : ""), t, $0 }')"
if [[ -z "$sans" ]]; then
  echo "secret $NAMESPACE/$SECRET has no listener.cattle.io/cn-* SAN annotations" >&2
  exit 1
fi

umask 077
openssl ecparam -name secp384r1 -genkey -noout -out "$tmpdir/leaf.key"
openssl req -new -key "$tmpdir/leaf.key" -subj "/O=k3s/CN=k3s" -out "$tmpdir/leaf.csr" >/dev/null 2>&1
mkdir -p "$tmpdir/newcerts"
: > "$tmpdir/index.txt"
printf '01%s\n' "$(openssl rand -hex 7)" > "$tmpdir/serial"

cat > "$tmpdir/ca.cnf" <<EOF
[ ca ]
default_ca = CA_default
[ CA_default ]
dir = $tmpdir
database = $tmpdir/index.txt
new_certs_dir = $tmpdir/newcerts
serial = $tmpdir/serial
certificate = $CA_CERT
private_key = $CA_KEY
default_md = sha256
policy = policy_any
x509_extensions = leaf_ext
unique_subject = no
[ policy_any ]
organizationName = supplied
commonName = supplied
[ leaf_ext ]
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = $sans
EOF

start_date="$(date -u -d '1 hour ago' +%y%m%d%H%M%SZ)"
end_date="$(date -u -d '+365 days' +%y%m%d%H%M%SZ)"
openssl ca -batch -notext -config "$tmpdir/ca.cnf" -in "$tmpdir/leaf.csr" -out "$tmpdir/leaf.crt" -startdate "$start_date" -enddate "$end_date" >/dev/null 2>&1
openssl verify -CAfile "$CA_CERT" "$tmpdir/leaf.crt" >/dev/null
awk '1' "$tmpdir/leaf.crt" "$CA_CERT" > "$tmpdir/chain.crt"
fingerprint="SHA1=$(openssl x509 -in "$tmpdir/leaf.crt" -outform DER | sha1sum | awk '{print toupper($1)}')"

jq -n \
  --arg crt "$(base64 -w0 "$tmpdir/chain.crt")" \
  --arg key "$(base64 -w0 "$tmpdir/leaf.key")" \
  --arg fingerprint "$fingerprint" \
  '{data: {"tls.crt": $crt, "tls.key": $key}, metadata: {annotations: {"listener.cattle.io/fingerprint": $fingerprint}}}' \
  > "$tmpdir/patch.json"

"$KUBECTL" -n "$NAMESPACE" patch secret "$SECRET" --type merge --patch-file "$tmpdir/patch.json" >/dev/null
echo "Updated $NAMESPACE/$SECRET to ECDSA P-384 ($fingerprint)"
