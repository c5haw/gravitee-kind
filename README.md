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
                                 ├── argocd.localhost    ──► Argo CD
                                 └── mesh.localhost      ──► Kiali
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
| Kiali (chart `kiali/kiali-server`) | 2.35.0 |
| Prometheus (chart `prometheus-community/prometheus`) | 29.47.2 |
| Argo CD | 3.4.4 |

## Prerequisites

- **Docker** with at least **6 CPUs and 12 GB of memory** allocated. Five JVMs
  (APIM ×2, AM ×2, AE) plus Istio, Argo CD and MongoDB do not fit in 8 GB.
- `kind`, `kubectl` and `curl`. `kustomize` and `helm` only for `make validate`.
  Versions are pinned in [`.tool-versions`](.tool-versions) (`asdf install`).
- **Host port 80** free (and 8443 for HTTPS).
- For a [custom domain](#your-own-domain) on macOS: **Homebrew** and
  **sudo** (once, for `/etc/resolver`).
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

`make up` runs steps 1, 2 and 4 below, then `make dns`, then the smoke tests
in step 3. The steps are listed separately so you can run them one at a time
or debug one.

Measured on a Mac with Docker at 6 CPUs and 12 GB:

| | Time to every smoke test passing |
|---|---|
| `make up`, images already in the [registry caches](#faster-restarts) | **about 5½ minutes** |
| `make start` after `make stop` | **about 1½ minutes** |
| `make up`, first ever | the above, plus downloading about 4 GB of images |

With less than 6 CPUs or 12 GB, the Gravitee JVMs compete for the CPU and
it takes several times longer.

With a [custom domain](#your-own-domain), `make dns` asks for your sudo
password a minute or two in, right after `make bootstrap`. Stay at the
terminal until it has.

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
| 2 | `apim`, `am` | the APIM and AM control planes |
| 3 | `apim-gateway`, `am-gateway` | the APIM and AM gateways |
| 3 | `gravitee-apis` | APIs that GKO publishes into APIM ([`gravitee/apis/`](gravitee/apis)) |
| 4 | `ae` | Alert Engine, only when a licence is installed |

Each Gravitee component runs in its own namespace, all of them in the
ambient mesh:

| Namespace | What runs there |
|---|---|
| `apim` | APIM control plane: management API, console, portal |
| `apim-gateway` | APIM gateway |
| `am` | AM control plane: management API, console |
| `am-gateway` | AM gateway |
| `gravitee` | shared services: MongoDB, Redis, Alert Engine |

The APIM and AM charts are each deployed twice from the same values: once
with the gateway off (`apim`, `am`) and once with only the gateway
(`apim-gateway`, `am-gateway`).

The repo splits every component the same way. **Operators and their CRDs**
are in `platform/`. **What they run** is in its own Application, one wave or
more later:

| Operator (`platform/`) | What it runs |
|---|---|
| `gko` | `gravitee-apis`: the APIs it publishes into APIM |
| `mongodb` | `gravitee-data`: the `mongodb` replica set |
| `redis` | `gravitee-data`: the `redis` instance |
| `strimzi` | nothing yet; it is there for a Kafka cluster |
| `cert-manager` | `routes`: the gateway certificate |

Nothing is installed twice. The custom resources need their CRDs, which only
exist once `platform` is Healthy.

**Every Gravitee component runs in the ambient mesh.** `platform` creates
the namespaces above with `istio.io/dataplane-mode: ambient` in its first
sync wave, before istio-cni and ztunnel are installed. Every Gravitee
workload starts in wave 1 or later, after `platform` is Healthy. The Gravitee
Applications do not create their namespaces themselves: if they did, the
namespaces would be created without the label and nothing in them would join
the mesh.

The `platform` Application is one kustomization, ordered by its own sync waves:

| Layer | What |
|---|---|
| `namespaces` | every namespace, first. The Gravitee namespaces, `ping` and `gko` are in the ambient mesh; the other operator namespaces are not. |
| `replicator` | kubernetes-replicator, which copies the CA secret between namespaces |
| `cert-manager`, `istio-csr` | a self-signed lab root CA. cert-manager issues every mesh workload certificate through istio-csr. |
| `cni`, `istio` | Istio **ambient** mode (istio-cni, istiod, ztunnel), with istiod's own CA off |
| `gko` | Gravitee Kubernetes Operator, cluster-scoped, in the mesh (it calls the APIM management API) |
| `zero-trust` | STRICT mTLS, deny-by-default and gateway egress rules for every meshed namespace, see [Zero trust](#zero-trust) |
| `mongodb` | MongoDB Controllers for Kubernetes (`MongoDBCommunity` only) |
| `redis` | OT redis-operator |
| `strimzi` | Strimzi Kafka operator, watching every namespace (no Kafka cluster is created) |
| `gateway` | the Istio **north-south ingress gateway** deployment (its Gateway resource is in `routes`) |
| `ping` | podinfo, the smoke-test target |
| `monitoring` | Prometheus and Kiali, in the mesh |

Watch it:

```bash
kubectl -n argocd get applications -w
make wait        # blocks until Synced/Healthy, then runs the smoke tests
```

### 3. North-south traffic: the ping endpoint

The examples from here on use the default domain. With a custom one, replace
`localhost` with it; `make urls` prints the URLs for yours.

```bash
curl http://ping.localhost/
```

The request goes host → kind port map → Istio ingress gateway → podinfo in
the `ping` namespace, which is enrolled in the ambient mesh.

The same backend is also published as an API through the APIM gateway. GKO
creates it from [`gravitee/apis/ping.api.yaml`](gravitee/apis/ping.api.yaml):

```bash
curl http://gateway.localhost/ping
```

`make ping` runs both.

### 4. APIM, AM and AE through Argo CD, behind the Istio gateway

Nothing to run: the `apim`, `am` and `ae` Applications install the Gravitee
charts from `helm.gravitee.io` with values from
[`gravitee/values/`](gravitee/values). Values that carry a hostname are set
from the domain in [`argocd/apps/templates`](argocd/apps/templates); the
routes are in [`routes/`](routes). APIM and AM share one MongoDB, with a
database each, in the `gravitee` namespace; APIM's gateway also uses Redis
there for rate limiting.

| | URL | Login |
|---|---|---|
| Argo CD | http://argocd.localhost/ | `admin` / `make argocd-password` |
| APIM console | http://apim.localhost/console/ | `admin` / `admin` |
| APIM developer portal (new) | http://apim.localhost/portal-ui/ | |
| APIM developer portal (classic) | http://apim.localhost/portal-ui/classic/ | |
| APIM management API | http://apim.localhost/management | |
| APIM gateway | http://gateway.localhost/ | |
| AM console | http://am.localhost/ | `admin` / `adminadmin` |
| AM management API | http://am.localhost/management | |
| AM gateway | http://auth.localhost/ | |
| Kiali | http://mesh.localhost/ | no login, read-only |

APIM serves the **new developer portal** (Portal Next) by default, with
the classic portal alongside at `/portal-ui/classic/`. AM 4.14 has a single
console, so it has no new UI to switch on.

HTTPS works on port 8443 (`https://apim.localhost:8443/console/`) with a
certificate from the lab CA for `<domain>` and `*.<domain>`. To trust it:

```bash
kubectl -n istio-system get secret lab-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > lab-ca.crt
```

## Kiali

http://mesh.localhost/ shows the mesh: every namespace, workload and
connection, with the policies in force. Kiali reads its traffic data from
Prometheus, which scrapes ztunnel.

- **Read-only, no login.** It is reachable only from this machine, like the
  other consoles.
- **Mostly L4.** Between workloads it sees connections and bytes. Request
  rates and status codes appear only where Envoy is in the path: on traffic
  from the north-south gateway. Inside the mesh those need a waypoint proxy.
- **4xx on the gateways is not counted as ill health.** For `apim-gateway`,
  `am-gateway` and the north-south ingress gateway, only 5xx counts: a 404 (no such API) or 401 (no
  credentials) is the client's error. Elsewhere Kiali's defaults apply.
- **`gravitee` shows "Not Ready".** That is the MongoDB operator's arbiter
  StatefulSet, `mongodb-arb`, which is deliberately scaled to 0. Kiali
  treats 0 of 0 as not ready.

## Zero trust

Every meshed namespace is locked down by Istio, enforced by ztunnel on every
connection ([`platform/zero-trust`](platform/zero-trust)):

- **STRICT mTLS.** A caller without a mesh identity is refused, even from
  inside the cluster.
- **Deny by default.** An empty AuthorizationPolicy per namespace allows
  nothing. Each real call path is then allowed by the caller's namespace
  (each Gravitee component has its own) and the destination port:

| To | From | Port |
|---|---|---|
| `apim`: console, portal, management API | north-south gateway | 8080, 8083 |
| `apim`: management API | `gko` | 8083 |
| `apim-gateway` | north-south gateway | 8082 |
| `am`: console, management API | north-south gateway | 8080, 8093 |
| `am-gateway` | north-south gateway | 8092 |
| `gravitee`: MongoDB | `apim`, `apim-gateway`, `am`, `am-gateway`, MongoDB itself | 27017 |
| `gravitee`: Redis | `apim-gateway` | 6379 |
| `gravitee`: Alert Engine (with a licence; the rule ships with AE) | `apim`, `apim-gateway`, `am`, `am-gateway` | 8072 |
| `ping`: podinfo | north-south gateway, `apim-gateway` | 9898 |
| `monitoring`: Kiali | north-south gateway | 20001 |
| `monitoring`: Prometheus, kube-state-metrics | `monitoring` | 9090, 8080, 8081 |
| Metrics endpoints: podinfo, Redis exporter | `monitoring` | 9797, 9121 |

The internal 180xx ports are not reachable from anything.

### The gateways cannot move laterally

The gateways run configuration that users write: API endpoints in APIM, HTTP
callouts and identity providers in AM. Whatever that configuration points
at, a gateway must not be able to reach into the cluster. It can reach the
public internet.

- **Each component has its own MongoDB user**, limited to its own database.
  The APIM gateway's user can read and write the APIM database and nothing
  else: no admin rights, and nothing of AM's. Redis, which the APIM gateway
  needs for rate limiting, has a password. An API aimed at either still has
  to authenticate.
- **Egress NetworkPolicies** on `apim-gateway` and `am-gateway` limit
  outbound traffic, to any destination in or out of the mesh. Each gateway
  may reach:
  - cluster DNS;
  - its own few in-cluster dependencies;
  - public IPs only. Every private, carrier-grade NAT, link-local (cloud
    metadata) and loopback range is excluded, which covers pods, services,
    the nodes and the Kubernetes API.

| Gateway | In-cluster destinations it may reach |
|---|---|
| APIM | MongoDB (its configuration), Redis, Alert Engine, podinfo |
| AM | MongoDB (its own user and token store; it cannot run without it), Alert Engine |

- **No loopback.** An endpoint of `http://localhost:<port>` never leaves the
  pod, so neither ztunnel nor NetworkPolicy sees it. Each gateway pod has a
  `block-loopback` init container, which installs nftables rules in the
  pod's network namespace. Over loopback, on IPv4 and IPv6, they refuse
  every connection, except:
  - ztunnel's own connections into the app;
  - Istio's redirects to ztunnel (15001) and its DNS proxy (15053);
  - the gateway's own public port, which its health check calls;
  - the APIM debug server (8482).

  The internal management APIs (18082, 18092) are unreachable from inside
  the gateway.

podinfo is there because it is the lab's published `/ping` API. Delete that
rule in [`egress.yaml`](platform/zero-trust/egress.yaml) to allow internet
backends only.

Two limits:

- **The rules are L4, not L7.** They check identity and port, not paths or
  methods; that would need a waypoint proxy per namespace.
- **Both gateways can still reach MongoDB**, because on Community Edition
  they read their configuration from it. A TCP-proxy API aimed at MongoDB
  meets authentication, and a user limited to that product's database.
  With an enterprise licence, the APIM gateway could instead read from the
  management API's bridge and lose MongoDB access entirely. Without one,
  the bridge plugin refuses to activate.

A denied connection shows up in ztunnel's log:

```bash
kubectl -n ztunnel logs ds/ztunnel | grep 'policy rejection'
```

## Your own domain

```bash
make up DOMAIN=gravitee.test
```

Every hostname moves to `<name>.gravitee.test`: the Istio routes, the
gateway certificate, and the URLs that APIM and AM put in links, redirects
and the OIDC issuer. Browsers and some clients treat `.localhost` as a
special case, so a cookie, redirect or OAuth flow can behave differently
there than on an ordinary hostname. A custom domain removes that difference.

`make bootstrap` passes the domain to Argo CD and writes it to `.domain`.
Later targets (`make wait`, `make urls`, `make ping` and the `dns` targets)
read it from there, so you give `DOMAIN=` once. Only a `DOMAIN=` typed on
the `make` command line counts; a `DOMAIN` variable in your shell is ignored.

`make up` then runs `make dns`, which needs sudo:

| | What `make dns` does |
|---|---|
| macOS | Installs **dnsmasq** with Homebrew if it is missing, and runs it **as you**, from a launchd agent, on **127.0.0.1:53535** with its own config (`~/.config/gravitee-kind/dns`). It answers `<domain>` and everything under it with 127.0.0.1, IPv4 only, because kind publishes the gateway on IPv4. It forwards nothing anywhere. `/etc/resolver/<domain>` (the only file written with sudo) sends that domain's lookups, and nothing else, to it. Homebrew never runs as root, and Homebrew's own `dnsmasq.conf` and service are left alone. For `localhost` it does nothing, because macOS already resolves it. |
| Linux | Adds a marked block of the cluster's hostnames to `/etc/hosts`, unless they already resolve. |

Running `make dns` again rewrites the same files, so it is safe to repeat.
It also cleans up after the first version of this script, which ran dnsmasq
on port 53 with `sudo brew services`: it removes that version's blocks from
Homebrew's `dnsmasq.conf`, stops that daemon, and gives back to you any
dnsmasq files in the Homebrew prefix that it left owned by root.

| To | Run |
|---|---|
| Check DNS | `make dns-status` |
| Remove it | `make dns-unset`. `make down` leaves DNS in place, so run this yourself when you are done. When no domain is left, the launchd agent is removed too. |
| Switch domain | `make dns-unset`, then `make bootstrap DOMAIN=new.test`, then `make dns`. Argo CD re-renders every hostname in place. `bootstrap` does not touch DNS, and the unset must run first, while `.domain` still names the old domain. |
| Go back to `localhost` | `make dns-unset`, then `make bootstrap DOMAIN=localhost`. |

Pick a name under **`.test`**: it is reserved for exactly this and never
exists on the internet. Avoid these:
- `.local`, which macOS hands to Bonjour first; `make` refuses it.
- A real domain, which you would hijack on your own machine.

## Alert Engine

There is **no Alert Engine 4.14**. AE is versioned separately from APIM and
AM, and 3.0.4 is its newest release. APIM and AM 4.14 connect to it.

AE is **enterprise-only** and does not start without a licence that includes
`alert-engine`, so it is **deployed only when a licence is installed**.
Without one there is no `ae` Application, and APIM and AM run with alerting
off. Install the licence once the cluster exists, before or after
`make bootstrap`:

```bash
make license LICENSE_FILE=/path/to/license.key
```

This creates the Secret `gravitee-license` in `gravitee`. kubernetes-replicator
copies it into every namespace that runs a Gravitee component. The command
then restarts any Gravitee pods already running. If the cluster is already bootstrapped, it
then re-runs `make bootstrap`. Bootstrap sees the Secret, so Argo CD adds the
`ae` Application and turns alerting on in APIM and AM.

APIM and AM mount the licence as an **optional** volume, so they also start
without it, as Community Edition.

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

### Faster restarts

```bash
make stop        # pause the cluster; nothing is deleted
make start       # resume it, then wait until it is healthy
```


`make cluster` also starts one small pull-through cache per registry the
cluster pulls from: Docker Hub, quay.io, registry.k8s.io, registry.istio.io
and ghcr.io. These are `registry:2` containers named `gravitee-kind-cache-*`
on the `kind` network. The kind nodes fetch images through them, so a
cluster rebuilt after `make down` pulls from local disk. Docker Hub's
anonymous pull limit stops mattering too. If a cache is down, containerd
falls back to the real registry.

```bash
make cache-status   # what each cache holds
make cache-clean    # delete the caches and their images (about 4 GB)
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

**A custom domain resolves in curl but not in the browser, or not at all on a
VPN.** Anything that does its own DNS bypasses `/etc/resolver`. That
includes a browser's secure DNS (DNS over HTTPS) and some VPN or Zero
Trust clients. Turn off secure DNS for the browser, or exclude the domain
in the VPN client's local-domain settings. `make dns-status` tests the
system resolver, which is what curl uses.

**`dig` says the custom domain does not exist, but `make dns-status` says ok.**
`dig` asks a nameserver directly and ignores `/etc/resolver`. Test with
`curl` or `dscacheutil -q host -a name ping.<domain>` instead.

**The browser opens `https://` on port 443 and fails.** Nothing listens on
443; the gateway serves HTTPS on **8443**. Type `http://` explicitly, or use
`https://<host>:8443/`.

**Every URL fails with "connection reset by peer" after Docker Desktop
restarted.** The cluster is fine, but Docker's forward from host ports 80 and
8443 into the kind node is stale. `docker restart gravitee-worker` rebuilds
it; the pods on that node restart too.

**Pods Pending, or JVMs OOMKilled.** Docker is short of memory. See
[Prerequisites](#prerequisites).

## Licence

[Apache 2.0](LICENSE).
