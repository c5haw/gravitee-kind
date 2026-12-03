# gravitee-kind

Gravitee **API Management**, **Access Management** and **Alert Engine** on a
local [kind](https://kind.sigs.k8s.io/) cluster, behind an **Istio** ingress
gateway, deployed by **Argo CD** from this repo.

```
host :80 ──► kind worker ──► Istio ingress gateway (northsouth)
                                 ├── ping.localhost      ──► podinfo (ambient mesh)
                                 ├── gateway.localhost   ──► APIM gateway ──► /ping ──► podinfo
                                 ├── apim.localhost      ──► APIM console, portal, management API
                                 ├── am.localhost        ──► AM console, management API
                                 ├── auth.localhost      ──► AM gateway
                                 └── argocd.localhost    ──► Argo CD
```

`localhost` is the default domain. [Use your own](#your-own-domain) with
`make up DOMAIN=gravitee.test`.

| | Version |
|---|---|
| APIM (chart `graviteeio/apim`) | 4.14.2 |
| AM (chart `graviteeio/am`) | 4.14.0 |
| GKO (chart `graviteeio/gko`) | 4.14.0 |
| AE (chart `graviteeio/ae`) | 3.0.4, see [Alert Engine](#alert-engine) |
| Istio (ambient) | 1.30.0 |
| Argo CD | 3.4.4 |

## Prerequisites

- **Docker** with at least **6 CPUs and 12 GB of memory** allocated. Five JVMs
  (APIM ×2, AM ×2, AE) plus Istio, Argo CD and MongoDB do not fit in 8 GB.
- `kind`, `kubectl` and `curl`. `kustomize` and `helm` only for `make validate`.
  Versions are pinned in [`.tool-versions`](.tool-versions) (`asdf install`).
- **Host port 80** free (and 8443 for HTTPS).
- A **Gravitee licence** for Alert Engine and the enterprise features of APIM
  and AM. Everything else runs without one.

With the default domain, hostnames are all `*.localhost`. curl, Chrome,
Firefox and the macOS resolver send them to loopback with no set-up. On
Linux, `make up` adds them to `/etc/hosts` if your resolver does not (it asks
for sudo).

## Quick start

```bash
git clone https://github.com/c5haw/gravitee-kind.git && cd gravitee-kind
make up
```

`make up` runs steps 1, 2 and 4 below, `make dns`, and then the smoke tests in step 3. A
cold first run takes **20–30 minutes**, almost all of it pulling images. The
steps are listed separately so you can run them one at a time or debug one.

### 1. Create the kind cluster

```bash
make cluster
```

One control-plane node and one worker, named `gravitee` (context
`kind-gravitee`). The worker publishes the ingress gateway's NodePorts on the
host. See [`kind/cluster.yaml`](kind/cluster.yaml):

| Host port | NodePort | Purpose |
|---|---|---|
| 80 | 32700 | HTTP |
| 8443 | 32701 | HTTPS (self-signed lab CA) |
| 15021 | 32767 | Istio gateway status |

### 2. Bootstrap: Argo CD, then the platform

```bash
make argocd      # install Argo CD (the only thing applied by hand)
make bootstrap   # apply argocd/root.yaml; Argo CD takes over from here
```

`argocd/root.yaml` is an app-of-apps. It renders [`argocd/apps`](argocd/apps),
a Helm chart that declares every other Application in sync waves and hands
each one the domain. Each wave waits for the previous one to be Healthy:

| Wave | Application | What |
|---|---|---|
| 0 | `platform` | everything in [`platform/`](platform), below |
| 1 | `routes` | the north-south Gateway, its certificate and every hostname ([`routes/`](routes)) |
| 1 | `gravitee-data` | a MongoDB replica set and a Redis instance for Gravitee |
| 2 | `apim`, `am` | the Gravitee Helm charts |
| 3 | `gravitee-gko` | an API published through APIM by GKO |
| 4 | `ae` | Alert Engine |

The `platform` Application is one kustomization, ordered by its own sync waves:

| Layer | What |
|---|---|
| `namespaces` | operator namespaces (outside the mesh) and `ping` (in it) |
| `replicator` | kubernetes-replicator, which copies the CA secret between namespaces |
| `cert-manager`, `istio-csr` | a self-signed lab root CA. cert-manager issues every mesh workload certificate through istio-csr. |
| `cni`, `istio` | Istio **ambient** mode (istio-cni, istiod, ztunnel), with istiod's own CA off |
| `gko` | Gravitee Kubernetes Operator, cluster-scoped |
| `mongodb` | MongoDB Controllers for Kubernetes (`MongoDBCommunity` only) |
| `redis` | OT redis-operator |
| `strimzi` | Strimzi Kafka operator, watching every namespace (no Kafka cluster is created) |
| `gateway` | the Istio **north-south ingress gateway** deployment (its Gateway resource is in `routes`) |
| `ping` | podinfo, the smoke-test target |

Watch it:

```bash
kubectl -n argocd get applications -w
make wait        # blocks until Synced/Healthy, then runs the smoke tests
```

### 3. North-south traffic: the ping endpoint

```bash
curl http://ping.localhost/
```

The request goes host → kind port map → Istio ingress gateway → podinfo in
the `ping` namespace, which is enrolled in the ambient mesh.

The same backend is also published as an API through the APIM gateway. GKO
creates it from [`gravitee/gko/ping.api.yaml`](gravitee/gko/ping.api.yaml):

```bash
curl http://gateway.localhost/ping
```

`make ping` runs both.

### 4. APIM, AM and AE through Argo CD, behind the Istio gateway

Nothing to run: the `apim`, `am` and `ae` Applications install the Gravitee
charts from `helm.gravitee.io` with values from
[`gravitee/values/`](gravitee/values). Values that carry a hostname are set
from the domain in [`argocd/apps/templates`](argocd/apps/templates); the
routes are in [`routes/`](routes). All three share the `gravitee`
namespace, one MongoDB (a database each) and, for APIM rate limiting, Redis.

| | URL | Login |
|---|---|---|
| Argo CD | http://argocd.localhost/ | `admin` / `make argocd-password` |
| APIM console | http://apim.localhost/console/ | `admin` / `admin` |
| APIM developer portal | http://apim.localhost/portal-ui/ | |
| APIM management API | http://apim.localhost/management | |
| APIM gateway | http://gateway.localhost/ | |
| AM console | http://am.localhost/ | `admin` / `adminadmin` |
| AM management API | http://am.localhost/management | |
| AM gateway | http://auth.localhost/ | |

HTTPS works on port 8443 (`https://apim.localhost:8443/console/`) with a
certificate from the lab CA for `<domain>` and `*.<domain>`. To trust it:

```bash
kubectl -n istio-system get secret lab-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > lab-ca.crt
```

## Your own domain

```bash
make up DOMAIN=gravitee.test
```

Every hostname moves to `<name>.gravitee.test`: the Istio routes, the
gateway certificate, and the URLs that APIM and AM put in links, redirects
and the OIDC issuer. Use your own domain when `.localhost` gets in the way:
browsers treat it as a special case, and an OAuth client or a cookie that
works there can fail on a real hostname.

`make bootstrap` passes the domain to Argo CD and writes it to `.domain`, so
later targets (`make urls`, `make ping`, `make dns`) use it without being
told again. To switch, run `make bootstrap DOMAIN=...`. Argo CD re-renders
every hostname in place. To go back, run `make bootstrap DOMAIN=localhost`.

`make up` then runs `make dns`, which needs sudo:

| | What `make dns` does |
|---|---|
| macOS | Installs **dnsmasq** with Homebrew. It answers `<domain>` and everything under it with 127.0.0.1, and `/etc/resolver/<domain>` sends only that domain's lookups to it. dnsmasq listens on 127.0.0.1 only and answers IPv4 only, because kind publishes the gateway on IPv4. |
| Linux | Adds a marked block of the cluster's hostnames to `/etc/hosts`. |

`make dns-status` shows what is configured and what resolves. `make
dns-unset` removes it again. `make down` leaves DNS alone, so run
`make dns-unset` yourself when you are finished with the domain.

Pick a name under **`.test`**: it is reserved for exactly this and never
exists on the internet. Avoid these:
- `.local`, which macOS hands to Bonjour first; `make` refuses it.
- A real domain, which you would hijack on your own machine.

## Alert Engine

There is **no Alert Engine 4.14**. AE is versioned separately from APIM and
AM, and 3.0.4 is its newest release. APIM and AM 4.14 connect to it.

AE is **enterprise-only** and does not start without a licence that includes
`alert-engine`. Install the licence once the cluster exists, before or after
`make bootstrap`:

```bash
make license LICENSE_FILE=/path/to/license.key
```

This creates the Secret `gravitee-license` in `gravitee` and restarts any
Gravitee pods already running. APIM, AM and AE all mount it as an **optional**
volume, so they start without it: APIM and AM as Community Edition, and AE
crash-looping until the licence arrives. `ae` is the last sync wave, so a
missing licence holds up nothing else.

**Never commit a licence to this repo.** It is public. `.gitignore` excludes
`*.key`, but the safe habit is to keep the file outside the clone entirely.

## Credentials in this repo

Everything here is **local-only**: the MongoDB password in
[`gravitee/data/mongodb.yaml`](gravitee/data/mongodb.yaml) and the Gravitee
default logins are in plain text on purpose, because they guard a cluster
that is only reachable from your own machine. Do not copy them anywhere else.

Argo CD needs no credentials at all. The repo is public, so it reads it
anonymously, and it deploys to its own cluster (`kubernetes.default.svc`).

## Working on it

```bash
make validate    # render every kustomization and chart locally
make status      # Applications and Gravitee pods
make urls        # the table above
make dns-status  # what resolves, for a custom domain
make down        # delete the cluster
```

Argo CD deploys **what is on `main` on GitHub**, not your working copy. To
experiment, fork it and point Argo CD at the fork:

```bash
make fork REPO=https://github.com/<you>/gravitee-kind.git
git commit -am "Point Argo CD at my fork" && git push
```

## Troubleshooting

**Every mesh hop fails after the laptop slept for a long time.** ztunnel does
not recover from a workload certificate that expired while the machine was
off, and the errors never mention a certificate. Certificates are issued for
up to 30 days (see [`platform/istio-csr`](platform/istio-csr)) to make this
rare. Restart ztunnel:

```bash
kubectl -n ztunnel rollout restart daemonset/ztunnel
```

**An operator logs "if kind is a CRD, it should be installed before calling
Start".** This means a CRD was rejected, not that resources are out of order.
The big MongoDB and Redis CRDs exceed the 256 KB annotation limit of
client-side apply, so they are applied server-side (see the patches in
[`platform/mongodb`](platform/mongodb) and [`platform/redis`](platform/redis)).

**An Application keeps failing with a manifest error after you fixed it.**
Argo CD caches manifest-generation errors. Hard refresh:

```bash
kubectl -n argocd annotate application <name> argocd.argoproj.io/refresh=hard --overwrite
```

**`kubectl get gateway` finds nothing.** The Gateway API CRDs are installed,
so the short name resolves to the wrong kind. Use
`kubectl -n northsouth get gateways.networking.istio.io`.

**GKO resources sit unreconciled with no error.** GKO must be cluster-scoped
(`manager.scope.cluster: true` in [`platform/gko/values.yaml`](platform/gko/values.yaml)).
Otherwise it watches only its own namespace and ignores the custom resources
everywhere else.

**`dig` says the custom domain does not exist, but `make dns-status` says ok.**
`dig` asks a nameserver directly and ignores `/etc/resolver`. Test with
`curl` or `dscacheutil -q host -a name ping.<domain>` instead.

**The browser cannot reach a custom domain that curl reaches.** Browsers
upgrade some names to `https://` on port 443, which nothing listens on. The
gateway serves HTTPS on **8443**. Type `http://` explicitly, or use
`https://<host>:8443/`.

**Pods Pending, or JVMs OOMKilled.** Docker is short of memory. See
[Prerequisites](#prerequisites).

## Licence

[Apache 2.0](LICENSE).
