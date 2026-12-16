# Keycloak mTLS Client Authentication on OpenShift

> Authenticate Keycloak clients with X.509 certificates while letting the **OpenShift Ingress (HAProxy) terminate mTLS as `Optional`** — so the same hostname serves both regular users and certificate-based clients.

[![Red Hat build of Keycloak](https://img.shields.io/badge/Red%20Hat%20build%20of%20Keycloak-26.6-EE0000?logo=keycloak&logoColor=white)](https://docs.redhat.com/en/documentation/red_hat_build_of_keycloak)
[![OpenShift](https://img.shields.io/badge/OpenShift-4.x-EE0000?logo=redhatopenshift&logoColor=white)](https://docs.openshift.com/)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-15-336791?logo=postgresql&logoColor=white)](https://www.postgresql.org/)
[![mTLS](https://img.shields.io/badge/mTLS-Optional-1f6feb)](#)

---

## 📖 Overview

This repository demonstrates how to configure the **Red Hat build of Keycloak (RHBK)** for client authentication using **mutual TLS (mTLS)**, with the **OpenShift Ingress Controller performing the mTLS termination** rather than Keycloak itself.

The OpenShift Ingress Controller is configured with a `clientCertificatePolicy` of **`Optional`**. This is the key design decision: a client certificate is *requested but not required*, so the same route can serve:

- **Standard browser/user traffic** (no client certificate), and
- **Machine-to-machine clients** that present an X.509 certificate for authentication.

When a certificate is presented, HAProxy forwards it to Keycloak through the `X-SSL-Client-*` headers. Keycloak's `x509cert-lookup` SPI (configured in `haproxy` mode) reads those headers and maps the certificate to a client via its Subject DN.

### Architecture / Request flow

```mermaid
flowchart LR
    App["Client / App<br/>(optional X.509 cert)"]
    Route["OpenShift Route<br/>label: routing=rhbk-mtls"]
    Ingress["mTLS IngressController<br/>(HAProxy — terminates mTLS, Optional)"]
    Svc["Keycloak Service<br/>(reencrypt, internal TLS)"]
    Pod["Keycloak Pods<br/>(reads X-SSL-Client-* headers)"]

    App -->|HTTPS + client cert| Route
    Route --> Ingress
    Ingress -->|reencrypt| Svc
    Svc --> Pod
```

**In words:** `App → RHBK Route → mTLS IngressController (HAProxy terminates mTLS) → reencrypt → Keycloak Service → Keycloak pods`.

> 📘 **Want the how & why rather than the how-to?** See [`Documentation.md`](./Documentation.md) for a
> technical deep dive into the mTLS flow — the two TLS segments, the certificate's journey from TLS
> handshake to HTTP header, the trust relationships, and the failure modes.

---

## 📑 Table of Contents

- [Overview](#-overview)
- [Repository Layout](#-repository-layout)
- [Prerequisites](#️-prerequisites)
- [Part 1 — Deploy Keycloak (reencrypt baseline)](#-part-1--deploy-keycloak-reencrypt-baseline)
- [Part 2 — mTLS Configuration on OpenShift](#-part-2--mtls-configuration-on-openshift)
- [Part 3 — mTLS Configuration on Keycloak](#-part-3--mtls-configuration-on-keycloak)
- [Part 4 — Testing](#-part-4--testing)
- [Troubleshooting](#-troubleshooting)
- [Technical Deep Dive](#-technical-deep-dive)
- [References](#-references)

---

## 📂 Repository Layout

| File | Purpose |
| --- | --- |
| `operator.yaml` | Creates the `rhbk` namespace, `OperatorGroup`, and the RHBK operator `Subscription` (channel `stable-v26.6`, manual install approval). |
| `postgresql.yaml` | PostgreSQL 15 `StatefulSet`, its `ClusterIP` + headless `Service`, and the `keycloak-db-secret` credentials. Uses `emptyDir` (non-persistent). |
| `keycloak.yaml` | The `Keycloak` CR (`keycloak-instance`): DB wiring, service-serving cert (`svc-tls-secret`), operator-managed reencrypt ingress, and an empty `additionalOptions` list ready for mTLS patches. |
| `keycloak-ingresscontroller-mtls.yaml` | A dedicated `IngressController` that terminates mTLS as `Optional` and only serves routes labeled `routing: rhbk-mtls`. |
| `keycloak-route.yaml` | The custom reencrypt `Route` bound to the mTLS ingress controller (replaces the operator-generated route). |
| `generate-cert.sh` | Generates a self-signed CA plus three client certificates (`alice`, `bob`, `charlie`) for testing. |

---

## 🛠️ Prerequisites

- An **OpenShift cluster** with `cluster-admin` access (the RHBK operator is installed as part of the steps below).
- The **`oc` CLI** authenticated to your cluster.
- **`jq`** installed locally (used when patching the route with the destination CA certificate).
- **Valid certificates.** For testing you can generate a self-signed CA and client certificates with the provided script:
  ```bash
  ./generate-cert.sh
  ```
  This creates a `certs/` directory containing the CA (`ca.crt`/`ca.key`) and three client identities — `alice`, `bob`, `charlie` — each with a `.key`, `.crt`, and browser-importable `.p12` (password: `changeit`). All client certs share the Subject `O=MyOrg, CN=<user>`.

> **Note:** Before applying the manifests, update the hostname/domain placeholders (`rhbk.corp.local` / `corp.local`) in `keycloak.yaml`, `keycloak-route.yaml`, and `keycloak-ingresscontroller-mtls.yaml` to match your environment.

---

## 🚀 Part 1 — Deploy Keycloak (reencrypt baseline)

This part gets a working Keycloak instance running behind the **operator-managed reencrypt route**, before any mTLS is introduced.

### Step 1 — Install the RHBK operator

Creates the `rhbk` namespace, the `OperatorGroup`, and the operator `Subscription`.

```bash
oc apply -f operator.yaml
```

### Step 2 — Approve the install plan

The subscription uses **manual install approval**, so the operator will not install until you approve its install plan.

```bash
oc get installplan -n rhbk
oc patch installplan/<install-plan-name> -n rhbk --type merge --patch '{"spec":{"approved":true}}'
```

> **Note:** The install plan can take a few minutes to appear while OLM downloads images and resolves dependencies. When finished, the Red Hat build of Keycloak is installed in the `rhbk` namespace.

### Step 3 — Provision the database

Deploys the PostgreSQL `StatefulSet`, its `Service`s, and the `keycloak-db-secret` credentials secret.

```bash
oc apply -f postgresql.yaml -n rhbk
```

> **Note:** The PostgreSQL configuration uses `emptyDir` for storage. This is fine for development but **data is lost if the database pod is deleted**.
>
> **Note:** If your cluster does not have the `postgresql:15-el9` image in the internal registry, find a valid tag with `oc get imagestreamtags -n openshift | grep postgresql` and update the image in `postgresql.yaml`.

### Step 4 — Apply the Keycloak CR

Deploys the `keycloak-instance` Keycloak CR. At this stage it uses the **operator-generated reencrypt route** (`spec.ingress.enabled: true`).

```bash
oc apply -n rhbk -f keycloak.yaml
```

> **Note:** Make sure the `spec.hostname.hostname` value matches the hostname you intend to use.

### Step 5 — Log in to the Keycloak console

Retrieve the route URL and the auto-generated initial admin credentials.

```bash
echo "Keycloak Console: https://$(oc get keycloak keycloak-instance -n rhbk -o jsonpath='{.spec.hostname.hostname}')"
echo "Username: $(oc get secret keycloak-instance-initial-admin -o jsonpath='{.data.username}' -n rhbk | base64 --decode && echo)"
echo "Password: $(oc get secret keycloak-instance-initial-admin -o jsonpath='{.data.password}' -n rhbk | base64 --decode && echo)"
```

> **Note:** This route is the one generated by the operator. It is replaced by the custom route under the mTLS ingress controller in [Part 2](#-part-2--mtls-configuration-on-openshift).

---

## 🔐 Part 2 — mTLS Configuration on OpenShift

This part moves Keycloak behind a **dedicated ingress controller that terminates mTLS as `Optional`**.

### Step 1 — Create the client CA ConfigMap

The ingress controller uses this CA both to **request** a client certificate from the caller and to **validate** the one presented.

```bash
oc create configmap keycloak-ingress-mtls-certs --from-file=ca-bundle.pem=certs/ca.crt -n openshift-config
```

### Step 2 — Create the mTLS ingress controller

Deploys an `IngressController` with `clientCertificatePolicy: Optional` that only serves routes labeled `routing: rhbk-mtls`.

```bash
oc apply -n openshift-ingress-operator -f keycloak-ingresscontroller-mtls.yaml
```

> **Note:** `routing: rhbk-mtls` is just an arbitrary label — the key and value carry no special meaning to OpenShift. You can use any valid label (e.g. `ingress: mtls`, `auth: x509`); what matters is that the **same** key/value is used consistently in all four places that reference it: the mTLS `IngressController`'s `routeSelector` (this step), the `Route` (`keycloak-route.yaml`), the Keycloak CR's ingress labels (`keycloak.yaml`), and the default ingress controller's `NotIn` patch (next step).

### Step 3 — Exclude mTLS routes from the default ingress controller

Patch the **default** ingress controller to ignore any route carrying the mTLS label, so those routes are served exclusively by the controller from Step 2.

```bash
oc patch ingresscontroller/default -n openshift-ingress-operator --type=merge -p '{
  "spec": {
    "routeSelector": {
      "matchExpressions": [
        {"key": "routing", "operator": "NotIn", "values": ["rhbk-mtls"]}
      ]
    }
  }
}'
```

> **Note:** The mTLS ingress controller (Step 2) matches routes labeled `routing: rhbk-mtls`, and the Keycloak CR carries the same label on its ingress configuration.

### Step 4 — Disable the operator-managed ingress

Remove the operator's default ingress so it stops managing a route, freeing the hostname for the custom route.

```bash
oc patch keycloak/keycloak-instance -n rhbk --type=json -p '[
  {"op": "replace", "path": "/spec/ingress", "value": {"enabled": false}}
]'
```

### Step 5 — Create the custom mTLS route

Apply the custom route and patch it with the Keycloak service's serving certificate as the **destination CA**, so the reencrypt hop can trust the backend.

```bash
oc apply -n rhbk -f keycloak-route.yaml
oc patch route keycloak-route -n rhbk --type=merge -p "$(jq -n --arg ca "$(oc get secret svc-tls-secret -n rhbk -o jsonpath='{.data.tls\.crt}' | base64 -d)" '{spec: {tls: {destinationCACertificate: $ca}}}')"
```

### Step 6 — Test the connection

Open the Keycloak URL in a browser. You should be **prompted to select a client certificate** (because the policy is `Optional`, you can also continue without one).

---

## 🧩 Part 3 — mTLS Configuration on Keycloak

Configure Keycloak so it reads the `X-SSL-Client` headers that HAProxy injects, and maps the presented certificate to a client.

### Step 1 — Enable the HAProxy X.509 cert lookup

These options tell Keycloak to use the `haproxy` X.509 lookup provider, read the DER-encoded client cert from the `x-ssl-client-der` header, and expect a chain length of 1.

```bash
oc patch keycloak/keycloak-instance -n rhbk --type=json -p '[
  {"op": "add", "path": "/spec/additionalOptions/-", "value": {"name": "spi-x509cert-lookup--provider", "value": "haproxy"}},
  {"op": "add", "path": "/spec/additionalOptions/-", "value": {"name": "spi-x509cert-lookup--haproxy--ssl-client-cert", "value": "x-ssl-client-der"}},
  {"op": "add", "path": "/spec/additionalOptions/-", "value": {"name": "spi-x509cert-lookup--haproxy--certificate-chain-length", "value": "1"}}
]'
```

> **Note:** These are `add` operations against `/spec/additionalOptions/-`, which is why the CR ships with `additionalOptions: []` already present. A `--type=merge` patch would overwrite the whole list.
>
> **Warning:** This patch is **not idempotent** — `add` to `/spec/additionalOptions/-` *appends*, so re-running it adds duplicate `spi-x509cert-lookup--*` entries. Apply it only once. Check the current contents with:
> ```bash
> oc get keycloak keycloak-instance -n rhbk -o jsonpath='{.spec.additionalOptions}'
> ```

---

## ✅ Part 4 — Testing

### Step 1 — Create a client

In the Keycloak admin console, create a client of type **Client Credentials**.

### Step 2 — Configure X.509 authentication

Change the client's credentials to **X509 Certificate** and:

- Enable **Allow regex pattern comparison**.
- Set the **Subject DN** to `.*O=MyOrg,CN=[^,]+(,|$).*` — when using `generate-cert.sh`, this pattern matches any of the generated client certs (`alice`, `bob`, `charlie`).

### Step 3 — Enable the service account

Enable the service account for the client so it can obtain tokens via `client_credentials`.

### Step 4 — Request a token with a certificate

Obtain a token by presenting a client certificate:

```bash
curl -vk -X POST "https://<your host>/realms/<realm>/protocol/openid-connect/token" \
  --cert <your cert>.crt \
  --key <your cert>.key \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "grant_type=client_credentials" \
  -d "client_id=<your client id>"
```

---

## 🔎 Troubleshooting

### Inspect the headers sent by HAProxy

Enable HTTP access logging to confirm what headers (including `X-SSL-Client-*`) actually reach Keycloak.

Use a JSON patch with `add` operations so the logging options are **appended** to `additionalOptions`. A `--type=merge` patch would replace the whole list and wipe the mTLS `spi-x509cert-lookup--*` options configured in [Part 3](#-part-3--mtls-configuration-on-keycloak).

> **Warning:** Like the Part 3 patch, this is **not idempotent** — re-running it appends duplicate `http-access-log-*` / `log-level` entries. Apply it only once, and check the current contents with:
> ```bash
> oc get keycloak keycloak-instance -n rhbk -o jsonpath='{.spec.additionalOptions}'
> ```

```bash
oc patch keycloak keycloak-instance -n rhbk --type=json -p '[
  {"op": "add", "path": "/spec/additionalOptions/-", "value": {"name": "http-access-log-enabled", "value": "true"}},
  {"op": "add", "path": "/spec/additionalOptions/-", "value": {"name": "http-access-log-pattern", "value": "\"%r\\n%{ALL_REQUEST_HEADERS}\""}},
  {"op": "add", "path": "/spec/additionalOptions/-", "value": {"name": "log-level", "value": "INFO,org.keycloak.authentication.authenticators.client:debug"}}
]'
```

---

## 🧠 Technical Deep Dive

For a conceptual walkthrough of **how the mTLS flow actually works** — rather than the step-by-step
deployment above — see [**`Documentation.md`**](./Documentation.md). It covers:

- Why mTLS is terminated at HAProxy (not Keycloak) and why the policy is `Optional`.
- The two TLS segments created by `reencrypt`, and the three trust relationships that must line up.
- The certificate's journey from TLS handshake → `x-ssl-client-der` header → Keycloak client match.
- Why the `routing: rhbk-mtls` label must appear in four places.
- A failure-mode table mapping symptoms to root causes.

---

## 📚 References

Official Red Hat documentation relevant to this setup:

| Topic | Relevant section | Documentation |
| --- | --- | --- |
| Enabling client certificate lookup via a reverse proxy (the `spi-x509cert-lookup--*` options in [Part 3](#-part-3--mtls-configuration-on-keycloak)) | RHBK Server Configuration Guide | [Enabling client certificate lookup](https://docs.redhat.com/en/documentation/red_hat_build_of_keycloak/26.6/html-single/server_configuration_guide/index#reverseproxy-enabling-client-certificate-lookup) |
| Deploying and managing Keycloak with the operator (the `Keycloak` CR and patches used throughout) | RHBK Operator Guide | [Operator Guide](https://docs.redhat.com/en/documentation/red_hat_build_of_keycloak/26.6/html-single/operator_guide/index) |
| X.509 client credentials and client authentication (the client config in [Part 4](#-part-4--testing)) | RHBK Server Administration Guide | [Client credentials](https://docs.redhat.com/en/documentation/red_hat_build_of_keycloak/26.6/html-single/server_administration_guide/index#client-credentials) |
| Terminating mutual TLS at the Ingress Controller (the mTLS config in [Part 2](#-part-2--mtls-configuration-on-openshift)) | OpenShift Container Platform Networking | [Mutual TLS authentication](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/networking-nw_mutual_tls_auth) |
