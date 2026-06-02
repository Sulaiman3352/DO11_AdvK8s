# DO11 — Advanced Kubernetes: Behind the Scenes

> From minikube to bare-metal. An engineering journal of standing up a real
> three-node k3s cluster, swapping in a real ingress, wiring up real
> certificates, and getting the same hotel-booking app to answer real HTTPS
> traffic on a domain.

---

## The setup

The previous project, [DO10 Basic K8s](../../../DO10_BasicK8s.ID_1220169-1/src/STORY.md),
had taken the seven-service booking app off Docker Swarm and onto a
single-node minikube. That was the right next step, but it papered over
everything that Kubernetes is actually responsible for in production:

- minikube hands you a `LoadBalancer` IP because the embedded driver
  pretends to be a cloud provider;
- it gives you `imagePullPolicy: IfNotPresent` against its own internal
  docker daemon so you never push an image anywhere;
- it persists nothing meaningful between restarts;
- it skips TLS entirely.

DO11 strips those conveniences away. The cluster is now **three Vagrant
VMs running k3s**, the LoadBalancer is **real and provided by MetalLB**,
images come from **Docker Hub**, Postgres data lives on a **Persistent
Volume**, and traffic enters over **HTTPS through an Nginx Ingress with a
wildcard certificate** issued by an in-cluster cert-manager.

The full task spec is in [`./Task.md`](./Task.md). The implementation
write-up with all 26 screenshots is in [`./REPORT.md`](./REPORT.md). This
document is the **story** — what I planned, where I got stuck, and what
I'd do differently.

---

## The plan

DO11 is one task with ten sub-steps, but they don't make sense in the
order the task lists them. I built the cluster in layers, and the
manifests are numbered so a single `kubectl apply -f 01/yaml/` would
roughly replay the same order:

1. **Cluster substrate** — three k3s nodes on Vagrant, default ingress
   and load-balancer disabled.
2. **Networking** — MetalLB to assign real IPs, Nginx Ingress to route
   HTTP/HTTPS into the cluster.
3. **TLS** — cert-manager + a self-signed issuer + a wildcard
   certificate for the lab domain.
4. **Data** — a hostPath Persistent Volume, a PVC, and the Postgres
   Deployment that consumes it. RabbitMQ alongside.
5. **App** — the same seven-service hotel-booking app, with images
   pulled from Docker Hub this time (see
   [`services/BuildandPush.sh`](./services/BuildandPush.sh)) instead of
   baked into the cluster's docker daemon.
6. **Edge** — an Ingress that maps `gateway.tessiefr.lab` to the right
   services with path-based routing.
7. **Observability** — Prometheus Operator via Helm.

Each layer has to be working before the next has any reason to exist,
which is why "build it bottom-up" matters more here than it did in DO10.

---

## The work

### Three VMs in Vagrant

The [`Vagrantfile`](./01/Vagrantfile) declares one `master01` and two
workers (`worker01`, `worker02`) on the private network
`192.168.56.0/24`, with IPs `.10`, `.11`, `.12`. Each VM gets 3584 MB of
RAM and 2 CPUs — enough to run a few app pods but not enough to be
sloppy.

The bootstrap is split into three small scripts under
[`01/scripts/`](./01/scripts/):

- `installK3s.sh` runs on the master and starts k3s in server mode with
  the right flags (more on those next).
- `xtoken.sh` runs after the master is up and copies the cluster
  join-token to the synced folder so the workers can read it.
- `join.sh` runs on each worker and uses that token to attach to the
  master. It also wait-loops on `curl -sk
  https://192.168.56.10:6443` so a worker can boot in parallel with
  the master without losing a race.

The result, after a single `vagrant up`, is a three-node cluster you can
SSH into from the master and see all three nodes `Ready`
(`img/001.png`).

### k3s with Traefik off

The install command in `installK3s.sh`:

```bash
curl -sfL https://get.k3s.io | sh -s - server \
  --disable=traefik \
  --disable=servicelb \
  --write-kubeconfig-mode=644 \
  --node-ip=192.168.56.10 \
  --advertise-address=192.168.56.10 \
  --flannel-iface=eth1
```

Two of those flags carry real weight:

- `--disable=traefik` — k3s ships Traefik as its default Ingress
  Controller. The task asks specifically for Nginx, so Traefik comes
  out before it can claim port 80/443. Without this, you'd have two
  controllers fighting over the same edge.
- `--disable=servicelb` — k3s ships its own basic LoadBalancer
  implementation (`klipper-lb`). MetalLB will fill that role instead,
  so the built-in needs to step aside.
- `--flannel-iface=eth1` pins the cluster network to the private
  interface. By default k3s would pick the NAT interface that
  VirtualBox uses for outbound traffic, and pod-to-pod routing
  between nodes would silently break.

### MetalLB: the bare-metal LB problem

This is the most interesting part of the project, and the one I'd come
back to first if I had to explain Kubernetes networking to someone.

The Nginx Ingress Controller is itself a Kubernetes `Service`, and that
Service is of type `LoadBalancer`. On AWS or GCP, the cloud provider
sees that Service and provisions an actual L4 load balancer with a
public IP. On a bare-metal cluster running inside Vagrant, **there is no
cloud provider**. The Service comes up, asks for an external IP, and
sits in `<pending>` forever. Nothing routes to the controller. The
ingress never opens.

**MetalLB is the missing piece.** It runs as a controller + a
DaemonSet inside the cluster, watches for `LoadBalancer` Services, and
hands each one an IP out of a pool you give it. In L2 mode (the
simplest deployment), MetalLB then announces ownership of that IP on
the LAN via gratuitous ARP, so the rest of the network knows to send
traffic for that IP to the cluster.

[`01/yaml/metallb-pool.yaml`](./01/yaml/metallb-pool.yaml) configures
the pool:

```yaml
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: lan-pool
  namespace: metallb-system
spec:
  addresses:
  - 192.168.56.240-192.168.56.250
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
...
```

The range `.240–.250` was chosen to sit on the same `/24` as the VMs
(so ARP works) but well clear of `.10`/`.11`/`.12` and anything VirtualBox
might hand out via DHCP.

**The trap underneath this:** with the default VirtualBox networking,
the host machine can ping the VMs (.10/.11/.12) but **cannot reach the
MetalLB IP** (.240). VirtualBox's host-only adapter is in
non-promiscuous mode by default, so ARP replies for the MetalLB IP
never reach the host. The `Vagrantfile` fixes that with one line:

```ruby
vb.customize ["modifyvm", :id, "--nicpromisc2", "allow-all"]
```

That `allow-all` flag puts the second NIC into promiscuous mode for the
host-only adapter, and suddenly the host can resolve the MetalLB IP
correctly. This is the kind of failure that wastes hours if you don't
already know about it — the cluster looks fine internally, the ingress
gets an IP, but nothing routes from the host. Worth banking.

After both pieces, `kubectl get svc -n ingress-nginx` shows the
`ingress-nginx-controller` Service with an `EXTERNAL-IP` from the pool
(`img/002.png`, `img/003.png`, `img/004.png`).

### Nginx Ingress + cert-manager + wildcard cert

With MetalLB providing the IP, the rest of the edge wired up cleanly:

1. Apply the upstream
   [`nginx.yaml`](./01/yaml/nginx.yaml) — the Nginx Ingress Controller
   itself. It picks up the MetalLB-assigned IP through its
   `LoadBalancer` Service.
2. Apply the upstream
   [`cert-manager.yaml`](./01/yaml/cert-manager.yaml). This installs
   the CRDs (`Certificate`, `Issuer`, `ClusterIssuer`, `Challenge`,
   `Order`) and the controllers that reconcile them.
3. Apply
   [`selfsigned-issuer.yaml`](./01/yaml/selfsigned-issuer.yaml) — a
   minimal `Issuer` that signs its own certificates. Right for a lab,
   wrong for production (see "what I'd do differently").
4. Apply [`wildcard-cert.yaml`](./01/yaml/wildcard-cert.yaml) — a
   `Certificate` that asks for `*.tessiefr.lab` + `tessiefr.lab`.
   cert-manager generates the key, signs it via the self-signed
   issuer, and writes the result into a Secret named
   `wildcard-tessiefr-lab-tls`. That Secret name is what the Ingress
   will reference for TLS termination.

Verifying with `kubectl describe certificate` (`img/005.png`–`img/008.png`)
showed the cert in `Ready: True` state with the right SANs.

### Postgres with a Persistent Volume

This is the first time in the project series that Postgres data
actually survives a pod restart.
[`postgres-pv.yaml`](./01/yaml/postgres-pv.yaml) declares a hostPath
PV pointing at `/data/postgres` on the master node;
[`postgres-pvc.yaml`](./01/yaml/postgres-pvc.yaml) claims it;
[`postgres-deploy.yaml`](./01/yaml/postgres-deploy.yaml) mounts the
PVC into `/var/lib/postgresql/data`.

Apply order matters here. The Postgres Deployment reads
`POSTGRES_PASSWORD` from a Secret and `POSTGRES_HOST`/`POSTGRES_PORT`
from a ConfigMap, so `secret.yaml` and `configmap.yaml` have to land
before `postgres-deploy.yaml` or the pod will crash-loop on missing
env vars (`img/009.png`–`img/014.png`).

A small note worth keeping: the data is real, but it's pinned to one
node. If the Postgres pod ever gets rescheduled to a worker, it'll
find an empty directory and run the init script again. The right fix
is a proper StorageClass with a network-replicated backend, not a
hostPath PV — flagged below.

### The ingress rewrite

The first version of the ingress
([`ingress-gateway.yaml`](./01/yaml/ingress-gateway.yaml)) routed
everything at `gateway.tessiefr.lab` to a single backend:
`gateway-service:8087`. Logically reasonable — the gateway is the
entry point for the whole app.

The Postman collection said otherwise. The auth flow at
`/api/v1/auth/*` is served by `session-service:8081`, not the
gateway. The gateway proxies to it internally, but only over the
cluster network — and `session-service` doesn't expose itself on the
gateway's external path. Running the Postman tests through the
ingress, every authenticate-then-call sequence failed at step one.

The fix was to split the routing at the Ingress level itself, in
[`ingress-app.yaml`](./01/yaml/ingress-app.yaml):

```yaml
spec:
  ingressClassName: nginx
  tls:
  - hosts:
    - "*.tessiefr.lab"
    - "tessiefr.lab"
    secretName: wildcard-tessiefr-lab-tls
  rules:
  - host: gateway.tessiefr.lab
    http:
      paths:
      - pathType: Prefix
        path: "/api/v1/auth"
        backend:
          service: { name: session-service, port: { number: 8081 } }
      - pathType: Prefix
        path: "/"
        backend:
          service: { name: gateway-service, port: { number: 8087 } }
```

After deleting the old ingress and applying the new one, the Postman
collection went green (`img/022.png`).

**The lesson behind this:** in the old Docker Swarm setup from earlier
projects, Nginx ran *inside* the stack and did this same path-based
routing. When you move to Kubernetes, the Ingress **replaces** that
edge Nginx, and any routing rules that lived in `nginx.conf` have to
be re-expressed as `Ingress` paths. It's easy to assume the gateway
will keep being the only edge — and easy to miss until a test fails
that doesn't tell you why.

### Prometheus Operator via Helm

The last step was observability. Install Helm, add the
`prometheus-community` repository, and `helm install` the
`kube-prometheus-stack` chart into a `monitoring` namespace. The chart
brings in Prometheus, Alertmanager, the Operator itself, a bunch of
default ServiceMonitors, and Grafana.

A small permission hiccup along the way needed `KUBECONFIG` exported
to point at the k3s admin config (`img/025.png`). After that,
`kubectl get pods -n monitoring` showed the full operator deployment
running (`img/026.png`).

---

## The final shape

```
   host machine (browser / Postman)
              │
              ▼ HTTPS to gateway.tessiefr.lab
   ┌──────────────────────────────────────────────────────────────┐
   │  MetalLB pool 192.168.56.240–250  (announced on the LAN      │
   │  via gratuitous ARP, reachable because of nicpromisc2)       │
   └────────────────────────┬─────────────────────────────────────┘
                            │
                            ▼
   ┌──────────────────────────────────────────────────────────────┐
   │              Nginx Ingress Controller                        │
   │              TLS via wildcard-tessiefr-lab-tls               │
   │              (cert-manager + self-signed issuer)             │
   │                                                              │
   │      path /api/v1/auth → session-service:8081                │
   │      path /            → gateway-service:8087                │
   └────────────────────────┬─────────────────────────────────────┘
                            │
                            ▼
   ┌──────────────────────────────────────────────────────────────┐
   │      seven Spring Boot Deployments + Services                │
   │      session · hotel · payment · loyalty · booking ·         │
   │      report · gateway                                        │
   └──────────────────┬───────────────────────┬───────────────────┘
                      │                       │
                      ▼                       ▼
              ┌───────────────┐       ┌───────────────┐
              │   Postgres    │       │   RabbitMQ    │
              │  with PV at   │       │               │
              │  /data/pg ←── PVC ←── PV (hostPath)   │
              └───────────────┘       └───────────────┘

   ────────────────────────────────────────────────────────────────
   k3s cluster across three Vagrant VMs:
     master01 (192.168.56.10)  ── control plane + worker
     worker01 (192.168.56.11)  ── worker
     worker02 (192.168.56.12)  ── worker

   Separate monitoring namespace:
     kube-prometheus-stack via Helm
     (Prometheus Operator + Alertmanager + Grafana)
```

Everything lives in [`src/01/`](./01/):

- `Vagrantfile` — the three-VM topology + nicpromisc2 flag
- `scripts/installK3s.sh` / `join.sh` / `xtoken.sh` — cluster bootstrap
- `yaml/metallb-*.yaml`, `nginx.yaml`, `cert-manager.yaml` — networking
  + TLS substrate
- `yaml/selfsigned-issuer.yaml`, `wildcard-cert.yaml` — the cert
- `yaml/secret.yaml`, `configmap.yaml` — credentials + non-sensitive
  config
- `yaml/postgres-{pv,pvc,deploy}.yaml`, `04-rabbitmq.yaml` — data tier
- `yaml/05-…-11-gateway-service.yaml` — the seven app services
- `yaml/ingress-app.yaml` — the path-split ingress that made Postman
  pass

---

## What I'd do differently next time

- **Replace the self-signed CA with a real one.** A self-signed cert
  works for a lab cluster but means every browser flashes a "not
  secure" warning, and any client without the CA in its trust store
  refuses to connect. The right call for anything beyond a homelab is
  Let's Encrypt with a DNS-01 solver, so cert-manager can prove
  ownership of `tessiefr.lab` without exposing port 80 to the
  internet.
- **Move Postgres off a hostPath PV.** Today the PV pins data to one
  node's filesystem. If the Postgres pod ever gets rescheduled to
  another worker, the new pod sees an empty directory and the
  database init runs again — silent data loss. The right shape is a
  StatefulSet backed by a StorageClass with a network-replicated
  backend (Longhorn, Ceph, or a real cloud disk on a real cloud).
- **Pin all upstream manifests to specific versions.**
  `metallb-native.yaml`, `cert-manager.yaml`, and `nginx.yaml` were
  pulled at "whatever was latest" and committed to the repo. That
  freezes them at build time but loses the version trail. A real
  setup would track the chart/release version in a manifest header
  or use Helm/kustomize with explicit version pins so you can answer
  "which release of cert-manager are we running?" without grepping
  CRDs.

---

## Stack

`k3s` · `Vagrant` · `VirtualBox` · `MetalLB` · `Nginx Ingress` ·
`cert-manager` · `Helm` · `Prometheus Operator` · `Persistent Volumes` ·
`Spring Boot` · `PostgreSQL` · `RabbitMQ` · `Postman`
