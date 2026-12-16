#!/bin/bash

rm -rf certs
mkdir -pv certs

cd certs

openssl genrsa -out ca.key 4096

openssl req -x509 -new -nodes -key ca.key -sha256 -days 3650 \
  -subj "/C=US/ST=State/L=City/O=MyOrg/CN=MyRootCA" \
  -out ca.crt

DOMAIN="example.com"
P12_PASSWORD="changeit"

for USER in alice bob charlie; do
  # 1. Generate the user private key
  openssl genrsa -out "${USER}.key" 2048

  # 2. Create the Certificate Signing Request (CSR)
  openssl req -new -key "${USER}.key" \
    -subj "/C=US/ST=State/L=City/O=MyOrg/CN=${USER}/emailAddress=${USER}@${DOMAIN}" \
    -out "${USER}.csr"

  # 3. Create the client extension config
  cat > "${USER}.ext" <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature
extendedKeyUsage = clientAuth
subjectAltName = email:${USER}@${DOMAIN}
EOF

  # 4. Sign the CSR with the Root CA
  openssl x509 -req -in "${USER}.csr" -CA ca.crt -CAkey ca.key -CAcreateserial \
    -out "${USER}.crt" -days 365 -sha256 -extfile "${USER}.ext"

  # 5. Export to PKCS#12 (.p12) for browser import
  openssl pkcs12 -export \
    -inkey "${USER}.key" \
    -in "${USER}.crt" \
    -certfile ca.crt \
    -out "${USER}.p12" \
    -passout "pass:${P12_PASSWORD}"
done

for USER in alice bob charlie; do
  openssl verify -purpose sslclient -CAfile ca.crt "${USER}.crt"
done
