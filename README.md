# dsmr-reader

Helm chart for running [DSMR Reader](https://github.com/dsmrreader/dsmr-reader) (the
[xirixiz/dsmr-reader-docker](https://github.com/xirixiz/dsmr-reader-docker) image) on Kubernetes in
`server_remote_datalogger` mode: web UI + backend worker + the API endpoint a remote datalogger (e.g. a
Raspberry Pi running the same image in `remote_datalogger` mode) pushes P1 telegrams to.

This chart does **not** deploy a database or a datalogger - point it at your own PostgreSQL instance.

## Before installing: namespace Pod Security

The upstream image's entrypoint (s6-overlay) is designed to start as root: it `chown`s its runtime
directories to the non-root `app` user (uid 1000, gid 999), then drops into that user per-service via
`s6-setuidgid` before running gunicorn/nginx/the backend worker - `s6-setuidgid` needs real
`CAP_SETUID`/`CAP_SETGID` to do that drop.

It's tempting to instead run the container directly as uid 1000 and add just the capabilities it needs
via `securityContext.capabilities.add`, avoiding root entirely - this chart originally did exactly that.
It doesn't work in practice: on common containerd/runc setups, capabilities added to a *non-root*
container only land in the capability bounding set, not the effective/ambient sets the process can
actually use, so every `s6-setuidgid` call fails with "unable to set supplementary group list: Operation
not permitted" and the app never starts. This is standard Linux capability behavior for non-root
processes, not a misconfiguration to chase - so this chart instead runs the container as root, same as
the image intends, hardened down to only the six
capabilities it actually exercises (`CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `SETUID`, `SETGID`,
`NET_BIND_SERVICE`) with everything else dropped, `allowPrivilegeEscalation: false`, and a read-only root
filesystem.

`NET_BIND_SERVICE` is in that list even though nginx listens on port 8080 (not a privileged port) and
never uses it: `/usr/sbin/nginx` in this image was `setcap cap_net_bind_service=+ep` at build time,
unconditionally. The kernel refuses to `exec()` any binary whose file capabilities aren't a subset of the
calling process's own capability *bounding* set, full stop - it doesn't matter that the capability is
unwanted, only that the binary carries it; dropping it from `add` just breaks nginx outright ("Operation
not permitted"), it doesn't reduce what nginx ends up able to do. (This isn't the `no_new_privs`/
`allowPrivilegeEscalation` mechanism, despite the identical-looking symptom - `allowPrivilegeEscalation:
false` works fine once the capability is present in the bounding set.)

Running as root with explicit capabilities is rejected outright by the Kubernetes **"restricted"** Pod
Security Standard. If your cluster enforces "restricted" by default (e.g. via RKE2's CIS profile / a
cluster-wide `PodSecurityConfiguration`, as opposed to per-namespace labels), the target namespace needs
to opt down to **"baseline"** before installing - "baseline" still blocks privileged containers, host
namespaces/ports, hostPath volumes, capabilities outside Docker's own default allow-list, etc.; it just
allows a container to run as root with a minimal, explicit capability set like this one.

Pick whichever of these fits how you deploy (this chart deliberately does **not** template its own
`Namespace` object - Helm needs the release namespace to exist before it can install anything into it at
all, so a chart-owned Namespace can't bootstrap itself on a first install anyway):

- **Plain `helm install`**: create and label the namespace yourself first, then install into it without
  `--create-namespace`:
  ```bash
  kubectl create namespace dsmr-reader
  kubectl label namespace dsmr-reader pod-security.kubernetes.io/enforce=baseline
  helm install dsmr-reader . -n dsmr-reader ...
  ```
- **ArgoCD with `CreateNamespace=true`**: label it via the `Application`'s
  `spec.syncPolicy.managedNamespaceMetadata.labels: {pod-security.kubernetes.io/enforce: baseline}`.
- **Namespace already exists / managed elsewhere**: `kubectl label namespace <ns>
  pod-security.kubernetes.io/enforce=baseline`.

## Install

```bash
kubectl create namespace dsmr-reader
kubectl label namespace dsmr-reader pod-security.kubernetes.io/enforce=baseline

helm install dsmr-reader . -n dsmr-reader \
  --set database.host=<your-postgres-host> \
  --set networkPolicy.database.cidr=<your-postgres-host>/32 \
  --set secrets.djangoSecretKey=<random-string> \
  --set secrets.databasePassword=<db-password> \
  --set secrets.adminPassword=<admin-password> \
  --set ingress.hostname=dsmr.example.com
```

For ArgoCD, point an `Application` at this chart's path with a `values.yaml` override containing the same
keys - see `values.yaml` for the full list and comments. Use `secrets.existingSecret` instead of the
plaintext `secrets.*` values if you manage secrets separately (sealed-secrets, external-secrets, SOPS,
...); this avoids relying on Helm's `lookup` function, which ArgoCD's rendering can't use reliably.

## After installing

Log in as the configured admin user, then under **Admin > Datalogger > API settings**, enable the API and
copy its auth key - your remote datalogger needs that same key in
`DSMRREADER_REMOTE_DATALOGGER_API_KEYS`. This key lives in the application database, not in this chart.

## Tested

Deployed end-to-end on a real RKE2 cluster enforcing "restricted" Pod Security by default, against a
throwaway PostgreSQL pod standing in for an external database, through a real Traefik Ingress. Confirmed:
pod reaches `Running 1/1`; `/healthcheck` returns `200` both directly and through Ingress;
migrations/collectstatic/admin-user-sync all complete; the root filesystem is genuinely read-only (`touch`
inside `/app` fails); egress to an arbitrary external IP is genuinely blocked by the NetworkPolicy;
`gunicorn`/`dsmr_backend` run as the unprivileged `app` user and nginx's *worker* processes (the ones
parsing untrusted HTTP) run as `nobody` - only the nginx master and s6 supervisors stay root, which
nothing short of patching the image can change.

Not exercised: `persistence.backups.enabled=true` against a real PVC/StorageClass (none was available
during testing). Nothing in the image chowns `/app/backups` itself, so `fsGroup: 999` (set on the pod) is
what's relied on to make a dynamically-provisioned PVC there group-writable for the `app` user - standard
Kubernetes behavior, but unverified end-to-end here.

## Known limitations

- If you ever point `database.host` at a Kubernetes Service (rather than a genuinely external host, the
  intended use case), also set `networkPolicy.database.cidr` to the *backend pod's* IP, not the Service's
  ClusterIP. With Calico, egress NetworkPolicy evaluates the post-DNAT destination for in-cluster Services,
  so an ipBlock matching only the ClusterIP silently blocks the connection. This doesn't affect a real
  external database - there's no DNAT involved - it only matters if you ever swap in an in-cluster
  stand-in.
- nginx, gunicorn and the `dsmr_backend` worker each get their own dedicated `s6-log` process that writes
  rotated logs to `/var/log/<service>/...` inside the container - none of that output is relayed to the
  container's own stdout/stderr, so it will **not** show up in `kubectl logs`. Only the startup banner and
  the image's own init-script messages do. To see nginx/gunicorn/backend output, `kubectl exec` into the
  pod and read under `/var/log/`; there's nowhere sensible to ship that off-cluster short of patching the
  image.

- `networkPolicy.ingressController` / `networkPolicy.dns` default to RKE2's bundled Traefik and CoreDNS
  pod labels (`app.kubernetes.io/name: rke2-traefik`, `k8s-app: kube-dns`, both in `kube-system`). Check
  `kubectl -n kube-system get pods --show-labels` and override if your cluster differs.
- Keep `replicaCount` at 1: the container also runs the `dsmr_backend` worker and re-runs Django
  migrate/collectstatic/superuser-sync on every start, none of which are safe to run twice concurrently.
- nginx, gunicorn and `dsmr_backend` all run inside one container as one process tree; the
  liveness/readiness probes only observe the nginx+gunicorn web path, so a wedged backend worker alone
  won't trigger a pod restart.
- Some image builds' s6-overlay tries to self-heal a legacy-style service bundle definition by writing
  into `/etc/s6-overlay/s6-rc.d` at boot, which a plain read-only root filesystem blocks outright (the pod
  gets stuck `Running 0/1` with no app process ever starting - `kubectl logs` shows only
  `cannot create .../user/type: Read-only file system`). An `initContainer` seeds a writable copy of that
  tree before the main container starts, so this shouldn't surface in practice - noted here in case a
  future image build needs writes somewhere this fix doesn't already cover.
