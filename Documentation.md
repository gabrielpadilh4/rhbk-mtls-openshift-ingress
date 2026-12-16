# How mTLS Works in This Setup — Technical Deep Dive

This document explains the **nuts and bolts** of the mTLS client-authentication flow built in this
repository: what each component does, why it is configured the way it is, and how a client
certificate travels from the caller all the way into a Keycloak authentication decision.

Where the [README](./README.md) is a step-by-step *how-to*, this document is the *how & why* — the
mental model you need to reason about, debug, or adapt the design.

---

## Table of Contents

- [1. The core design decision](#1-the-core-design-decision)
- [2. Who terminates TLS, and how many times](#2-who-terminates-tls-and-how-many-times)
- [3. End-to-end request flow](#3-end-to-end-request-flow)
- [4. Component-by-component breakdown](#4-component-by-component-breakdown)
- [5. The certificate's journey (data view)](#5-the-certificates-journey-data-view)
- [6. The routing label — why it appears four times](#6-the-routing-label--why-it-appears-four-times)
- [7. The three TLS trust relationships](#7-the-three-tls-trust-relationships)
- [8. How Keycloak maps a certificate to a client](#8-how-keycloak-maps-a-certificate-to-a-client)
- [9. The test certificates](#9-the-test-certificates)
- [10. Failure modes & what breaks what](#10-failure-modes--what-breaks-what)
- [11. Glossary](#11-glossary)

---

## 1. The core design decision

The whole architecture hangs on one choice:

> **mTLS is terminated at the OpenShift Ingress (HAProxy), not at Keycloak, and the client
> certificate policy is `Optional`.**

Two consequences follow from this:

1. **Keycloak never speaks mTLS itself.** It never performs the TLS client-certificate handshake.
   Instead, HAProxy performs the handshake, extracts the client certificate, and hands it to
   Keycloak *as HTTP headers*. Keycloak only has to read a header — not negotiate TLS.

2. **One hostname serves two audiences.** Because the policy is `Optional` (certificate *requested
   but not required*), the same route and hostname works for:
   - **Browser / human users** who present *no* client certificate (normal login, admin console), and
   - **Machine-to-machine clients** that *do* present an X.509 certificate for `client_credentials`
     authentication.

   If the policy were `Required`, every browser user would be blocked unless they had a client
   certificate — defeating the purpose of a shared hostname.

The trade-off of `Optional`: the ingress will *accept* a request that presents no certificate, so
**the actual enforcement of "a valid cert is required for this client" happens inside Keycloak**, per
client, via the X.509 authenticator (see [§8](#8-how-keycloak-maps-a-certificate-to-a-client)).

---

## 2. Who terminates TLS, and how many times

There are **two** TLS segments on the way in, because the route uses `reencrypt` termination:

```
Client ──TLS #1 (mTLS)──▶ HAProxy ──TLS #2 (re-encrypted)──▶ Keycloak Service/Pod
         terminated here           new TLS session here
```

- **TLS #1 (client → HAProxy):** This is where **mTLS happens**. HAProxy presents the server
  certificate for `rhbk.corp.local`, and — because `clientCertificatePolicy: Optional` — *requests*
  a client certificate. If the client sends one, HAProxy validates it against the configured client
  CA bundle.
- **TLS #2 (HAProxy → Keycloak):** `reencrypt` means HAProxy opens a **brand-new** TLS connection to
  the backend. The client certificate does **not** flow over this hop as a certificate — it has
  already been terminated. Instead HAProxy injects the cert data as `X-SSL-Client-*` HTTP headers
  into this second connection.

This is why the design is sometimes called **"mTLS offload"** or **"edge mTLS"**: the expensive and
protocol-specific part (the mutual handshake) is done once, at the edge.

> **Why `reencrypt` and not `edge` or `passthrough`?**
> - `passthrough` would forward raw TLS to Keycloak, forcing *Keycloak* to terminate mTLS — the
>   opposite of this design.
> - `edge` would leave the HAProxy→pod hop in **plaintext**, which is usually unacceptable for an
>   identity server.
> - `reencrypt` keeps the internal hop encrypted (pod traffic stays TLS) **and** lets HAProxy be the
>   place that reads the client cert and rewrites it into headers.

---

## 3. End-to-end request flow

```mermaid
sequenceDiagram
    participant C as Client (curl / browser)
    participant H as HAProxy (mTLS IngressController)
    participant S as Keycloak Service (ClusterIP)
    participant P as Keycloak Pod

    C->>H: TLS ClientHello to rhbk.corp.local
    H->>C: ServerHello + server cert + CertificateRequest (Optional)
    alt Client has a certificate
        C->>H: Client certificate
        H->>H: Validate cert against clientCA bundle (ca.crt)
    else No certificate
        C->>H: (no cert) handshake still succeeds
    end
    Note over H: TLS #1 terminated here
    H->>S: NEW TLS session (reencrypt) +<br/>X-SSL-Client-* headers injected
    S->>P: forward (internal service TLS)
    P->>P: x509cert-lookup (haproxy mode)<br/>reads x-ssl-client-der header
    P->>P: Match Subject DN → Keycloak client
    P->>C: Access token (or 401 if no/invalid match)
```

The key insight: **steps that look like "TLS" to the client become "HTTP headers" to Keycloak.**

---

## 4. Component-by-component breakdown

### 4.1 `keycloak-ingresscontroller-mtls.yaml` — the mTLS edge

```yaml
spec:
  domain: corp.local
  routeSelector:
    matchLabels:
      routing: rhbk-mtls          # only serves routes with this label
  clientTLS:
    clientCertificatePolicy: Optional   # request-but-don't-require a client cert
    clientCA:
      name: keycloak-ingress-mtls-certs # ConfigMap holding ca-bundle.pem
```

This is a **dedicated, second** IngressController — separate from the cluster's `default` one. It
exists so mTLS behavior is isolated to Keycloak's hostname and does not alter cluster-wide ingress.

- `clientCertificatePolicy: Optional` — the heart of the design. HAProxy sends a TLS
  `CertificateRequest`, but a missing client cert does **not** fail the handshake.
- `clientCA.name` — points at the `keycloak-ingress-mtls-certs` ConfigMap (created in
  `openshift-config`, from `certs/ca.crt`). HAProxy uses this CA in **two** ways:
  1. to advertise acceptable issuers in the `CertificateRequest`, and
  2. to **validate** any certificate the client actually presents.
- `routeSelector` — this controller only picks up routes labeled `routing: rhbk-mtls`.

### 4.2 `keycloak-route.yaml` — the custom route

```yaml
metadata:
  labels:
    routing: rhbk-mtls            # binds this route to the mTLS controller
spec:
  host: rhbk.corp.local
  to:
    kind: Service
    name: keycloak-instance-service
  tls:
    termination: reencrypt
    insecureEdgeTerminationPolicy: Redirect   # http → https
```

This route **replaces** the operator-generated route. It is deliberately labeled
`routing: rhbk-mtls` so it is served by the mTLS controller (and *excluded* from `default`). The
`destinationCACertificate` is **not** in the file — it is patched in at deploy time from
`svc-tls-secret` so HAProxy can trust the backend on TLS #2 (see [§7](#7-the-three-tls-trust-relationships)).

### 4.3 `keycloak.yaml` — the Keycloak CR

```yaml
spec:
  http:
    annotations:
      service.alpha.openshift.io/serving-cert-secret-name: svc-tls-secret
    tlsSecret: svc-tls-secret
  ingress:
    enabled: true                 # (disabled later, Part 2 Step 4)
    labels:
      routing: rhbk-mtls
  hostname:
    hostname: rhbk.corp.local
  proxy:
    headers: xforwarded
  additionalOptions: []           # intentionally empty — see below
```

Three things matter here:

- **`service.alpha.openshift.io/serving-cert-secret-name`** — asks OpenShift's **service CA operator**
  to mint a TLS cert for the Keycloak Service, stored in `svc-tls-secret`. This cert secures TLS #2
  and is signed by OpenShift's internal service CA.
- **`proxy.headers: xforwarded`** — tells Keycloak to trust `X-Forwarded-*` headers from the proxy
  (so it computes correct URLs, scheme `https`, client IP, etc.). This is the generic "I am behind a
  trusted reverse proxy" switch; it is a prerequisite for believing proxy-injected headers at all.
- **`additionalOptions: []`** — shipped as an *empty list on purpose*. The mTLS Keycloak settings are
  applied later with `oc patch --type=json` using `add` to `/spec/additionalOptions/-`, which
  **appends** to an existing array. If the key were absent, the append would fail; if a `--type=merge`
  patch were used instead, it would overwrite the whole list. (This is also why those patches are
  **not idempotent** — re-running them appends duplicates.)

### 4.4 The X.509 lookup SPI options (applied in Part 3)

```
spi-x509cert-lookup--provider                        = haproxy
spi-x509cert-lookup--haproxy--ssl-client-cert        = x-ssl-client-der
spi-x509cert-lookup--haproxy--certificate-chain-length = 1
```

- `provider = haproxy` — selects Keycloak's HAProxy-flavored cert-lookup provider, which knows the
  `X-SSL-Client-*` header convention HAProxy uses.
- `ssl-client-cert = x-ssl-client-der` — the header carrying the **DER-encoded** client certificate.
  This is the single most important binding: it tells Keycloak *where the cert is*.
- `certificate-chain-length = 1` — how many intermediate-chain headers to read. `1` means "just the
  leaf (client) cert, no intermediate CA headers," which matches the simple CA→leaf setup here.

---

## 5. The certificate's journey (data view)

Follow one client certificate through the system:

| Stage | Form of the certificate | Who holds / reads it |
| --- | --- | --- |
| 1. Client side | `alice.crt` + `alice.key` (PEM), or `alice.p12` in a browser | The caller |
| 2. TLS handshake | Presented in the TLS `Certificate` message of **TLS #1** | HAProxy receives & validates it against `ca.crt` |
| 3. Edge termination | HAProxy terminates TLS #1; the cert is now "consumed" | HAProxy |
| 4. Header injection | Re-encoded as **DER**, placed in the `x-ssl-client-der` header (plus other `X-SSL-Client-*` metadata headers) on **TLS #2** | HAProxy writes, Keycloak reads |
| 5. Keycloak lookup | `x509cert-lookup` (haproxy mode) decodes the DER back into an X.509 object | Keycloak pod |
| 6. Authentication | Subject DN extracted and regex-matched against the client config | Keycloak X.509 authenticator |

**The pivotal transformation is stage 3→4:** a TLS-layer credential becomes an HTTP-layer header.
After that point, *anyone who can inject that header could impersonate a client* — which is exactly
why the backend hop is TLS (`reencrypt`) and why only the trusted edge controller may reach Keycloak
on this path.

---

## 6. The routing label — why it appears four times

`routing: rhbk-mtls` is an **arbitrary** label (any key/value works), but it must be **identical** in
all four places or routing silently breaks:

| # | Location | File / action | Role of the label |
| --- | --- | --- | --- |
| 1 | mTLS IngressController `routeSelector.matchLabels` | `keycloak-ingresscontroller-mtls.yaml` | "I serve routes with this label." |
| 2 | The Route's `metadata.labels` | `keycloak-route.yaml` | "I want to be served by #1." |
| 3 | Keycloak CR `spec.ingress.labels` | `keycloak.yaml` | Propagates the label to operator-managed ingress objects. |
| 4 | Default IngressController `routeSelector` `NotIn` patch | Part 2, Step 3 | "I (default) refuse routes with this label." |

The pairing of **#1 (In)** and **#4 (NotIn)** is what gives the mTLS controller **exclusive**
ownership of the route. Without #4, *both* controllers would try to serve the hostname — a conflict.

---

## 7. The three TLS trust relationships

Three independent trust decisions must all line up:

1. **Client trusts HAProxy's server cert (TLS #1, server auth).**
   In testing with `curl -k` this is skipped; in production the server cert for `rhbk.corp.local`
   must be trusted by the client. This is the "normal HTTPS" direction.

2. **HAProxy trusts the client's cert (TLS #1, client auth / mTLS).**
   Established by the `keycloak-ingress-mtls-certs` ConfigMap (= `certs/ca.crt`). HAProxy only accepts
   client certs signed by this CA. This is the actual mutual-TLS trust anchor.

3. **HAProxy trusts Keycloak's backend cert (TLS #2, reencrypt).**
   Established by the route's `destinationCACertificate`, patched from `svc-tls-secret`. Because that
   secret is minted by OpenShift's service CA, HAProxy must be told to trust *that* CA for the
   backend hop — hence the `oc patch route ... destinationCACertificate` step.

If any of these three is wrong, you get a different symptom:
- #1 wrong → browser/`curl` TLS warning or refusal (client side).
- #2 wrong → client cert is ignored or the `x-ssl-client-der` header never appears.
- #3 wrong → `503`/backend TLS errors at the route; request never reaches Keycloak.

---

## 8. How Keycloak maps a certificate to a client

Reaching Keycloak with a cert header is only half the job — Keycloak must turn the cert into an
**authenticated client**. This happens in the Keycloak **client** configuration (README Part 4):

- Client type: **Client Credentials** (machine-to-machine), with the **service account enabled** so it
  can obtain tokens via `grant_type=client_credentials`.
- Credential type: **X509 Certificate** instead of a client secret.
- **Subject DN matching** with regex enabled:
  ```
  .*O=MyOrg,CN=[^,]+(,|$).*
  ```
  This matches the Subject of any cert minted by `generate-cert.sh` (all share `O=MyOrg`, with
  `CN=alice|bob|charlie`). Keycloak extracts the Subject DN from the cert it decoded out of the
  `x-ssl-client-der` header and checks it against this pattern.

So the **full chain of trust-to-authorization** is:

```
cert signed by ca.crt  →  HAProxy accepts (mTLS)  →  header injected
      →  Keycloak decodes cert  →  Subject DN regex matches client config  →  token issued
```

A certificate that is valid at the TLS layer (signed by the CA) but whose Subject DN does **not**
match any client's pattern will be *accepted by HAProxy* but *rejected by Keycloak* — the two
enforcement layers are independent.

---

## 9. The test certificates

`generate-cert.sh` builds a self-contained PKI for testing:

- **Root CA:** `ca.crt` / `ca.key` — `O=MyOrg, CN=MyRootCA`, 4096-bit RSA, 10-year validity. This is
  the CA loaded into the ingress controller's trust bundle.
- **Three client identities:** `alice`, `bob`, `charlie`, each with:
  - a 2048-bit key (`.key`),
  - a leaf cert (`.crt`) signed by the root, with `extendedKeyUsage = clientAuth` (required for a
    *client* certificate) and `basicConstraints = CA:FALSE`,
  - a browser-importable `.p12` bundle (password `changeit`) that packs the key, leaf, and CA chain.
- All leaf Subjects follow `C=US, ST=State, L=City, O=MyOrg, CN=<user>` — the shared `O=MyOrg` is what
  the Keycloak Subject-DN regex keys on.

The final `openssl verify -purpose sslclient` loop is a sanity check that each leaf is a valid
*client* certificate under the CA — the same validation HAProxy will perform at handshake time.

> `certs/` is git-ignored — these are throwaway test credentials, never commit real keys.

---

## 10. Failure modes & what breaks what

| Symptom | Likely cause | Where to look |
| --- | --- | --- |
| Browser is never prompted for a cert | Policy not `Optional`, or wrong CA in ConfigMap, or route not bound to mTLS controller | `keycloak-ingresscontroller-mtls.yaml`, ConfigMap, route label |
| Both controllers fight over the host / intermittent 503 | Missing `NotIn` patch on `default` controller | Part 2, Step 3 |
| Cert presented but Keycloak sees no cert | `proxy.headers` not set, wrong SPI header name, or `x509cert-lookup` provider not `haproxy` | `keycloak.yaml`, Part 3 options |
| `x-ssl-client-der` header absent in logs | mTLS not actually terminating at this controller; cert rejected by client CA | Enable HTTP access logging (README Troubleshooting) |
| Backend TLS / 503 after route applied | `destinationCACertificate` missing or wrong | Part 2, Step 5 patch |
| Duplicate SPI options after re-running patches | `add` to `/spec/additionalOptions/-` is **not idempotent** | Inspect `.spec.additionalOptions` |
| Valid cert, but 401 / invalid_client | Subject DN regex doesn't match the cert | Keycloak client → X509 credential config |

---

## 11. Glossary

- **mTLS (mutual TLS):** TLS where *both* sides present certificates — server authenticates to client
  *and* client authenticates to server.
- **`clientCertificatePolicy: Optional`:** HAProxy requests a client cert but completes the handshake
  even if none is given. (Alternatives: `Required`, `None`.)
- **`reencrypt`:** Route termination mode where the edge terminates the client's TLS and opens a new
  TLS connection to the backend. Keeps the internal hop encrypted.
- **`x509cert-lookup` SPI (`haproxy` mode):** Keycloak provider that reconstructs the client cert from
  proxy-injected `X-SSL-Client-*` headers instead of from a direct TLS handshake.
- **DER:** Binary encoding of an X.509 certificate (as opposed to PEM, the Base64 text form). The
  `x-ssl-client-der` header carries the cert in DER.
- **Subject DN:** The Distinguished Name identifying the certificate's subject (e.g.
  `O=MyOrg, CN=alice`). Keycloak matches this to decide which client a cert authenticates.
- **Service CA / serving cert:** OpenShift-internal CA that mints the `svc-tls-secret` cert used on
  the reencrypt hop (TLS #2).

---

*See [README.md](./README.md) for the step-by-step deployment instructions that put all of this into
practice.*
