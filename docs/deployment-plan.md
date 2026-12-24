# Proposal: Umbrella-Repo Deployment Plan (Helmfile Edition)

> **Status**: Draft proposal for discussion (2026-12). Nothing here is implemented yet.
> **Purpose**: A complete design for using this umbrella repo ([Greenstand/treetracker](https://github.com/Greenstand/treetracker)) as the **environment repo** for all Treetracker services, deploying with **Helmfile (push-based, from GitHub Actions)**, and **removing Argo CD**.
> **Alternative considered**: "Plan K" (Kustomize + kapp) shares almost everything in this document — the version model, changeset PRs, CI flow, security and migration steps (chapters 3, 4, 10, 11, 12, 13, 15, 16). The two plans differ only in the "render + deploy" layer; see chapter 18. The shared parts can be built first and the final layer decided during the phase-1 proof of concept.
> **Markers**: ⚠️ = must be tested or checked against the docs before implementation; **[verified]** = checked against the repos or the clusters while writing this proposal.

---

## 0. One-page summary

| Item | Decision |
|---|---|
| Environment repo | **Umbrella repo Greenstand/treetracker**: holds the versions deployed to each environment, platform component config, changeset PRs, deploy scripts and CI |
| Deployment model | **Push-based**: GitHub Actions runs `helmfile apply`; **no Argo CD or any other GitOps controller in the cluster** |
| Unit of deployment | **Each service and each platform component = one Helm release**, with history and rollback |
| Our own services | The service repos' Kustomize overlays are **used as-is**: fetched at the version tag, wrapped with the umbrella's global components, and installed by Helmfile as a chart (chartify) |
| Third-party components | Native Helm charts (Traefik, cert-manager, sealed-secrets, Keycloak (keycloakx), Grafana Alloy) |
| Static sites (S3 + CloudFront) | Also Helmfile releases: a tiny **anchor chart** records the version, and a Helmfile **`postsync` hook** on the CI runner syncs the release bundle to S3 and invalidates CloudFront, using **GitHub OIDC** (no long-lived AWS keys). In local / CI / previews they run as nginx containers instead (chapter 19) |
| Where versions come from | semantic-release in each service repo produces versions (tag `vX.Y.Z` = image `X.Y.Z`); the umbrella's `environments/<env>.yaml` records which version each environment runs |
| Releasing | dev: the service-CI bot bumps the version and it deploys automatically. prod: **promote PR** (diff preview + integration tests + maintainer review), deployed on merge |
| Combination testing | **Changeset PR**: dev baseline + any few services swapped to a PR or branch build → ephemeral CI cluster / local / dev preview → e2e or manual testing → the same PR turns into a release PR |
| Overrides | Service config belongs to the service repo; the umbrella only owns **versions, global components, platform values, and temporary changeset overrides** |
| Rollback | Normal: revert the umbrella PR and redeploy. Emergency: `helm rollback`, followed by a revert PR |
| Drift | Nightly `helmfile diff --detailed-exitcode`; open an issue on any difference |

---

## 1. Goals and success criteria

**Goals**
1. "Which set of versions each environment runs" is **recorded only in the umbrella repo**, and matches the cluster.
2. What we test before a release is exactly the set of versions being released; releases and rollbacks happen **as a set**.
3. With multiple repos, we can combine PRs from several services and test them together (close to the monorepo experience).
4. Local, CI, dev and prod **use the same deployment mechanism**.
5. Remove Argo CD and reduce the number of always-running components.

**Success criteria**
- [ ] The versions in `environments/prod.yaml` exactly match the images running in the production cluster (nightly check is green).
- [ ] Every production change can be traced to a PR in the umbrella repo, with its diff preview and test results.
- [ ] A changeset PR can bring up the full system in an ephemeral CI cluster and pass the API integration tests and the Android e2e (`03_capture_setup`).
- [ ] Adding a new service only requires adding one entry to the catalog — no script changes.
- [ ] Argo CD is uninstalled without any incident of "deleting an Argo CD Application also deleted the service".

---

## 2. Design principles
1. **Every setting has exactly one owner**: a service's replicas, resources, env vars, probes and SealedSecrets belong to the **service repo**; versions, platform components and global adjustments belong to the **umbrella repo**.
2. **A version = code + deployment config**: deployment config is also taken from the version tag; changing config also means cutting a release (use a commit type that triggers a release, e.g. `fix(deploy): …`).
3. **Git is the only way to change things**: no manual `kubectl` / `helm` changes in production; emergencies are the exception, but must be followed by a PR.
4. **No extra always-running components in the cluster**: Helm release records live in the cluster (as Secrets); nothing else, no controllers.
5. **No plaintext secrets in the public repo**: secrets are SealedSecrets or references to existing Secrets.
6. **Compatibility over atomicity**: every release must coexist with older neighbouring services and older app versions (expand first, contract later).

---

## 3. Scope

**Our own services** (already submodules of the umbrella repo):

| Service | Workload | Notes |
|---|---|---|
| treetracker-api | Deployment + migration Job | Migration Job is currently an Argo `PostSync` hook **[verified]** |
| treetracker-field-data | Deployment + migration Job | Same as above |
| treetracker-admin-api | Deployment | |
| images-api | Deployment | |
| bulk-pack-consumer | Deployment | |
| bulk-pack-processor | CronJob + migration Job | Migration Job is also `PostSync` **[verified]** |
| bulk-pack-transformer / -v2 | Deployment | |
| treetracker-query-api | Deployment | Prod is currently pushed directly by CI; its version is not recorded in Git **[verified]** |
| treetracker-wallet-api | Deployment + migration Job | 3 variants in prod (1.10.25 / 1.42.2 / 1.44.0-keycloak.46), pushed directly **[verified]** |
| treetracker-web-map-client | Deployment | 3 variants in prod |
| treetracker-admin-client | Static site | CloudFront in prod; has a k8s.yaml for local |

**In production but not yet in the umbrella repo**: regions, reporting, stakeholder, contract, map-config, grower-account-query, webmap-api, tile-server, earnings, messaging, etc. **Deployment does not require them to be submodules** (Helmfile fetches deployment config by repo URL); they only need to be added as submodules if someone wants to develop them locally in source mode.

**Platform components** (Helm charts; the templates of the current versions were all checked **[verified]**):

| Component | Chart | Version (example) | Check result |
|---|---|---|---|
| Traefik (gateway, replaces Ambassador) | traefik/traefik | 43.3.1 | No hooks; `lookup` only used by Traefik Hub features |
| cert-manager | jetstack/cert-manager | v1.22.0 | No hooks, no `lookup` |
| Keycloak | codecentric/keycloakx | 7.4.1 | Only `test` hooks (harmless with a native Helm install) |
| Grafana Alloy | grafana/alloy | 1.17.0 | No issues |
| sealed-secrets | ⚠️ to be confirmed | — | The old chart repo URL returns 404; find the new publishing location first |

**Local / dev / preview only**: PostgreSQL (container), RabbitMQ (kept until services drop the dependency).

---

## 4. Architecture overview

```text
Service repos (one per service)                     Umbrella repo Greenstand/treetracker
  code + Dockerfile + deployment/ (Kustomize)         catalog/services.yaml        service catalog (static info)
  PR   → CI builds ghcr.io/greenstand/<svc>:sha-xxx   environments/{local,dev,prod}.yaml  per-env versions (single record)
  main → semantic-release → tag vX.Y.Z + image X.Y.Z  components/                  global Kustomize components
         └─ bot updates umbrella environments/dev.yaml platform/<component>/       platform values (per env)
                                                      changesets/<name>/           changeset PRs
                                                      helmfile.yaml.gotmpl         declaration of all releases
                                                      scripts/                     materialize / resolve / validate / deploy
                                                      .github/workflows/           validate, deploy, promote, changeset, drift
                                                              │
                     ┌────────────────────────┬───────────────┴──────────┬──────────────────────────┐
                local k3d                ephemeral CI k3d          dev (single-node k3s, fra1)   prod (DOKS)
          helmfile -e local          changeset / promote tests   auto-deploy on merge     deploy when promote PR merges
```

**What happens inside one deployment**:
```text
environments/<env>.yaml (+ changeset overrides)
  → scripts/materialize.sh: for each service, fetch deployment/ at its ref and generate a wrapper (apply global components, set image tag)
  → helmfile: platform charts installed natively; service wrappers chartified and installed
  → Helm: migration hook Job runs first → remaining resources → wait until ready
```

---

## 5. Umbrella repo layout

```text
Greenstand/treetracker
├── catalog/
│   └── services.yaml                # static info per service: repo, image name, namespace, migration Job name, local build context
├── environments/
│   ├── local.yaml                   # versions only + which global components this environment uses
│   ├── dev.yaml
│   └── prod.yaml
├── components/                      # Kustomize Components (global adjustments, written once, shared by all services)
│   ├── migration-hook/              # migration Job → Helm pre-install/pre-upgrade hook
│   ├── drop-argo-annotations/
│   ├── drop-namespace/              # namespaces are created by Helm, not part of the release
│   ├── drop-k8s-wait-for/           # remove the duplicated cluster-scoped RBAC (see 9.3)
│   ├── strip-do-affinity/           # single-node k3s: remove DO node-pool affinity
│   ├── drop-ambassador-mappings/    # used after the gateway moves to Traefik
│   └── preview/                     # preview environments: test Secrets, hostnames, etc.
├── platform/
│   ├── traefik/{values.yaml,local.yaml,dev.yaml,prod.yaml}
│   ├── cert-manager/…
│   ├── sealed-secrets/…
│   ├── keycloak/…
│   ├── alloy/…
│   └── routes/                      # centrally maintained HTTPRoutes (converted from the 33 Mappings)
├── data/                            # PostgreSQL / RabbitMQ manifests for local, dev and previews (formerly k3s/postgres.yaml etc.)
├── changesets/
│   └── <name>/{changeset.yaml,patches/<service>/*.yaml}
├── helmfile.yaml.gotmpl
├── scripts/
│   ├── materialize.sh               # fetch service deployment config and generate wrappers
│   ├── resolve-changeset.sh         # changeset manifest → exact SHAs and images
│   ├── changed-releases.sh          # which releases this commit affects
│   ├── validate.sh                  # checks on versions, images, secrets, prod rules
│   ├── promote.sh                   # copy versions from dev to prod
│   └── set-version.sh
├── k3s/                             # kept: local cluster preparation (up/down/prepare/e2e)
├── apps/e2e/                        # kept: Android + admin end-to-end tests
├── tests/api/                       # new: API-level integration tests
├── .cache/                          # materialize output (not committed)
└── .github/workflows/
```

---

## 6. Version model

### 6.1 Service catalog (static, rarely changes)
```yaml
# catalog/services.yaml
catalog:
  treetracker-api:
    repo: Greenstand/treetracker-api
    image: greenstand/treetracker-api
    namespace: treetracker-api
    overlays: { local: local, dev: development, preview: local, prod: production }
    migrationJob: database-migration-job
    buildContext: treetracker-api          # used in local source mode (submodule path)
  treetracker-field-data:
    repo: Greenstand/treetracker-field-data
    image: greenstand/treetracker-field-data
    namespace: field-data-api
    overlays: { local: local, dev: development, preview: local, prod: production }
    migrationJob: database-migration-job
    buildContext: treetracker-field-data
  # …
```

### 6.2 Environment versions (the single version record)
```yaml
# environments/prod.yaml
components: [migration-hook, drop-argo-annotations, drop-namespace, drop-k8s-wait-for]
services:
  treetracker-api:        { version: 1.34.1 }
  treetracker-field-data: { version: 1.15.0 }
  treetracker-wallet-api: { version: 1.42.2 }
  # …
platform:
  traefik:     { version: 43.3.1 }
  certManager: { version: v1.22.0 }
  keycloak:    { version: 7.4.1 }
  alloy:       { version: 1.17.0 }
```
```yaml
# environments/dev.yaml
components: [migration-hook, drop-argo-annotations, drop-namespace, drop-k8s-wait-for, strip-do-affinity]
services:
  treetracker-api: { version: 1.34.2 }
  # …
```

### 6.3 Ways to specify a version
| Form | Meaning | Allowed in |
|---|---|---|
| `version: 1.34.1` | Deployment config from tag `v1.34.1`, image `<image>:1.34.1` | local, dev, prod |
| `ref: <full SHA>` + `imageTag: sha-<short SHA>` | A specific commit (resolved from a changeset manifest) | changeset PRs, local, previews — **never prod** |
| `source: local` | Deployment config from the local submodule, image built locally as `dev-<short SHA>[-dirty]` | local only |

### 6.4 Who updates versions
| Environment | Who | How |
|---|---|---|
| dev | The service-CI bot (an org-level GitHub App) | After a successful release, it updates that service's `version` in `environments/dev.yaml` and commits directly (or opens an auto-merged PR) |
| prod | Maintainers | Run the promote workflow, or `scripts/promote.sh <services…>`: copies versions from dev → opens a PR → review and merge |
| Platform charts | Renovate + maintainers | Renovate opens a PR when a new chart version appears; merge to dev first, observe, then update prod |

### 6.5 Pre-merge checks (`scripts/validate.sh`)
- `version` must be an exact version number (no `latest`, ranges or branch names);
- git tag `v<version>` exists; image `<image>:<version>` exists (`docker manifest inspect` or `crane digest`);
- `prod.yaml` must not contain `ref`, `imageTag` or `source`;
- no plaintext `kind: Secret` anywhere in the umbrella repo;
- every service in `catalog` appears in at least one environment, and every service in an environment exists in `catalog`.

---

## 7. Release definitions (Helmfile)

### 7.1 Service wrappers: `scripts/materialize.sh`
For each service:
1. **Fetch the deployment config**:
   - `version` → shallow-clone `v<version>`, keeping only the `deployment/` directory;
   - `ref` → fetch that commit;
   - `source: local` → use the local submodule directly.

   Results go into `.cache/src/<service>@<ref>/` and are reused if present.
2. **Generate a wrapper** `.cache/wrap/<env>/<service>/kustomization.yaml`:
```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../../src/treetracker-api@v1.34.1/deployment/overlays/production
components:                                    # from `components` in environments/<env>.yaml
  - ../../../../components/migration-hook
  - ../../../../components/drop-argo-annotations
  - ../../../../components/drop-namespace
  - ../../../../components/drop-k8s-wait-for
images:
  - name: greenstand/treetracker-api
    newTag: "1.34.1"                          # sha-xxx / dev-xxx in changeset or local mode
patches: []                                    # temporary changeset patches (copied into this directory, then referenced)
```
3. Run `kustomize build` once as a sanity check; on failure, report which layer and which file caused it.

Global adjustments are done with Kustomize components (rather than Helmfile `jsonPatches`) for two reasons: **the behaviour is deterministic** (bulk patching by kind is Kustomize's strength), and **Plan K can reuse it unchanged**.

### 7.2 `helmfile.yaml.gotmpl`
```yaml
environments:
  local:   { values: [catalog/services.yaml, environments/local.yaml] }
  dev:     { values: [catalog/services.yaml, environments/dev.yaml] }
  preview: { values: [catalog/services.yaml, environments/dev.yaml] }   # plus a changeset overlay (see chapter 11)
  prod:    { values: [catalog/services.yaml, environments/prod.yaml] }
---
helmDefaults:
  wait: true            # wait for resources to become ready
  waitForJobs: true
  timeout: 600
  createNamespace: true
  historyMax: 10
  atomic: false         # don't auto-rollback on failure; keep the state for inspection; roll back via a revert PR (chapter 13)
  cleanupOnFail: true

repositories:
  - { name: traefik,     url: https://traefik.github.io/charts }
  - { name: jetstack,    url: https://charts.jetstack.io }
  - { name: codecentric, url: https://codecentric.github.io/helm-charts }
  - { name: grafana,     url: https://grafana.github.io/helm-charts }

releases:
  # ── Platform components ──
  - name: cert-manager
    namespace: cert-manager
    chart: jetstack/cert-manager
    version: {{ .Values.platform.certManager.version | quote }}    # keys without hyphens can be used directly in templates
    labels: { tier: platform }
    values: [platform/cert-manager/values.yaml, "platform/cert-manager/{{ .Environment.Name }}.yaml"]
  - name: traefik
    namespace: traefik
    chart: traefik/traefik
    version: {{ .Values.platform.traefik.version | quote }}
    labels: { tier: platform }
    needs: [cert-manager/cert-manager]
    values: [platform/traefik/values.yaml, "platform/traefik/{{ .Environment.Name }}.yaml"]
  - name: keycloak
    namespace: keycloak
    chart: codecentric/keycloakx
    version: {{ .Values.platform.keycloak.version | quote }}
    labels: { tier: platform }
    needs: [traefik/traefik]
    values: [platform/keycloak/values.yaml, "platform/keycloak/{{ .Environment.Name }}.yaml"]
  - name: routes
    namespace: gateway
    chart: ./platform/routes                     # plain YAML directory; Helmfile wraps it as a chart
    labels: { tier: platform }
    needs: [traefik/traefik]

  # ── Our own services ──
{{- range $name, $svc := .Values.services }}
  - name: {{ $name }}
    namespace: {{ $.Values.nsPrefix | default "" }}{{ (index $.Values.catalog $name).namespace }}
    chart: ./.cache/wrap/{{ $.Environment.Name }}/{{ $name }}   # wrapper generated by materialize
    labels: { tier: service, app: {{ $name }} }
    needs: [traefik/traefik]
{{- end }}
```
⚠️ The above shows the structure only: the top-level key of `catalog/services.yaml` must be distinct from the environment files (e.g. `catalog:` in the catalog and `services:` in the environment files), and the template joins the two by service name. The exact syntax will be settled during the phase-1 proof of concept.

### 7.3 Ordering
| Level | How it is guaranteed |
|---|---|
| Platform before services | `needs`: cert-manager → Traefik → Keycloak, routes → services |
| Database before services (local / dev) | The data release (PostgreSQL) is in each service's `needs` |
| Within a service: migration before the new version | The `migration-hook` component turns the migration Job into a `pre-install,pre-upgrade` hook (section 9.1) |
| Independent releases at the same level | Helmfile can run them in parallel |

---

## 8. Override mechanism
| Layer (low → high) | Where | Owner | Reaches prod? |
|---|---|---|---|
| Service base + environment overlay | Service repo (at the version tag) | Service owner | ✅ |
| Global components | `components/`, selected per environment file | Platform maintainers | ✅ |
| Platform chart values | chart defaults < `platform/<component>/values.yaml` < `platform/<component>/<env>.yaml` | Platform maintainers | ✅ |
| Temporary changeset overrides | `changesets/<name>/patches/<service>/`, `changesets/<name>/platform/<component>.yaml` | Author of the changeset PR | ❌ **never reaches prod** |
| Personal local overrides | `.local/` (gitignored) | Developer | ❌ |

Rules:
- **Replicas, resources, env vars, etc. are not duplicated in the umbrella repo**;
- In an emergency a temporary override may be added under `environments/prod-overrides/`; it **must state a reason and an expiry date**, and later be moved back to the service repo. Expired overrides automatically open an issue as a reminder;
- Every PR gets a "diff of the final rendered result" (`helmfile diff`) posted, so reviewers review the final effect rather than a pile of patch files.

---

## 9. Key details (known pitfalls)

### 9.1 Migration Job: Argo `PostSync` → Helm hook
Each service's migration Job currently carries `argocd.argoproj.io/hook: PostSync` (**deploy first, migrate afterwards**) **[verified]**. The `migration-hook` component changes it to:
```yaml
metadata:
  annotations:
    helm.sh/hook: pre-install,pre-upgrade
    helm.sh/hook-delete-policy: before-hook-creation
```
Effect: **delete the old Job → run the new migration and wait for success → then update the Deployment**. If the migration fails, the upgrade stops and the old version keeps running.
⚠️ **The order changes from "after deploy" to "before deploy"**: migrations must be backward compatible, so the old code keeps working on the new schema (add columns, don't drop them). Confirm this for each service before going live.

### 9.2 Namespace objects
Most services' base includes a `Namespace` object **[verified]**. If it were part of a Helm release, **uninstalling the release would delete the whole namespace**. The `drop-namespace` component removes it; namespaces are created via `createNamespace: true` instead (Helm does not treat them as release resources).

### 9.3 Duplicated cluster-scoped RBAC: `k8s-wait-for`
treetracker-api, treetracker-field-data and treetracker-wallet-api **all define a ClusterRole and ClusterRoleBinding with the same name, `k8s-wait-for`** **[verified]**:
- Under Helm, the second release would **fail to install** because "this resource already belongs to another release";
- The current setup is already buggy: the three ClusterRoleBindings share one name and each binds only its own namespace's ServiceAccount, so **whichever syncs last overwrites the others**;
- And nothing in the repos appears to use it (no `k8s-wait-for` initContainer was found).

Handling: remove it with the `drop-k8s-wait-for` component; once confirmed unused, delete it from the service repos.

### 9.4 Ambassador Mappings and the gateway switch
Each service ships its own `getambassador.io` Mappings. Two phases:

| Phase | Gateway | Routing |
|---|---|---|
| A (transition) | Emissary 3.12 (same as today's local setup), as a platform release | The services' own Mappings work unchanged |
| B (target) | Traefik + Gateway API | The `drop-ambassador-mappings` component removes Mappings; routes are centralised in `platform/routes/` (the 33 Mappings are converted to HTTPRoutes by a script, and **every route must explicitly set `URLRewrite` to strip the prefix**) |

### 9.5 SealedSecrets and preview environments
A SealedSecret is bound to "namespace + name" by default. A preview environment that adds a namespace prefix **cannot decrypt it**. So previews use the `local` overlay (plain test Secrets pointing at the `treetracker-local-*` AWS resources), plus the `preview` component.

The new dev cluster (single-node k3s) must **import the old dev's sealed-secrets private key** so that the existing development overlays can be decrypted (the key is stored encrypted offline, never in Git).

### 9.6 Handing existing resources over to Helm
Helm only manages resources carrying its ownership metadata. Before taking over existing resources, add:
```text
label       app.kubernetes.io/managed-by=Helm
annotation  meta.helm.sh/release-name=<release>
annotation  meta.helm.sh/release-namespace=<namespace>
```
`scripts/adopt.sh <env> <service>` does this in bulk: it renders the release's resource list and labels/annotates each one. **Rehearse on dev first.**

### 9.7 Existing Helm releases
Production already has 6 Helm releases (Airflow, Ambassador, botkube, the Loki stack, metrics-server, the Prometheus stack), all on old versions **[verified]**. Per the S1 cleanup plan, **these are not migrated into the new system; they are retired** (Airflow → CronJobs, monitoring → Grafana Cloud, Ambassador → Traefik, metrics-server → the one built into DOKS).

---

## 10. CI/CD workflows

### 10.1 Service repos (an org-level reusable workflow; each of the 17 repos only needs a few lines to call it)
| Trigger | What it does |
|---|---|
| PR | lint, unit tests, db-migrate tests → build and push `ghcr.io/greenstand/<service>:sha-<short SHA>` → Trivy scan |
| Merge to main | semantic-release → tag `vX.Y.Z` + image `X.Y.Z` → bot updates the umbrella's `environments/dev.yaml` |
| Removed | The old `deploy-prod` / `deploy-test` workflows (now handled by the umbrella); the direct pushes of wallet-api and query-api are dropped too |

### 10.2 Umbrella repo
| Workflow | Trigger | What it does |
|---|---|---|
| `validate.yml` | Every PR | `validate.sh`; `helmfile -e <env> template` (renders cleanly); changeset manifests resolve |
| `diff.yml` | PRs touching `environments/**`, `platform/**`, `components/**` | `helmfile diff` for the affected environments, posted as a PR comment |
| `integration.yml` (reusable) | Promote PRs, changeset PRs, nightly | Brings up the full system in k3d with **this exact set of versions** → API integration tests; Android e2e when needed |
| `deploy.yml` | Push to main (changes in environments/platform/components), manual | `changed-releases.sh` finds affected releases → `helmfile -e <env> apply -l …` → smoke tests → deployment summary |
| `promote.yml` | Manual (select services) | `promote.sh` → opens a promote PR |
| `changeset.yml` | Comment commands `/e2e`, `/preview`, `/refresh` on a changeset PR; PR closed | Resolve → deploy to target → test → post results; clean up previews on close |
| `drift.yml` | Nightly | `helmfile -e prod diff --detailed-exitcode`, same for dev; open an issue on any difference |
| Renovate | Weekly | Upgrade PRs for platform charts, GitHub Actions and tool versions |

### 10.3 Protecting production deployments
- `environments/prod.yaml`, `platform/**/prod.yaml` and `components/**` have CODEOWNERS; **maintainer review is required**;
- The deploy job uses the GitHub Environment `prod` (main branch only; an extra manual approval can be added); platform components use a separate Environment `prod-platform` with stricter approval;
- Deployments to the same environment are serialised (`concurrency`).

---

## 11. Changeset PRs

### 11.1 Changeset manifest
```yaml
# changesets/add-tree-species/changeset.yaml
base: dev
services:
  treetracker-api:          { pr: 123 }
  treetracker-admin-client: { pr: 45 }
  treetracker-field-data:   { version: 1.15.1 }
  images-api:               { branch: feat/resize }
android: { pr: 678 }
targets: [ci-e2e]                    # ci-e2e | preview
```

### 11.2 Resolution and deployment
```bash
./scripts/resolve-changeset.sh changesets/add-tree-species > .build/changeset-values.yaml
#  pr/branch → latest commit SHA; confirm the PR CI pushed an sha-<short SHA> image (build it if missing)
#  output: nsPrefix (for previews) + ref / imageTag of the overridden services
./scripts/materialize.sh preview .build/changeset-values.yaml
helmfile -e preview --state-values-file .build/changeset-values.yaml apply      # ⚠️ check flags against the Helmfile docs
```
Services not overridden keep their dev version; overridden ones are replaced with the PR builds. The PR comment shows the "effective manifest" (source, SHA, image and status of each service) plus test results.

### 11.3 Targets
| Target | Environment | Notes |
|---|---|---|
| Ephemeral CI cluster | k3d, deleted after the run | Default target; fully isolated |
| Local | The developer's k3d | Same manifest; any service can be switched to `source: local` |
| dev preview | A separate set of namespaces in the dev cluster + hostname `cs-<name>.dev.treetracker.org` + **its own database** (created from the seed template) | Maintainers only; **at most 1 at a time** (dev is a single 8 GB machine); cleaned up automatically when the PR closes or expires |

### 11.4 Security
- PRs from forks: built and tested only in the ephemeral CI cluster, **with no secrets and no deployment to dev**; never use `pull_request_target` to build fork code;
- Changeset overrides never reach prod (rendering prod never reads `changesets/`).

### 11.5 Turning a changeset PR into a release PR
Once the service PRs are merged in order and released → the bot replaces `pr: 123` with `version: 1.35.0` in the manifest → the same PR becomes a change to `environments/dev.yaml` (or prod) → tests run again (this time on the official release images) → merge and deploy.

### 11.6 Team rules for cross-repo changes (add to CONTRIBUTING)
One changeset PR per cross-service change; agree on the interface first; every service PR must be compatible on its own; split incompatible changes into "expand first, contract later"; merge providers before consumers; mark breaking changes with `BREAKING CHANGE`; give removals of old interfaces a deadline.

---

## 12. Local development
`k3s/up.sh` keeps the job of "preparing the local cluster"; deploying services moves to Helmfile:

| Step | New approach |
|---|---|
| Tool checks, create k3d, fix kubeconfig, wait for the API | Kept |
| Create Secrets from the local AWS profile, seed the admin user, nextgen baseline schema | Kept (local test data) |
| The 8 `step_<service>` functions | Removed; replaced by `helmfile -e local apply` |
| Source mode | `SOURCE=treetracker-api,treetracker-field-data ./k3s/up.sh`: these services are built from `buildContext` as `dev-<short SHA>[-dirty]`, imported with `k3d image import`, and their wrappers point at the local submodule |
| Update a single service | `./scripts/local.sh rebuild treetracker-api` → build, import, `helmfile -e local apply -l app=treetracker-api` |
| `down.sh` | Namespace list read from `catalog`; keep the "only delete `k3d-*` contexts" guard and tighten the `ENV=ci` exception |
| Database image | Upgrade `postgis/postgis:15-3.4` to `17-3.5`, matching dev and prod |

If "update on save" is wanted later, add Tilt (reads Kustomize, builds and swaps images automatically).

---

## 13. Rollback and incident handling
| Situation | Action |
|---|---|
| Normal rollback | Revert the corresponding umbrella PR → CI redeploys the old version |
| Emergency rollback | `helm rollback <release> <revision> -n <ns>` (release history exists), **then immediately open a revert PR** so Git matches the cluster |
| Release stuck in `pending-upgrade` / `failed` | Runbook: inspect with `helm history` → roll back to the latest `deployed` revision → fix and redeploy |
| Migration hook fails | The upgrade stops automatically and the old version keeps running; fix the migration and cut a new release |
| Partial failure (multi-service release) | CI notifies on failure; successful releases are left alone; after the fix, rerun `deploy.yml` or revert the whole PR |

---

## 14. Drift detection
- Nightly: `helmfile -e prod diff --detailed-exitcode` (exit code 2 when there are differences), same for dev;
- Also check that the images actually running in the cluster equal the versions in `environments/<env>.yaml`;
- Open an issue with the diff on any difference; **if a release shows a diff every day**, its rendering is non-deterministic or a controller is rewriting fields, and it needs fixing.

---

## 15. Security and credentials
| Item | Approach |
|---|---|
| CI access to the cluster | Two dedicated ServiceAccounts: `deployer-apps` (permissions in application namespaces) and `deployer-platform` (cluster-wide, for CRDs and platform components). Tokens are stored in the matching GitHub Environments and rotated regularly. **Never generate kubeconfigs from a DO API token** |
| Bot changes to the umbrella repo | An org-level GitHub App with contents and pull-requests permissions on the umbrella repo only |
| Secrets | Service secrets are SealedSecrets in the service repos; local and previews use test credentials; no plaintext in the umbrella repo |
| Public repo | Publishing business-service versions is low risk. ⚠️ Platform component versions would also be public (decision 3 in chapter 17) |
| Default local credentials | Confirm the default local admin password in `k3s/up.sh` is not used by any real environment |
| AWS access for static sites | GitHub OIDC → one IAM role per environment, allowed only to write the listed buckets and invalidate the listed CloudFront distributions; replaces the long-lived personal AWS keys used by today's frontend deploy workflows (chapter 19) |

---

## 16. Migrating from the current state

### Phase 0: prerequisites (1–2 weeks, can run in parallel)
- [ ] Merge the `overlays/local` and related changes from each service's `k3s` branch into main;
- [ ] Point the `treetracker-wallet-app` submodule at the Greenstand org;
- [ ] Move service CI to the org-level reusable workflow: PRs push `sha-` images to GHCR, main cuts releases;
- [ ] Find the new publishing location of the sealed-secrets chart;
- [ ] Confirm nobody uses the `k8s-wait-for` RBAC in the three services;
- [ ] Static sites: frontend CI attaches per-environment bundles to each GitHub Release and publishes an nginx image; create the OIDC IAM roles for the frontend buckets (chapter 19).

### Phase 1: local (about 1 week)
- [ ] Create `catalog/`, `environments/local.yaml`, `components/`, `helmfile.yaml.gotmpl`, `materialize.sh`;
- [ ] Switch service deployment in `up.sh` to Helmfile (platform: Emissary first, phase A);
- [ ] Pass e2e `03_capture_setup` locally;
- [ ] Get source mode and mixed mode working.

### Phase 2: CI (about 1 week)
- [ ] `validate.yml`, `diff.yml`, `integration.yml` (k3d + API integration tests);
- [ ] `changeset.yml` (the `ci-e2e` target only at first);
- [ ] Extend the Android e2e from "signup only" to "capture → verify" (nightly + manual).

### Phase 3: new dev (single-node k3s, fra1; about 1–2 weeks)
- [ ] Build the machine per the dev plan; import the sealed-secrets key; **do not install Argo CD**;
- [ ] `environments/dev.yaml` + `deploy.yml`; the service-CI bot starts updating dev versions;
- [ ] Switch the platform to Traefik (phase B) + cert-manager; centralise routes in `platform/routes/`;
- [ ] dev previews (wildcard DNS and certificate, one database per preview);
- [ ] Decommission the old dev and test clusters.

### Phase 4: production (service by service, about 2–3 weeks)
1. Do the S1 cleanup first: one version per service; retire Airflow, the monitoring stack, RabbitMQ, pgpool and botkube;
2. Create `environments/prod.yaml`: the initial versions are **generated from the images actually running in the cluster** (wallet-api's and query-api's versions are not in Git);
3. For each service:
   1. Disable auto-sync for that app in Argo CD;
   2. Run `adopt.sh` to add Helm ownership metadata to the existing resources;
   3. `helmfile -e prod diff -l app=<service>` and confirm the diff only contains expected changes (annotations, removed Namespace, etc.);
   4. `apply`;
   5. **Before deleting the Argo CD Application, remove its finalizer or delete it non-cascading**;
4. Platform: install Traefik alongside, verify routing, then switch DNS; keep Ambassador for 1–2 weeks before removing it;
5. Once everything is taken over, uninstall Argo CD and remove the `/argocd/` route; delete the old deploy workflows from the service repos.

### Phase 5: ongoing
Promote gate (integration tests + green nightly Android e2e + review), nightly drift checks, quarterly restore drills, Renovate upgrades, service consolidation.

---

## 17. Open decisions
1. **Plan H or Plan K in the end**: both share the version model, changeset PRs, CI and migration steps; the differences are in chapter 18.
2. **`atomic`**: automatic rollback on failure (convenient), or keep the state for manual handling (this document's default).
3. **Keep platform component versions and values in the public umbrella repo, or in a private repo**: public is simplest (these versions can often be inferred anyway, e.g. from HTTP response headers) but requires staying current with upgrades; private is more discreet but means maintaining two repos.
4. **When to switch gateways**: how long phase A (Emissary) lasts; whether Traefik + HTTPRoutes go straight onto the new dev, or are validated locally first.
5. **The multiple variants of wallet-api, web-map-client and tile-server**: which to keep; converge during the S1 cleanup.
6. **Preview environments**: whether they are needed (or the ephemeral CI cluster is enough); whether to upgrade the dev machine to 16 GB to support them.
7. **Static sites**: when to move the frontends to runtime config ("build once, deploy anywhere"); whether to use versioned S3 prefixes + CloudFront origin path for instant switch/rollback (chapter 19).

---

## 18. Differences from Plan K (Kustomize + kapp)

| | Plan H (this document) | Plan K |
|---|---|---|
| Unit of deployment | Helm release (history, `helm rollback`) | kapp app (deployment records, no rollback command) |
| Our own services | Kustomize wrapper → **chartify** → release | Kustomize wrapper → kapp |
| Third-party charts | **Native Helm** (hooks and `lookup` work normally) | Rendered via `helmCharts` (the charts checked so far are all fine) |
| Migrate before deploy | Helm hook (the `migration-hook` component adds Helm annotations) | kapp change group / rule (the component adds kapp annotations) |
| Deleting removed resources | Per release | Per app |
| Diff preview | helm-diff plugin | Built into kapp |
| Fields rewritten by controllers | May show spurious diffs | Rebase rules |
| Taking over existing resources | Add Helm ownership metadata (`adopt.sh`) | First deploy with the "force take ownership" flag |
| Tools | helmfile, helm, helm-diff, kustomize | kustomize, helm (rendering only), kapp |
| Familiarity | Widely known | Few people know kapp |

**Shared parts** (needed whichever plan is chosen): the catalog and environment version files, the global Kustomize components, materialize (fetch config + generate wrappers), changeset PRs, CI workflows, local development, security and migration steps. So **the shared parts can be built first**, and the final layer (Helmfile or kapp) can be decided during the phase-1 proof of concept.

---

## 19. Non-Kubernetes apps: static sites and mobile

### 19.1 Current state (example: treetracker-admin-client) [verified]
- Create React App; config (API URLs etc.) is **baked in at build time** from `.env.<env>` files, so each environment needs its own build.
- Deploy = `aws s3 sync build s3://<bucket> --delete` + CloudFront invalidation of `/*`.
- **Channel × environment**: master, freetown, beta and alpha × dev and prod = 8 bucket/distribution pairs, looked up from GitHub secret names.
- Pushing to a release branch cuts a release and auto-deploys dev; prod is a manual workflow that **rebuilds from the tag at deploy time**.
- Uses long-lived personal AWS access keys.
- Other static sites exist too (wallet frontends, other admin variants), all on CloudFront.

### 19.2 App types in the catalog
The umbrella stays the single record of versions for **every** deployable; the catalog marks each app's type, and each type has its own deployer:

| Type | Examples | Deployer |
|---|---|---|
| `k8s` | treetracker-api, field-data, … | Helmfile release (chapters 7–9) |
| `static` | admin-client (one catalog entry per channel), wallet frontends | Helmfile release = anchor chart + `postsync` hook (19.4) |
| `mobile` | Android app | **Version recorded only**, used to pick the APK for integration/e2e tests; publishing stays with the app stores |

```yaml
# catalog/services.yaml
catalog:
  admin-client:
    type: static
    repo: Greenstand/treetracker-admin-client
    artifact: admin-client-{version}-{buildEnv}.tgz      # attached to the GitHub Release
    targets:
      dev:  { buildEnv: dev,  bucket: <dev bucket>,  distribution: <dev distribution id> }
      prod: { buildEnv: prod, bucket: <prod bucket>, distribution: <prod distribution id> }
    localImage: greenstand/treetracker-admin-client       # nginx image for local / CI / previews
  admin-client-freetown:
    type: static
    repo: Greenstand/treetracker-admin-client
    # … same shape, freetown buckets/distributions
```
```yaml
# versions/prod.yaml — static apps sit next to the services
services:
  treetracker-api:       { version: 1.34.1 }
  admin-client:          { version: 1.108.0 }
  admin-client-freetown: { version: 1.20.1-freetown.1 }
```

### 19.3 Build model
| Option | How | Status |
|---|---|---|
| A. Rebuild at deploy (today) | Deploy workflow rebuilds from the tag | Replaced: what ships may differ from what was tested |
| **B. Build all environments at release** | Frontend CI builds `…-dev.tgz`, `…-prod.tgz`, … once per release and attaches them to the GitHub Release; deploys only download and sync. **No app code change** | **Phase 0** |
| C. Build once + runtime config | The app loads `/config.json` (or `window.__ENV`) at startup; the deploy writes it per environment. One bundle for every environment, ideal for previews and changesets | Long-term (needs a small app change) |

The frontend CI also publishes an nginx image of the build, used in local / CI / previews.

### 19.4 Deploying with Helmfile + a `postsync` hook
In the `dev` and `prod` profiles, each static app is a release built from a tiny **anchor chart** (one ConfigMap holding the app name and version) plus a Helmfile hook that runs **on the CI runner**:
```yaml
# helmfile.yaml.gotmpl (generated only for profiles whose static target is S3)
  - name: admin-client
    namespace: static-sites
    chart: ./charts/static-anchor
    values: [{ app: admin-client, version: "1.108.0" }]
    labels: { tier: static, app: admin-client }
    needs: [treetracker-admin-api/treetracker-admin-api]   # backends it calls go first
    hooks:
      - events: ["postsync"]
        showlogs: true
        command: ./scripts/deploy-static.sh
        args: ["admin-client", "{{ .Environment.Name }}", "1.108.0"]
```
- `helmfile apply` only syncs releases with a diff; the anchor ConfigMap contains the version, so **the hook runs only when the version changes**.
- `scripts/deploy-static.sh <app> <env> <version>`:
  1. refuses to run outside CI or without the environment's OIDC role (so `helmfile -e local apply` on a laptop can never touch S3);
  2. downloads `<app>-<version>-<buildEnv>.tgz` from the GitHub Release and verifies its checksum;
  3. uploads hashed assets first (`Cache-Control: immutable`), then `index.html` last (`no-cache`), so users never get an `index.html` that references files not yet uploaded;
  4. writes `version.json` to the bucket;
  5. invalidates CloudFront.
- AWS credentials come from a GitHub OIDC step in the deploy job (IAM role per environment, limited to the listed buckets and distributions).
- In the `local`, `ci` and `preview` profiles the same catalog entry is rendered as an **nginx release** (the `localImage`, served behind the gateway at `/`), so static apps take part in local runs, changeset PRs and e2e like any other service.

**Alternative considered**: a Helm hook Job inside the cluster (`post-install,post-upgrade,post-rollback`) running aws-cli. It would make `helm rollback` redeploy the frontend, but it needs long-lived AWS keys inside the cluster (DOKS has no IRSA-style pod identity) and couples frontend deploys to cluster health. Not chosen.

### 19.5 Rollback and drift
- **Rollback**: revert the umbrella PR → `helmfile apply` → the hook re-syncs the previous version (the standard rollback path; `helm rollback` does not run Helmfile hooks).
- **Optional instant switch**: keep each version under `releases/<version>/` in the bucket and point the CloudFront origin path at the current one; deploy and rollback become a single origin-path change.
- **Drift**: the nightly job compares the bucket's `version.json` with the version set.

### 19.6 Changeset PRs and static apps
A changeset can swap a static app to a PR build: CI builds the nginx image from the PR's SHA and deploys it to the ephemeral cluster or the preview, like any `k8s` service. S3 is only touched by the `dev` and `prod` profiles.

---

## Appendix A: Common commands
```bash
# Local
./k3s/up.sh                                           # create cluster + test data + helmfile -e local apply
SOURCE=treetracker-api ./k3s/up.sh                    # use local source for treetracker-api
helmfile -e local apply -l app=treetracker-api        # update a single service

# Preview and deploy
./scripts/materialize.sh prod && helmfile -e prod diff
helmfile -e prod apply -l app=treetracker-api
helmfile -e prod diff --detailed-exitcode             # drift check (exit code 2 = differences)

# Changesets
./scripts/resolve-changeset.sh changesets/<name> > .build/cs.yaml
helmfile -e preview --state-values-file .build/cs.yaml apply

# Releases
helm list -A
helm history treetracker-api -n treetracker-api
helm rollback treetracker-api <revision> -n treetracker-api    # emergencies only; follow with a revert PR
```

## Appendix B: Facts verified while writing this proposal
- All 16 submodule commits pinned on upstream main are reachable on their remotes; `treetracker-wallet-app` points at a personal fork.
- `up.sh` / `down.sh` match upstream; `prepare.sh` switches submodules to the `k3s` branch.
- Production versions: treetracker-api 1.34.1, field-data 1.15.0, admin-api 2.25.5, images-api 1.0.6, bulk-pack-consumer 1.3.3 (Git overlays match the cluster); wallet-api and query-api are pushed directly by CI with no record in Git.
- Image versions `X.Y.Z` correspond one-to-one with git tags `vX.Y.Z` (5 services sampled).
- Migration Jobs and the `k8s-wait-for` RBAC use Argo `PostSync` hooks; three services define same-named cluster-scoped `k8s-wait-for` resources.
- Production has 6 existing Helm releases for platform components (all to be retired or replaced, see 9.7).
- Argo CD (16 apps in prod) uses about 0.065 cores and 585 MB of memory — removing it is about simplicity and maintenance, not resources.
- Chart checks: hooks, `lookup` and random generation in Traefik 43.3.1, cert-manager v1.22.0, keycloakx 7.4.1 and Alloy 1.17.0 are summarised in chapter 3; the old sealed-secrets chart repo URL returns 404.

## Appendix C: Refinement — version sets × deployment profiles

A refinement of chapters 5–8 that came out of review: split `environments/<env>.yaml` into two independent axes, and compose them per Helmfile environment.

| Axis | Answers | Files | Owner |
|---|---|---|---|
| **Version set** | Which service and chart versions | `versions/dev.yaml`, `versions/prod.yaml` (+ a changeset overlay) | dev: bot; prod: promote PR |
| **Profile** | Where and how to deploy: which global components, which service overlay, namespace prefix, which platform values file | `profiles/local.yaml`, `ci.yaml`, `dev.yaml`, `preview.yaml`, `prod.yaml` | Platform maintainers |

```yaml
# helmfile.yaml.gotmpl
environments:
  local:      { values: [catalog/services.yaml, versions/dev.yaml,  profiles/local.yaml] }
  local-prod: { values: [catalog/services.yaml, versions/prod.yaml, profiles/local.yaml] }  # reproduce prod locally
  ci:         { values: [catalog/services.yaml, versions/dev.yaml,  profiles/ci.yaml] }    # + changeset overlay
  ci-prod:    { values: [catalog/services.yaml, versions/prod.yaml, profiles/ci.yaml] }    # pre-release check for promote PRs
  dev:        { values: [catalog/services.yaml, versions/dev.yaml,  profiles/dev.yaml] }
  preview:    { values: [catalog/services.yaml, versions/dev.yaml,  profiles/preview.yaml] }
  prod:       { values: [catalog/services.yaml, versions/prod.yaml, profiles/prod.yaml] }
```

- Versions are written once: local, ci and preview inherit `versions/dev.yaml`; prod never inherits dev.
- Extra overlays (changeset, personal local overrides) are added with `--state-values-file`; prod deployments must not use it.
- **Merge rules**: maps are deep-merged, but **lists are replaced, not appended**. Anything that should be additive across layers (e.g. `components`) is written as a map (`components: { strip-do-affinity: true }`) and turned into a list in the template.
- Guardrails (`validate.sh`): version sets contain only versions; profiles contain no versions and no service config (replicas, resources, env); the `prod` environment may only combine `versions/prod.yaml` with `profiles/prod.yaml`.
- To see the merged result: `helmfile -e <env> build` (state and values), `helmfile -e <env> template` (manifests), `helmfile -e <env> diff` (against the cluster).
