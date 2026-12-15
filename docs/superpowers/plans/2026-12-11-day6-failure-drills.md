# Day 6 — Failure drills, postmortems and KEDA: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The author breaks the running saga on kind three times, on purpose, and writes up each incident. The three drills:
- a payment outage, shipped as a Git commit;
- a bad rollout of an `orders` image whose readiness fails, undone with `git revert` through Argo CD;
- the loss of a worker node.

Each drill leaves timestamped evidence. An agent drafts a postmortem from that evidence, and the author reviews it and makes it theirs. KEDA also scales `payments` on its NATS consumer lag, and the author watches it happen.

**Architecture:** Since day 4, Argo CD owns the services and self-heals, so every break and every fix goes through Git. The drills run on the branch `day6/drills`, which Argo CD tracks through `ARGOCD_REVISION`, and the break and revert commits stay in the PR's history as evidence. Agents build the tooling (Tasks 1–2) and the tour (Task 3). The author runs the drills (Task 4). An agent drafts the postmortems from the evidence (Task 5).
- **Drill tooling:**
  - `scripts/drill-image.sh` builds the checked-out code and loads it into kind under a `drill-<sha>` tag;
  - `scripts/drill-evidence.sh` snapshots the cluster, the alerts and the emails into `docs/evidence/drills/<drill>/`;
  - a new alert `SagaRolloutStuck` makes a stalled rollout page the same way the saga alerts do.
- **KEDA:**
  - installed by the shared bootstrap like the other platform charts;
  - one `ScaledObject` for `payments`, rendered by the generic chart, with a `nats-jetstream` trigger on stream `INVENTORY`, consumer `payments`.

**Tech Stack:** Argo CD (day 4), kube-prometheus-stack and Alertmanager → Mailpit (day 3), KEDA (helm chart `kedacore/keda`), kind, promtool, Go (drill bug only, written by the author).

**Spec:** `docs/superpowers/specs/2026-11-12-k8s-portfolio-design.md` (§7 day 6, §8 failure drills, §9 postmortems in the README)

## Global Constraints

- Everything in the repo is in **English**.
- **Drills run on kind only** (context `kind-order-saga`). Nothing in this plan touches GCP.
- **Git is the only way to change the workload.** Argo CD self-heals, so a drill never runs `helm upgrade` or `kubectl edit` on an Argo CD-managed object. The day-3 tour's `helm upgrade payments ... PAYMENT_FAILURE_RATE=1` no longer works and the day-6 tour says why. The exceptions are a `rollout restart` and Argo CD's hard-refresh annotation, which are not in Git (ADR 0010).
- **Branch:** the drills commit and push to `day6/drills` only, with `ARGOCD_REVISION=day6/drills make local-up`. No push to `main`. After the drills, every file a drill touched is back to its `main` content, and `git diff main -- deploy/local/values internal/orders` shows only Task 2's KEDA change to `payments.yaml`.
- **Drill images never leave the laptop.** A `drill-<sha>` tag is built locally, loaded with `kind load`, and never pushed to GHCR. CI's release workflow is not dispatched.
- **Alert routing:** an alert reaches Mailpit only with label `team: saga` (Alertmanager route in `deploy/local/values/kube-prometheus-stack.yaml`). `SagaRolloutStuck` carries `team: saga` and `severity: warning`.
- **Rollouts:** `charts/service` sets `progressDeadlineSeconds` from `.Values.progressDeadlineSeconds`, default **180**. Only `orders` has 2 replicas, so a stalled `orders` rollout keeps both old pods serving: maxUnavailable 25 % of 2 rounds down to 0.
- **KEDA:**
  - Chart `kedacore/keda`, the current stable version, pinned exactly as `KEDA_CHART_VERSION` in `deploy/local/versions.env` with its app version in the comment. Its images are the chart defaults, as for the other charts.
  - Namespace `keda`, Pod Security `restricted`, with the v1.37 labels used in `deploy/local/platform/namespaces.yaml`.
  - The `ScaledObject` for `payments`:
    - `minReplicaCount: 1`, `maxReplicaCount: 3`, `pollingInterval: 10`, `cooldownPeriod: 60`;
    - trigger `nats-jetstream` with `natsServerMonitoringEndpoint: nats.platform.svc.cluster.local:8222`, `account: "$G"`, `stream: INVENTORY`, `consumer: payments`, `lagThreshold: "10"`.
  - When the chart renders a ScaledObject it omits `spec.replicas` from the Deployment, so the HPA owns it and Argo CD shows no diff.
- **NetworkPolicies:** KEDA gets the same shape as `argocd`: default-deny ingress, allow same namespace, plus what the API server needs to reach its metrics API server and admission webhook. `nats-ingress` in `platform` admits `keda` on TCP 8222 only. `make policy-test` gains a probe for each.
- **Postmortems:** `docs/postmortems/NNNN-<title>.md`, following `docs/postmortems/TEMPLATE.md`. The sections are Summary, Impact, Timeline (UTC), Detection, Root cause, Resolution, What went well / badly, Follow-ups. Every time and number in a draft comes from `docs/evidence/drills/<drill>/` or `git log`, never invented. Anything missing is written `TODO(author)`.
- **Unchanged checks:** after every task,
  - `make local-up` stays idempotent;
  - `make local-smoke` prints `SMOKE OK`, `make obs-check` `OBS OK`, `make policy-test` `POLICY OK`, `make chart-test` `CHART OK` and `make rules-test` passes;
  - `make lint` reports 0 issues and `go test -race ./...` passes;
  - `make diagrams-check` passes;
  - the CI tag bump still edits only the `image.tag` lines.

## Review Focus

1. **A drill leaves `main` broken after merge.** If the revert is forgotten, `PAYMENT_FAILURE_RATE: "1"` or a `drill-<sha>` tag (an image that exists on no registry) lands on `main`. Task 3's tour ends each drill with a `git diff main` check, and Task 4's checklist runs it before the PR.
2. **The rollback does not roll back.** Reverting only the tag commit leaves the bug in the code, and the next real release ships it. Reverting only the bug commit leaves values pointing at `drill-<sha>`. The tour reverts both commits, newest first, in one push.
3. **KEDA fights Argo CD over `replicas`.** If the Deployment still sets `spec.replicas`, Argo CD self-heal and the HPA flip the count back and forth. Task 2's chart test asserts that `replicas` is absent when KEDA is on, and the kind check watches `svc-payments` stay Synced while it scales.
4. **KEDA cannot read the lag,** because a NetworkPolicy blocks it from NATS monitoring or the `$G` account name is wrong. The ScaledObject then reports `Ready=False` and nothing scales, which looks like "no load". Task 2 checks `kubectl get scaledobject` READY/ACTIVE and the KEDA operator log on kind, and the tour says where to look.
5. **Evidence is useless for the postmortem.** Timestamps in mixed time zones, or a snapshot taken after recovery only. `drill-evidence.sh` prints UTC on every file and is run twice per drill (`PHASE=during` and `PHASE=after`). Task 5 refuses to invent what is not there.

---

## File Structure

```
charts/service/values.yaml                  # + progressDeadlineSeconds: 180, + keda: {enabled: false, ...}
charts/service/templates/deployment.yaml    # progressDeadlineSeconds; omit replicas when keda.enabled
charts/service/templates/scaledobject.yaml  # new
charts/saga-observability/rules/saga.rules.yaml       # + SagaRolloutStuck
charts/saga-observability/rules/saga.rules.test.yaml  # + its tests
deploy/local/versions.env                   # + KEDA_CHART_VERSION
deploy/local/platform/namespaces.yaml       # + keda
deploy/local/policies/keda.yaml             # new; + listed in deploy/local/policies/kustomization.yaml
deploy/local/policies/platform.yaml         # nats-ingress admits keda on 8222
deploy/local/values/keda.yaml               # new: restricted securityContext etc.
deploy/local/values/payments.yaml           # keda.enabled: true + trigger values
scripts/lib/cluster.sh                      # + install_keda (local-up and gcp-up)
scripts/drill-image.sh  scripts/drill-evidence.sh
scripts/policy-test.sh  scripts/chart-test.sh  Makefile
docs/adr/0012-keda-autoscaling-on-nats-lag.md
docs/postmortems/TEMPLATE.md
docs/day6-tour.md  README.md  docs/backlog.md  docs/technical_glossary.md  docs/architecture-diagrams.md
docs/evidence/drills/<drill>/               # filled by the author in Task 4
docs/postmortems/0001-payment-outage.md  0002-bad-rollout.md  0003-node-loss.md   # Task 5
```

---

### Task 1: Drill tooling and rollout detection

**Files:**
- Modify: `charts/service/values.yaml`, `charts/service/templates/deployment.yaml`, `scripts/chart-test.sh`
- Modify: `charts/saga-observability/rules/saga.rules.yaml`, `charts/saga-observability/rules/saga.rules.test.yaml`
- Create: `scripts/drill-image.sh`, `scripts/drill-evidence.sh`, `docs/postmortems/TEMPLATE.md`
- Modify: `Makefile` (targets `drill-image`, `drill-evidence`)

**Interfaces:**
- Produces:
  - `make drill-image SVC=<service>`: requires a clean working tree. It builds the checked-out code for `<service>` as `ghcr.io/jmmorell/k8s-order-saga/<service>:drill-<short-sha>`, runs `kind load` on it, and rewrites `image.tag` in `deploy/local/values/<service>.yaml` to that tag. It does not commit. It prints the tag and the `git add`/`commit`/`push` lines to run next.
  - `make drill-evidence DRILL=<name> PHASE=<during|after>`: writes `docs/evidence/drills/<name>/<phase>-*.txt`.
  - Alert `SagaRolloutStuck`.

- [ ] **Step 1: Chart test first.** Extend `scripts/chart-test.sh`:
  - `helm template charts/service -f deploy/local/values/orders.yaml` renders `progressDeadlineSeconds: 180`;
  - `--set progressDeadlineSeconds=60` renders 60.

  Run `make chart-test` and expect FAIL.
- [ ] **Step 2: Implement the chart value.** Add `progressDeadlineSeconds: 180` to `charts/service/values.yaml` with a one-line comment: Argo CD and `SagaRolloutStuck` see a stalled rollout after this. Render it in `deployment.yaml`. Expect `make chart-test` → `CHART OK`.
- [ ] **Step 3: Rule tests first.** Add to `saga.rules.test.yaml`:
  - `kube_deployment_status_condition{namespace="shop",deployment="orders",condition="Progressing",status="false"} = 1` for 3m fires `SagaRolloutStuck` with `deployment="orders"`, `severity="warning"`, `team="saga"`;
  - the same series at 0 is silent;
  - a namespace other than `shop` is silent.

  Run `make rules-test` and expect FAIL.
- [ ] **Step 4: Implement `SagaRolloutStuck`** in group `saga.alerts` of `saga.rules.yaml`:
  - expression `max by (deployment) (kube_deployment_status_condition{namespace="shop",condition="Progressing",status="false"}) > 0`, `for: 1m`;
  - summary `Rollout of {{ $labels.deployment }} has made no progress for 180 s; old pods are still serving`.

  Expect `make rules-test` to pass.
- [ ] **Step 5: `scripts/drill-image.sh <service>`.**
  - Fails if the tree is dirty or the service is not one of the five.
  - Reuses `image_ref` and the build line from `scripts/local-up.sh` (`docker build --build-arg SERVICE=...`, host architecture), then runs `kind load docker-image --name order-saga`.
  - Rewrites only the `tag:` line under `image:` in that one values file, with the same awk/sed shape as `scripts/bump-image-tag.sh`.
  - Has a header comment saying why the tag never reaches GHCR.
  - Add `make drill-image` (`SVC` required).
- [ ] **Step 6: `scripts/drill-evidence.sh <drill> <phase>`.** Every file starts with `# <UTC ISO time> <command>`. Files:
  - `apps` (Argo CD Applications with sync, health and revision);
  - `rollout` (`kubectl -n shop get deploy,rs,pods -o wide` and `rollout history` of every Deployment);
  - `events` (`shop` events sorted by time);
  - `nodes` (`get nodes -o wide`, plus `get pods -A -o wide`);
  - `alerts` (Prometheus `ALERTS{team="saga"}`, through the same access path as `scripts/obs-check.sh`);
  - `metrics`:
    - `sum by (result) (saga_payments_total)`;
    - `sum by (result) (saga_inventory_operations_total)`;
    - `sum by (status, reason) (saga_orders_completed_total)`;
    - `saga:slo_good_ratio:rate5m`;
  - `emails` (Mailpit messages whose subject contains `FIRING` or `RESOLVED`, with their Created time, through the same access path as `scripts/local-smoke.sh`);
  - `scaledobjects` (`get scaledobject,hpa -n shop`, written only if the CRD exists);
  - `git` (`git log --oneline -8` and the current `ARGOCD_REVISION` of the root Application).

  Add `make drill-evidence` (`DRILL` and `PHASE` required, PHASE ∈ during|after). shellcheck must be clean.
- [ ] **Step 7: Check on kind.**
  - `make local-up`, then `make drill-evidence DRILL=selftest PHASE=during`: every file exists and starts with a UTC line.
  - On a clean tree, `make drill-image SVC=loadgen` loads the image (`docker exec order-saga-worker crictl images | grep drill-` lists it) and rewrites only the tag line of `loadgen.yaml`. Then `git checkout deploy/local/values/loadgen.yaml`.
  - On a dirty tree, `make drill-image SVC=loadgen` fails before building.
  - Remove `docs/evidence/drills/selftest`.
- [ ] **Step 8: `docs/postmortems/TEMPLATE.md`,** blameless format. It has the eight sections from the Global Constraints. Each section has a one-line prompt and a pointer to the evidence file that answers it, for example Timeline ← `*-events.txt`, `*-emails.txt`, `git log`.
- [ ] **Step 9: Commit.** `git add` the files by path, then:
  ```
  feat(drills): drill image and evidence scripts, SagaRolloutStuck, rollout deadline
  ```

### Task 2: KEDA scales payments on NATS consumer lag

**Files:**
- Modify: `deploy/local/versions.env`, `deploy/local/platform/namespaces.yaml`, `scripts/lib/cluster.sh`, `scripts/local-up.sh`, `scripts/gcp-up.sh`
- Create: `deploy/local/values/keda.yaml`, `deploy/local/policies/keda.yaml`, `charts/service/templates/scaledobject.yaml`, `docs/adr/0012-keda-autoscaling-on-nats-lag.md`
- Modify: `deploy/local/policies/kustomization.yaml`, `deploy/local/policies/platform.yaml`, `charts/service/values.yaml`, `charts/service/templates/deployment.yaml`, `deploy/local/values/payments.yaml`, `scripts/chart-test.sh`, `scripts/policy-test.sh`, `docs/architecture-diagrams.md` (+ `make diagrams`)

**Interfaces:**
- Consumes: Task 1's chart values layout.
- Produces:
  - `install_keda` in `scripts/lib/cluster.sh`, called after `install_platform` and before Argo CD in both `local-up.sh` and `gcp-up.sh`, because the ScaledObject CRD must exist before `svc-payments` syncs;
  - chart values `keda.{enabled,minReplicaCount,maxReplicaCount,pollingInterval,cooldownPeriod,triggers}`, where `triggers` is passed through verbatim.

- [ ] **Step 1: Chart test first.** In `scripts/chart-test.sh`:
  - with `deploy/local/values/payments.yaml`, the render has one `ScaledObject` whose `scaleTargetRef.name` is `payments`, with min 1, max 3 and trigger type `nats-jetstream`, stream `INVENTORY`, consumer `payments`, lagThreshold `"10"`, and the `Deployment` has **no** `replicas` field;
  - with `orders.yaml`, there is no ScaledObject and `replicas: 2`.

  Run `make chart-test` and expect FAIL.
- [ ] **Step 2: Implement the template and values** (defaults `keda.enabled: false`). Enable it in `deploy/local/values/payments.yaml` with the Global Constraints values and a comment pointing to ADR 0012. kubeconform: ScaledObject has no built-in schema, so skip that kind by name, the same way the script already handles CRD kinds. Expect `CHART OK`.
- [ ] **Step 3: Install KEDA.**
  - Pin `KEDA_CHART_VERSION`.
  - Add namespace `keda` (restricted).
  - Write `deploy/local/values/keda.yaml`. The containers must pass Pod Security `restricted`: non-root, seccomp RuntimeDefault, no capabilities, read-only root filesystem where the chart allows it. Set resources small enough for kind.
  - Write `install_keda` with `helm upgrade --install keda kedacore/keda --version "$KEDA_CHART_VERSION" -n keda --wait`, and add the repo where the other repos are added.
- [ ] **Step 4: Policy test first.** In `scripts/policy-test.sh`, add:
  - a probe pod in `keda` reaches `nats.platform:8222` (allowed);
  - a probe in `keda` cannot reach `nats.platform:4222` (blocked);
  - a probe in `shop` cannot reach `nats.platform:8222` (blocked), unless `shop` is already allowed there today. Check the current `nats-ingress` first and assert whatever is true after the change.

  Run `make policy-test` and expect FAIL.
- [ ] **Step 5: Implement the policies.**
  - `deploy/local/policies/keda.yaml`, listed in `kustomization.yaml`, with the shape from the Global Constraints. Name each API-server ingress rule after the component it serves, and state in a comment which port the chart uses.
  - In `platform.yaml`, `nats-ingress` gets one more peer: namespace `keda`, TCP 8222.

  Expect `POLICY OK`, and `kubectl kustomize deploy/gcp/policies` still renders.
- [ ] **Step 6: Check on kind.** Run `make local-up` twice, then:
  - `kubectl -n shop get scaledobject payments` shows READY `True`;
  - `kubectl -n keda logs deploy/keda-operator` has no `nats` errors;
  - `svc-payments` is Synced/Healthy.

  Measure how fast `payments` drains. On a scratch branch, temporarily set `PAYMENT_LATENCY_MS` high enough that one pod falls behind loadgen's 2 orders/s, and record:
  - the value;
  - the time until scale-up;
  - the maximum replica count;
  - the time to scale back.

  The tour uses these numbers. Revert the scratch change; it is never committed. Then confirm `make local-smoke`, `make obs-check` and `make policy-test`.
- [ ] **Step 7: ADR 0012**, the same shape as ADR 0011:
  - context;
  - decision: a NATS lag trigger rather than CPU, because payments waits on I/O;
  - why only `payments`;
  - the replicas/Argo CD interaction;
  - alternatives (HPA on CPU, the KEDA Prometheus scaler);
  - consequences, including that KEDA on GKE is installed by `gcp-up` but not exercised live.

  Add KEDA to the cluster overview, install-order and runtime-dependency diagrams in `docs/architecture-diagrams.md`. Run `make diagrams` and `make diagrams-check`.
- [ ] **Step 8: Commit.**
  ```
  feat(platform): KEDA scales payments on NATS consumer lag (ADR 0012)
  ```

### Task 3: Day-6 tour, README, backlog and glossary

**Files:**
- Create: `docs/day6-tour.md`
- Modify: `README.md` (Day 6 section, checkpoint and "Postmortems" placeholder list), `docs/backlog.md` (Day 6), `docs/technical_glossary.md` (new section: postmortem, blameless, MTTD/MTTR, progress deadline, KEDA, ScaledObject, consumer lag), `docs/day3-tour.md` (one line at the payment-outage drill pointing to day 6 for the GitOps version)

**Interfaces:**
- Consumes: the make targets and numbers from Tasks 1–2.

- [ ] **Step 1: Write the tour** in the voice and format of `docs/day5-tour.md`: zsh-safe commands, each followed by "You should see …", and Ctrl-C terminals named. Sections:
  0. **Setup.**
     - Branch `day6/drills` pushed; `ARGOCD_REVISION=day6/drills make local-up`.
     - Why Git is the only lever now.
     - How to force Argo CD to look now: `kubectl --context kind-order-saga -n argocd annotate application <app> argocd.argoproj.io/refresh=hard --overwrite`.
     - Keep notes: create `docs/evidence/drills/<drill>/notes.md` and write the UTC time (`date -u +%H:%M:%S`) of every action and observation. This is the timeline's backbone.
  1. **Drill 1: payment outage.**
     - Commit `PAYMENT_FAILURE_RATE: "1"` in `deploy/local/values/payments.yaml` and push. Refresh `svc-payments`.
     - Watch the failure ratio and `PaymentErrorRateHigh` pending → firing → email (about 7 min, why).
     - Run `make drill-evidence DRILL=payment-outage PHASE=during`.
     - Find one cancelled order in Tempo (`{ span.order.id = "<id>" }` from `make order`, which now prints CANCELLED) and see the inventory release span.
     - Prove compensation: `saga_inventory_operations_total{result="released"}` grows in step with failed payments.
     - `git revert --no-edit HEAD && git push`; refresh; wait for the RESOLVED email.
     - Run `make drill-evidence DRILL=payment-outage PHASE=after`.
     - Check: `git diff main -- deploy/local/values/payments.yaml` shows only Task 2's KEDA lines.
  2. **Drill 2: bad rollout.**
     - The bug, given verbatim. In `internal/orders/service.go`, the `db` readiness check becomes `pool.QueryRow(ctx, "SELECT 1 FROM order_audit LIMIT 1").Scan(new(int))` (the story: readiness checks a new audit table whose migration was left out). Commit it as `feat(orders): readiness checks the audit table`.
     - `make drill-image SVC=orders`, then commit `deploy/local/values/orders.yaml` as `chore(orders): roll out drill-<sha>`, and push.
     - Watch:
       - one new pod Running but 0/1 Ready, with `/readyz` returning 503 `["db"]`;
       - both old pods serving, so the SLO stays at 1;
       - `kubectl rollout status` waiting;
       - after 180 s, `svc-orders` Degraded in Argo CD;
       - about 1 min later, `SagaRolloutStuck` firing and its email.
     - Run `make drill-evidence DRILL=bad-rollout PHASE=during`.
     - Roll back: `git revert --no-edit HEAD HEAD~1` (tag first, then code), push, refresh. The old tag `c07e0ca` is still on the nodes; the rollout completes.
     - Evidence `PHASE=after`.
     - Check: `git diff main -- internal/orders deploy/local/values/orders.yaml` is empty.
     - Explain why reverting both commits matters (Review Focus 2).
  3. **KEDA under load.**
     - On `day6/drills`, commit `PAYMENT_LATENCY_MS` set to Task 2's measured value.
     - Watch `kubectl -n shop get scaledobject,hpa,deploy payments -w`, and the lag in the KEDA log or NATS monitoring (`/jsz?consumers=1` via port-forward).
     - Scale-up, then revert and watch scale-down (the HPA stabilisation window, why it is slow).
     - Evidence `DRILL=keda`.
     - This is a demonstration, not an incident: no postmortem.
  4. **Drill 3: losing a worker node.**
     - List pods per node first and **predict** what will happen to each: stateless Deployments, `postgres`, and `nats`, whose local-path PVs are pinned to a node.
     - `docker stop order-saga-worker` (or `worker2`, the one the author chose; write down why).
     - Watch the node go NotReady (about 40 s), then pods on it Terminating and rescheduled after the 300 s `node.kubernetes.io/unreachable` toleration. Stateful pods cannot move, and the saga effects show in the SLO and alerts if postgres or nats was on that node.
     - Evidence during; `docker start` the node; recovery; evidence after.
     - Compare the prediction with what happened. That gap is the heart of the postmortem.
  5. **Hand-off to the postmortem drafts.** What the drafting agent reads (`docs/evidence/drills/*`, `notes.md`, `git log`), that it writes `TODO(author)` where evidence is missing, and that the author must review every line, especially Root cause and Follow-ups.
  6. **When it does not work.**
     - Argo CD did not pick up the push (refresh, root Application revision).
     - The alert never fires (`make alerts`, the `team` label).
     - The drill image shows `ErrImageNeverPull`/`ImagePullBackOff` (it was not loaded on that node; rerun `make drill-image`).
     - The ScaledObject is not Ready (Review Focus 4).
     - The node does not come back (`docker start`, `kubectl get nodes`).
  7. **Before you leave.**
     - `git diff main --stat` shows only intended files.
     - No `drill-` tag and no `PAYMENT_FAILURE_RATE: "1"` anywhere: `git grep -n -e 'drill-[0-9a-f]' -e 'FAILURE_RATE: "1"' -- deploy`.
     - All 8 Applications Synced/Healthy.
- [ ] **Step 2: README.**
  - Day 6 section (what, make targets, link to the tour) and a Day 6 checkpoint ("Before the roadmap continues, the author checks …") in the day-5 style.
  - A "Postmortems" list with the three planned files, marked as drafts until Task 5.
- [ ] **Step 3: Backlog, glossary and the day-3 pointer.** Add the parked items from Tasks 1–2 to the backlog. Check that every glossary term used in the tour is defined.
- [ ] **Step 4: Check.** Every make target and path the tour names exists (`grep` them), `make diagrams-check` passes, and no command in the tour targets a context other than `kind-order-saga`.
- [ ] **Step 5: Commit.**
  ```
  docs: day-6 tour, README, backlog and glossary
  ```

### Task 4: The author runs the drills (author, guided by `docs/day6-tour.md`)

Not dispatched to an agent.
- [ ] Push `day6/drills` and run `ARGOCD_REVISION=day6/drills make local-up`.
- [ ] Drill 1 with notes and `during`/`after` evidence.
- [ ] Drill 2 with notes and evidence.
- [ ] KEDA demonstration with evidence.
- [ ] Drill 3 with notes and evidence.
- [ ] Before-you-leave checks.
- [ ] Commit `docs/evidence/drills/` (`docs(evidence): day-6 drill evidence`) and push.

Fixes found during the run go on the branch as their own commits, as on day 5.

### Task 5: Draft the three postmortems (agent; the author reviews)

**Files:**
- Create: `docs/postmortems/0001-payment-outage.md`, `docs/postmortems/0002-bad-rollout.md`, `docs/postmortems/0003-node-loss.md`
- Modify: `README.md` (Postmortems list links)

**Interfaces:**
- Consumes: `docs/postmortems/TEMPLATE.md`, `docs/evidence/drills/{payment-outage,bad-rollout,node-loss}/*`, `git log main..day6/drills`.

- [ ] **Step 1:** For each drill, fill the template from the evidence only.
  - Times are UTC from `notes.md`, the evidence headers, the emails' Created times and the commit times.
  - **Detection time** = alert firing time − break commit's Argo CD sync time.
  - **Recovery time** = healthy again − revert push.
  - The impact numbers come from the `metrics` and `alerts` files.
  - Root cause and follow-ups are written as proposals for the author.

  Every line the evidence does not support is `TODO(author): <what is missing>`.
- [ ] **Step 2:** Self-check. Every number in each draft can be found in a named evidence file or commit. List the TODOs at the end of the report.
- [ ] **Step 3: Commit.**
  ```
  docs(postmortems): drafts of the three day-6 postmortems
  ```

  The author then edits them in their own commits before the PR.
