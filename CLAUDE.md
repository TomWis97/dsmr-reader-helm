# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A Helm chart that deploys [DSMR Reader](https://github.com/dsmrreader/dsmr-reader) (Dutch P1 smart meter
reader/visualizer) on Kubernetes, using the [xirixiz/dsmr-reader-docker](https://github.com/xirixiz/dsmr-reader-docker)
image. It is one part of a three-part deployment:

- **This chart** runs the DSMR Reader server (web UI + backend worker + the API endpoint a remote
  datalogger pushes telegrams to) in Kubernetes.
- **A Raspberry Pi 2**, outside this repo/cluster, runs the same Docker image in `remote_datalogger` mode
  with a P1-to-USB cable, and pushes telegrams to this chart's API over HTTP(S).
- **PostgreSQL** runs as a container on a Synology NAS, outside the cluster. This chart never deploys a
  database - it only ever connects out to one.

Sibling repos (referenced during development, not part of this repo): `../dsmr-reader` (the Django app
source) and `../dsmr-reader-docker` (the Dockerfile/s6-overlay rootfs that produces the image this chart
runs). Consult those - especially `dsmr-reader-docker/rootfs/etc/s6-overlay/s6-rc.d/**/run` - before
changing anything that touches container startup behavior; nearly everything unusual about this chart's
`securityContext` and volume mounts traces back to specific lines in those scripts, cited below.

## Working with the live test cluster

A kubeconfig for a real RKE2 test cluster is available at `~/.kube/config` on this host (same cluster
referenced by `~/ansible/ansible-rke2`, a sibling repo). It enforces Kubernetes **"restricted" Pod
Security by default cluster-wide** (no per-namespace label needed - this is set via a cluster-wide
`PodSecurityConfiguration`, matching RKE2's CIS-hardening profile), which makes it a good, honest test of
whether this chart's hardening claims actually hold up. `helm` is not installed by default in this
environment; install it with `get-helm-3` from a scratch dir when you need to test, and remove the binary
again afterward - don't leave tooling installed as a side effect of testing.

**Test methodology used to build this chart** (repeat this whenever changing `securityContext`, volume
mounts, or anything s6/entrypoint-related - static reading of the vendor scripts is not enough, several
real bugs here were only found by actually booting the container):

1. Create a throwaway namespace, label it `pod-security.kubernetes.io/enforce=baseline` (see "Why the
   container runs as root" below for why baseline, not restricted).
2. Deploy a throwaway `postgres:17-alpine` Deployment+Service in another namespace as a stand-in for the
   NAS database (that namespace also needs the `baseline` label - the stock `postgres` image isn't
   restricted-compliant either).
3. `helm install`/`upgrade` this chart pointed at that Postgres, then `kubectl logs`/`describe`/`exec` to
   watch it actually start - don't stop at "Deployment shows STATUS: deployed", check that a Pod actually
   exists and reaches `Running`/`Ready` (PodSecurity admission rejections happen at the ReplicaSet
   controller level, silently, well after `helm install` reports success).
4. Once it works, tear down both throwaway namespaces (`kubectl delete namespace ...`) - don't leave test
   resources on the shared cluster. Never `git commit`/`push` on the user's behalf in this or any repo
   (read-only git only) unless explicitly told to.

One caveat from that testing: **NetworkPolicy egress to a Kubernetes Service ClusterIP behaves differently
from egress to a genuinely external IP** with Calico - egress policy is evaluated
against the *post-DNAT* destination (the backend pod's IP) for in-cluster Services, so an `ipBlock`
matching only the Service's ClusterIP silently blocks the connection. If you stand in a throwaway
in-cluster Postgres for testing, point `networkPolicy.database.cidr` at the **pod IP**, not the Service
ClusterIP, or the app will hang forever on "Waiting for database...". This doesn't affect the real
deployment target (a genuinely external NAS IP has no DNAT involved).

## Chart architecture

`templates/`:

- `deployment.yaml` - the one workload. Single container running all of nginx + gunicorn + the
  `dsmr_backend` worker (the vendor image's own multi-process design, not something this chart can split
  up without patching the image). `replicas` is effectively pinned to 1: migrations, `collectstatic`, and
  admin-user sync all re-run on every start, and `dsmr_backend` is a singleton-style poller - two replicas
  racing each other is not safe. `strategy.type: Recreate` for the same reason.
- `service.yaml`, `ingress.yaml` - standard ClusterIP Service + Ingress (`ingressClassName: traefik` by
  default, matching RKE2's bundled Traefik).
- `networkpolicy.yaml` - deny-all-by-default with narrow allows: DNS, the external database
  (`networkPolicy.database.cidr`, an `ipBlock`), and inbound from the ingress controller. `extraIngress`/
  `extraEgress` values are raw passthrough lists for optional DSMR Reader integrations (MQTT, InfluxDB,
  PVOutput, MinderGas, weather...) that need their own egress.
- `secret.yaml` - only rendered when `secrets.existingSecret` is unset; otherwise the chart trusts an
  externally-managed Secret. Deliberately does **not** use Helm's `lookup` function to auto-generate/reuse
  a random secret - `lookup` doesn't work reliably under ArgoCD's rendering (no live cluster context during
  `helm template`), so random-secret-via-lookup would either regenerate on every sync or silently produce
  nothing. Plain `required(...)` guards instead.
- `pvc-backups.yaml` - optional PVC for `/app/backups` (DSMR Reader's built-in DB backup feature).
- `serviceaccount.yaml` - dedicated SA with `automountServiceAccountToken: false` (this app never talks to
  the Kubernetes API).
- There is deliberately **no** `namespace.yaml` template. A chart-owned `Namespace` object can't bootstrap
  itself on a first `helm install`, because Helm needs the release namespace to already exist just to store
  its own release-tracking Secret. Namespace creation + PodSecurity labeling is documented in README.md as
  a pre-install step instead.

## Why the container runs as root (read this before touching `securityContext`)

This took several rounds of live testing to get right; don't re-derive it from scratch or "simplify" it
back to something that looks more standard; that path was already tried and empirically failed, in this
exact order:

1. **The "obvious" non-root design doesn't work.** The natural-looking approach - run as a fixed non-root
   UID (`runAsUser: 1000`, matching the image's baked-in `app` user), `capabilities.drop: [ALL]`, add back
   only what's needed - was the *first* thing tried here, with a root `initContainer` (holding only
   `CAP_CHOWN`) to pre-chown the writable volumes. It failed at runtime with `s6-applyuidgid: fatal: unable
   to set supplementary group list: Operation not permitted`, because `gunicorn`/`dsmr_backend` are
   launched via `s6-setuidgid app` (see `svc-dsmr-webinterface/run`, `svc-dsmr-backend/run` in
   `dsmr-reader-docker`), which calls `setgroups()` - and on containerd/runc, capabilities added to a
   *non-root* container via `securityContext.capabilities.add` only land in the capability **bounding**
   set, not the effective/ambient sets a non-root process actually gets to use at exec time (confirmed
   directly: `cat /proc/1/status` inside the running container showed `CapBnd` correctly populated but
   `CapEff`/`CapPrm`/`CapAmb` all zero, on containerd 2.2). This is standard Linux capability semantics for
   non-root processes, not something to fix by chasing a different capability combination on a non-root
   container - it won't work.
2. **So the container runs as root instead** (`runAsUser: 0`), matching how the vendor's s6-overlay
   entrypoint is actually designed to run (root at boot, drops per-service via `s6-setuidgid`), but with
   `capabilities.drop: [ALL]` and only six explicit capabilities added back - see the inline comments in
   `deployment.yaml` for what each one is for, discovered one at a time by watching container logs fail on
   the *next* permission error after fixing the previous one:
   - `CHOWN` - the vendor entrypoint's own `chown -R app:app ...` calls (`init-useradd/run`,
     `init-nginx/run`).
   - `FOWNER` - `chmod` on a path already `chown`'d to another uid moments earlier (e.g. `/run/gunicorn`).
   - `DAC_OVERRIDE` - writing config files into directories already handed off to uid 1000 (e.g. nginx's
     `server-snippets`); normal root bypasses file permission bits for that, but only via this capability.
   - `SETUID`/`SETGID` - the `s6-setuidgid app` drop itself.
   - `NET_BIND_SERVICE` - **not** because nginx needs a privileged port (it listens on 8080, set via
     `NGINX_LISTEN_PORT`), but because `/usr/sbin/nginx` was `setcap cap_net_bind_service=+ep` at image
     build time, unconditionally. The kernel refuses to `exec()` *any* binary whose file capabilities
     aren't a subset of the calling process's own capability bounding set - full stop, regardless of
     whether the capability is wanted or the port is privileged. Without it, nginx fails to start with a
     bare `Operation not permitted` (exit 126). This looked at first like an `allowPrivilegeEscalation`/
     `no_new_privs` problem (identical symptom) - it isn't; `allowPrivilegeEscalation: false` works fine
     once this capability is present in the bounding set. Verify with `getcap /usr/sbin/nginx` in the
     running container if this ever needs re-diagnosing.
3. **Extra writable paths beyond the "obvious" ones**, found the same way (boot it, read the next fatal
   error, fix, repeat) - all mounted as `emptyDir`s in `deployment.yaml`:
   - `/run`, `/defaults`, `/var/www/dsmrreader` (static files), `/app/backups`, `/tmp` - anticipated from
     reading the vendor scripts up front.
   - `/var/log` - **not** anticipated from reading the scripts: each service (`svc-dsmr-backend`,
     `svc-nginx`, etc.) gets its own dedicated `s6-log` process (`s6-log -bp t -- /var/log/<service>`) that
     needs to create that directory at runtime. This only surfaced once the container was actually booted
     with `readOnlyRootFilesystem: true`.
   - `/var/lib/nginx` - also not anticipated: the image's custom `nginx.conf` only overrides
     `client_body_temp_path`/`proxy_temp_path` (both redirected to `/run/nginx/...`), not
     `fastcgi_temp_path`/`scgi_temp_path`/`uwsgi_temp_path`, which fall back to the Debian package's
     compiled-in default under `/var/lib/nginx/`.
   - `/etc/s6-overlay/s6-rc.d` - found the same way, but image-version-dependent rather than a fixed
     property of the image: some builds' s6-overlay ships a legacy-style `user` bundle (a directory with
     `contents.d/` but no `type` file) and self-heals it at boot by writing into that tree - not just the
     missing `type` file, but sibling entries too (`mkdir /etc/s6-overlay/s6-rc.d/user2` was observed).
     Reproduced live against `ghcr.io/xirixiz/dsmr-reader-docker:6.2.0`
     (`sha256:5df3a7132cd0b86106a2929a25a9aeffc68efa68c8b0f2e46cd2a886cd8720f3`) after the plain `:6` tag
     also failed the same way, ruling out a stale cached image as the cause. A plain `emptyDir` can't be
     mounted directly over this path (it would wipe the pre-baked service definitions the rest of s6-rc.d
     needs), and a narrower fix mounting just `user/` or just the `type` file (via a ConfigMap `subPath`)
     both failed too - the migration writes elsewhere in the tree. The working fix is an `initContainer`
     (`seed-s6-rc-d` in `deployment.yaml`) that `cp -a`s the image's own `/etc/s6-overlay/s6-rc.d` into a
     writable `emptyDir`, which the main container then mounts over the same path.

**The GID is 999, not 1000.** The image's Dockerfile does `useradd -r -u 1000 -U -d /app -s /bin/false
app` - the explicit `-u 1000` sets the *user* ID, but `-U` (create a matching user-private group) combined
with `-r` (system account) makes `useradd` auto-pick the *group* ID from the system GID range,
independently of the UID. It landed on 999. This is baked into the image (confirmed via `cat /etc/passwd
/etc/group` inside a running container) and won't necessarily be stable across image rebuilds - if a
future image version changes it, `pod.securityContext.fsGroup: 999` in `deployment.yaml` (currently the
only place this number appears) needs to move with it. This isn't a case of "app runs as 1000:1000
somewhere else in Kubernetes" being wrong to assume - it's genuinely inconsistent within the image itself,
so don't trust 1000:1000 without re-checking `/etc/passwd` in the actual image if this ever needs revisiting.

**Consequence of all this for Pod Security:** running as root with an explicit (non-default) capability
set is rejected by the Kubernetes **"restricted"** Pod Security Standard - only **"baseline"** or looser
permits it. This is an inherent property of the upstream image's design (root-then-drop-per-service, plus
a build-time `setcap` on nginx), not something this chart can avoid while using that image unmodified. The
target namespace must be labeled `pod-security.kubernetes.io/enforce: baseline` (or looser) before
installing - see README.md's "Before installing" section for exact instructions (plain `helm install`,
ArgoCD's `managedNamespaceMetadata`, or an already-existing namespace).

Despite running as root, the actual attack surface is much smaller than that implies: `gunicorn` and
`dsmr_backend` (the Python/Django code processing all data) run as the unprivileged `app` user via
`s6-setuidgid`, and nginx's *worker* processes (the ones parsing untrusted HTTP requests) run as `nobody`
- confirmed via `ps -eo user,pid,cmd` in a running container. Only the nginx *master* process and the s6
supervisor tree itself stay root, which is inherent to how s6-overlay and this nginx build work and can't
be changed without patching the image.

## Known limitations (also in README.md - keep both in sync)

- `networkPolicy.ingressController`/`networkPolicy.dns` default to RKE2's actual Traefik/CoreDNS pod
  labels (`app.kubernetes.io/name: rke2-traefik`, `k8s-app: kube-dns`, verified against a running RKE2
  cluster - note it's `rke2-traefik`, *not* the more generic `traefik` a first guess would produce).
  Re-verify with `kubectl -n kube-system get pods --show-labels` on any other cluster.
- nginx/gunicorn/backend logs are captured into per-service `/var/log/<service>/` files by dedicated
  `s6-log` processes and never reach the container's own stdout/stderr - only the startup banner and the
  vendor init scripts' own `_info`/`_warn`/`_error` messages (which write directly to fd 2) show up in
  `kubectl logs`. To see nginx/gunicorn/backend output, `kubectl exec` in and read under `/var/log/`.
- `persistence.backups.enabled=true` against a real PVC/StorageClass has not been exercised live (no
  StorageClass was available during testing). Nothing in the vendor image chowns `/app/backups` itself, so
  `fsGroup: 999` on the pod is what's relied on to make a dynamically-provisioned PVC there group-writable
  for the `app` user - standard Kubernetes behavior, but unverified end-to-end.
- The remote datalogger's API auth key (`DSMRREADER_REMOTE_DATALOGGER_API_KEYS` on the Raspberry Pi side)
  is generated/managed through the DSMR Reader admin UI (`Admin > Datalogger > API settings`) after first
  login - it lives in the application database, not in any chart value, so there's nothing for this chart
  to manage there.

## Conventions

- Keep `values.yaml` narrow - the user explicitly asked for a chart that's configurable without going
  overboard on knobs. Prefer a documented raw-passthrough escape hatch (`extraEnv`, `extraIngress`,
  `extraEgress`) over adding a dedicated value for every possible vendor-image env var or NetworkPolicy
  rule.
- `securityContext` is intentionally not exposed as a value at all (per explicit user instruction) - it's
  hard-derived from the vendor image's actual runtime behavior (see above) and shouldn't be made
  user-configurable; changes to it belong in `deployment.yaml` directly, backed by re-running the live test
  methodology above.
- Task names / comments throughout the templates favor explaining *why* a given mount/capability/env var
  exists (usually citing a specific vendor script and the exact runtime error it fixes) over restating what
  the YAML already says.
