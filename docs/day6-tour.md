# Day 6 tour: failure drills, postmortems and autoscaling on lag

Days 1 to 5 built the saga and everything around it. Day 6 breaks it on purpose, three times, and writes down what happened: a payment outage, a bad rollout and a lost worker node. Between the second and the third drill you also watch KEDA scale `payments` on its NATS consumer lag. Each drill leaves evidence files and your own timeline notes; draft postmortems are then written from them (section 5), and you review every line. You did not write this code. This tour is how you run the drills, see each failure with your own eyes, and own the postmortems.

Everything runs on kind (context `kind-order-saga`); nothing here touches GCP, and every `kubectl` command passes the context explicitly. Nothing is installed or paid for beyond what `make local-up` already does.

Some commands run forever (port-forwards, `-w` watches). Run those in a **second terminal** and stop them with Ctrl-C. Commands are written for zsh and bash and run from the repository root.

## A few words first

- A **postmortem** is a written account of an incident, made afterwards: what happened, how it was noticed, why it happened and what changes. **Blameless** means it describes what the system and the process did, never who made a mistake; people made reasonable choices with the information they had, and the fix is in the process.
- **MTTD** (mean time to detect) is how long a problem lasts before somebody or something notices it. **MTTR** (mean time to recover) is how long until service is back. In a drill you measure both once. **Time to detect (MTTD)** is the time the alert is FIRING (Prometheus `activeAt` plus the rule's `for`, equivalently the FIRING state time in `*-alerts.txt`; the email is later because of Alertmanager grouping) minus the time Argo CD synced the break commit. **Time to recover (MTTR)** is the time the workload is healthy again (Argo CD `Healthy`, the SLO back, or the rollout complete, from the evidence) minus the time you pushed the revert. [`docs/postmortems/TEMPLATE.md`](postmortems/TEMPLATE.md) says which file gives each timestamp.
- A **progress deadline** (`progressDeadlineSeconds`, 180 here) is how long a Deployment may go without making progress during a rollout before Kubernetes marks it `Progressing=False`. A stalled rollout does not stop or undo anything by itself: the old pods keep serving. The deadline only turns the stall into something an alert can see.
- **KEDA** is a Kubernetes add-on that scales Deployments on the state of an external system. You declare a **ScaledObject**, which names a Deployment and a **trigger**; KEDA creates and drives a HorizontalPodAutoscaler for it. Here the trigger is the **consumer lag** of `payments`: the number of messages JetStream holds for that durable consumer that it has not yet processed (see [ADR 0012](adr/0012-keda-autoscaling-on-nats-lag.md)).
- Argo CD **self-heal** reverts any change made to a managed object outside Git, so Git is the only way to change the workload.

## 0. Setup

**Why Git is the only lever.** Since day 4 Argo CD owns the five services and reverts a `kubectl` or `helm` change within seconds. The day-3 payment-outage command, `helm upgrade payments ... --set env.PAYMENT_FAILURE_RATE=1`, no longer works: `payments` is not a Helm release, and even `kubectl set env` is reverted unless Argo CD is paused. Every break in this tour is therefore a commit that you push, and every repair is a `git revert`. There are two small exceptions: `kubectl rollout restart` (self-heal leaves a restart alone, as `make local-reload` relies on) and Argo CD's hard-refresh annotation, which changes nothing in the workload. [ADR 0010](adr/0010-gitops-pull-model.md) explains self-heal.

**Branch.** All drill commits go to `day6/drills` and never to `main`. The branch must be pushed, because Argo CD pulls from GitHub, and the cluster must track it:

```bash
git switch day6/drills
git push -u origin day6/drills
ARGOCD_REVISION=day6/drills make local-up
```

You should see `==>` progress lines ending with the hand-over to Argo CD (the run is safe on an existing cluster; it installs KEDA too). Check that all eight Applications follow the branch and are green:

```bash
kubectl --context kind-order-saga -n argocd get applications.argoproj.io -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision
```

You should see `policies`, `root`, `saga-observability`, `svc-inventory`, `svc-loadgen`, `svc-notifications`, `svc-orders` and `svc-payments`, each `Synced` and `Healthy`. Argo CD looks at Git every three minutes. When you do not want to wait, force it to look now. Set `APP` to the Application that owns the file you changed (here `svc-payments`; use `svc-orders` for `orders.yaml`, and so on):

```bash
APP=svc-payments
kubectl --context kind-order-saga -n argocd annotate application "$APP" argocd.argoproj.io/refresh=hard --overwrite
```

You should see `application.argoproj.io/svc-payments annotated`, and the change is picked up within seconds. Without `ARGOCD_REVISION=day6/drills` on `make local-up`, the cluster follows `main`, which does not have your drill commits; section 6 starts with that.

**Two more terminals stay open for the whole tour**, each with a tunnel; Ctrl-C stops each. In terminal 2, Prometheus on `http://localhost:9090`:

```bash
make prom
```

In terminal 3, Mailpit on `http://localhost:8025`:

```bash
kubectl --context kind-order-saga -n platform port-forward svc/mailpit 8025:8025
```

You should see `Forwarding from 127.0.0.1:9090 -> 9090` and `Forwarding from 127.0.0.1:8025 -> 8025`. In your main terminal define two helpers (they exist only in this shell, so define them again in a new one):

```bash
promq() { local out; out=$(curl -sf localhost:9090/api/v1/query --data-urlencode "query=$1") || { echo "promq: Prometheus not reachable on localhost:9090, restart its port-forward" >&2; return 1; }; printf '%s' "$out" | python3 -c 'import json,sys; [print(r["metric"], r["value"][1]) for r in json.load(sys.stdin)["data"]["result"]]'; }
mails() { local out; out=$(curl -sf "localhost:8025/api/v1/search?query=subject:$1") || { echo "mails: Mailpit not reachable on localhost:8025, restart its port-forward" >&2; return 1; }; printf '%s' "$out" | python3 -c 'import json,sys; [print(m["Created"], m["Subject"]) for m in sorted(json.load(sys.stdin)["messages"], key=lambda m: m["Created"])]'; }
```

You should see no output. A port-forward can die silently while `kubectl` keeps the port open (after a pod restart, or a long idle); the helpers then say the service is not reachable. Stop that tunnel with Ctrl-C and start it again. `make drill-evidence` opens its own port-forwards on ports 19090 and 18025, so it does not clash with these two tunnels, but do not run it at the same time as `make obs-check` or `make local-smoke`, which use the same two ports.

**Keep notes. This is the backbone of the timeline.** For every drill you write down the UTC time of every action you take and every observation you make: the push, the first symptom, the alert going pending, firing, the email arriving, the revert, the recovery. The evidence scripts timestamp what the cluster shows; only you know what you did and when. Each drill has its own notes file, `docs/evidence/drills/<drill>/notes.md`, and this helper adds a line to it:

```bash
note() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >> "$NOTES"; }
```

You should see no output. In each drill you set `NOTES` first, then call `note "pushed the break commit"` right after the action. A line like `14:02:31 pushed the break commit` is enough, and it is better to write a note a little late than not to write it. The drafting agent will use only what is in these files and in Git; it will not guess.

Finally, check what the cluster is doing before you break anything:

```bash
promq 'saga:slo_good_ratio:rate5m'
kubectl --context kind-order-saga -n shop get deploy
```

You should see `{} 1` (or a number very close to 1) and every Deployment fully ready, `payments` at `1/1` (KEDA owns its replica count; section 3).

## 1. Drill 1: payment outage

**What you do and what you expect.** Every payment fails. `orders` cancels each order, `inventory` releases the stock it had reserved (the compensation from day 1), and the alert `PaymentErrorRateHigh` goes pending, then firing, then an email arrives. The SLO does not move (a cancelled order is a fast, good answer), which is the point: this is a failure that only the business-level alert sees.

```bash
export NOTES=docs/evidence/drills/payment-outage/notes.md
mkdir -p docs/evidence/drills/payment-outage
note "start of drill 1: payment outage, everything green"
```

You should see no output. Break payments in Git:

```bash
sed -i '' 's/PAYMENT_FAILURE_RATE: "0.1"/PAYMENT_FAILURE_RATE: "1"/' deploy/local/values/payments.yaml
git diff deploy/local/values/payments.yaml
```

You should see one changed line, `-  PAYMENT_FAILURE_RATE: "0.1"` and `+  PAYMENT_FAILURE_RATE: "1"`. (The empty string after `-i` is for macOS `sed`; on Linux, drop it.) Commit, push and make Argo CD look now:

```bash
git add deploy/local/values/payments.yaml
git commit -m 'drill: payment outage (PAYMENT_FAILURE_RATE=1)'
git push
note "pushed the break commit $(git rev-parse --short HEAD)"
kubectl --context kind-order-saga -n argocd annotate application svc-payments argocd.argoproj.io/refresh=hard --overwrite
note "hard-refreshed svc-payments"
```

You should see `application.argoproj.io/svc-payments annotated`. Within a few seconds Argo CD changes the Deployment and the pod rolls:

```bash
kubectl --context kind-order-saga -n shop rollout status deploy/payments
kubectl --context kind-order-saga -n shop get deploy payments -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="PAYMENT_FAILURE_RATE")].value}{"\n"}'
```

You should see `deployment "payments" successfully rolled out` and then `1`. Note the time the new pod is ready: `note "payments rolled out with FAILURE_RATE=1"`.

Place an order and look at the result:

```bash
make order
```

You should see the order JSON with `"status":"CANCELLED"` (the script waits a second for the saga to finish). Keep the id from `"id"`. Now watch the alert develop:

```bash
promq 'sum(rate(saga_payments_total{result="failed"}[5m])) / sum(rate(saga_payments_total[5m]))'
promq 'ALERTS{alertname="PaymentErrorRateHigh"}'
```

Repeat them every minute or so. You should see the ratio climb from about `0.1` towards `1` (the 5-minute window slowly fills with failures), no alert for about the first minute, then a line with `'alertstate': 'pending'` once the ratio passes `0.25`, and about five minutes later `'alertstate': 'firing'`. Write a note at each change.

**Why about 7 minutes from the push to the email.** About one minute for the ratio to cross 0.25 (loadgen sends about two orders a second, but the rate is averaged over five minutes), then the rule's `for: 5m` before it fires, then Alertmanager's 30-second `group_wait` before it sends. The alert is FIRING about 6 minutes after the sync (before `group_wait`); that gap is your MTTD for this failure, and it is a design choice: a shorter `for` pages faster and flaps more.

```bash
mails PaymentErrorRateHigh
```

You should see one line like `<time in UTC> [FIRING:1] PaymentErrorRateHigh (observability/kps-prometheus warning saga)`. The alert reaches Mailpit only because it carries the label `team: saga`; anything else is routed to the null receiver. Note the email time. While the alert is firing, take the evidence snapshot:

```bash
make drill-evidence DRILL=payment-outage PHASE=during
```

You should see `==> docs/evidence/drills/payment-outage (during)` and `==> 9 files in docs/evidence/drills/payment-outage`: apps, rollout, events, nodes, alerts, metrics, emails, git and, because KEDA is installed, scaledobjects. Each file starts with a `# <UTC time> <command>` line. `events` covers all namespaces with absolute UTC times (creation, first, last and event time; `<nil>` means that kind of event does not set that column), `nodes` adds each node's conditions with `lastTransitionTime`, and `alerts` has both the `ALERTS` series and Prometheus's own alert list with `activeAt`.

**Find a cancelled order in Tempo.** Open Grafana in another terminal with `make grafana` (it prints the command that reads the admin password), then in **Explore** pick **Tempo**, choose **TraceQL**, and run:

```
{ span.order.id = "<id from make order>" }
```

You should see one trace covering the four services. After `process inventory.reserved` in payments comes `publish payments.failed`, then inventory's `process payments.failed` span with the SQL that releases the stock, and `orders` closing the order as cancelled. This is compensation, visible. Write down the trace id. Stop `make grafana` with Ctrl-C when you are done.

**Prove that compensation keeps up.** Every failed payment must be followed by exactly one release of stock. Over the same window the two counts should be about equal:

```bash
promq 'sum(increase(saga_payments_total{result="failed"}[5m]))'
promq 'sum(increase(saga_inventory_operations_total{result="released"}[5m]))'
```

You should see two numbers of the same magnitude (not identical to the unit: the two windows are evaluated at slightly different instants and a few events are in flight). If `released` stayed flat while `failed` grew, stock would leak; write down which you saw.

**Repair, with Git.** Revert the break commit and push:

```bash
git revert --no-edit HEAD
git push
note "pushed the revert $(git rev-parse --short HEAD)"
kubectl --context kind-order-saga -n argocd annotate application svc-payments argocd.argoproj.io/refresh=hard --overwrite
kubectl --context kind-order-saga -n shop rollout status deploy/payments
```

You should see `deployment "payments" successfully rolled out`. (`git revert HEAD` works with the evidence files still untracked; it only needs the tracked files clean. `HEAD` must still be the break commit, so do not commit anything in between.) Write the note. Then the alert resolves after the 5-minute window drains, and Alertmanager sends the all-clear at its next `group_interval`, up to 5 minutes later:

```bash
mails PaymentErrorRateHigh
```

Run it every minute or two until you see two lines, the second `[RESOLVED:1] PaymentErrorRateHigh ...`. Write the note with the email time, and take the time `payments` is healthy again from the evidence (the SLO ratio back near 1, Argo CD `Healthy`): your MTTR runs from the revert push to that moment, not to the email. Then:

```bash
make drill-evidence DRILL=payment-outage PHASE=after
```

You should see the same file count as before, now as `after-*` files. Check the repository is back where it started:

```bash
git diff main -- deploy/local/values/payments.yaml
```

You should see only the KEDA lines from day 6 (the removed `replicaCount` and the added `keda:` block) and no `PAYMENT_FAILURE_RATE` line. Commit the evidence now, so that the next drill starts from a clean tree:

```bash
git add docs/evidence/drills/payment-outage
git commit -m 'docs(drills): payment-outage evidence and notes'
git push
```

## 2. Drill 2: bad rollout

**The story.** A change makes the `orders` readiness check depend on a new `order_audit` table, but the migration that creates that table was left out. The code builds, the image starts, and every new pod fails readiness. Kubernetes must not send traffic to it, must not kill the old pods, and must make the stall visible. Customers feel nothing; only an alert tells you.

Only `orders` has two replicas, and the rollout strategy is `maxSurge` 25 % and `maxUnavailable` 25 %. For two replicas, 25 % rounds up to 1 for the surge and down to 0 for unavailable, so Kubernetes adds one new pod and takes down an old one only after the new one is Ready. Since the new one never is, both old pods keep serving.

The tree must be clean for `make drill-image` (the tag names the exact commit that was built), so the notes file cannot exist yet. Keep the first timestamps in shell variables and write them down afterwards:

```bash
git status --short
T_START=$(date -u +%H:%M:%S)
```

You should see no output from `git status` (the drill-1 evidence is committed). Make the code change, one line in `internal/orders/service.go`: the `db` readiness check now queries the audit table. This snippet does it exactly:

```bash
python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/orders/service.go")
s = p.read_text()
old = '"db": func(ctx context.Context) error { return pool.Ping(ctx) },'
new = '"db": func(ctx context.Context) error {\n\t\t\treturn pool.QueryRow(ctx, "SELECT 1 FROM order_audit LIMIT 1").Scan(new(int))\n\t\t},'
assert s.count(old) == 1
p.write_text(s.replace(old, new))
PY
gofmt -l internal/orders
go build ./internal/orders/ && echo BUILD OK
```

You should see `BUILD OK` (and no file name from `gofmt -l`): the bug compiles, which is the point. Commit it:

```bash
git add internal/orders/service.go
git commit -m 'feat(orders): readiness checks the audit table'
T_CODE=$(date -u +%H:%M:%S)
```

Build the drill image. It is built from the checked-out code, loaded into the kind nodes and never pushed to GHCR; the command rewrites `image.tag` in `deploy/local/values/orders.yaml` and commits nothing:

```bash
make drill-image SVC=orders
```

You should see `==> building ghcr.io/jmmorell/k8s-order-saga/orders:drill-<sha>`, `==> loading ... into kind cluster order-saga`, `image.tag = "drill-<sha>" in deploy/local/values/orders.yaml` and the git commands to run next. Now the notes file can exist; write down the two earlier times, then commit and push the tag:

```bash
export NOTES=docs/evidence/drills/bad-rollout/notes.md
mkdir -p docs/evidence/drills/bad-rollout
printf '%s start of drill 2: bad rollout, everything green\n%s committed the readiness change %s\n' "$T_START" "$T_CODE" "$(git rev-parse --short HEAD)" >> "$NOTES"
TAG=$(git diff -U0 deploy/local/values/orders.yaml | sed -nE 's/^\+  tag: "(.*)"/\1/p')
echo "$TAG"
git add deploy/local/values/orders.yaml
git commit -m "chore(orders): roll out $TAG"
git push
note "pushed the tag commit $(git rev-parse --short HEAD)"
kubectl --context kind-order-saga -n argocd annotate application svc-orders argocd.argoproj.io/refresh=hard --overwrite
note "hard-refreshed svc-orders"
```

You should see `drill-<sha>` printed by `echo`, and `application.argoproj.io/svc-orders annotated`. Now watch the stall (the next commands can run in your main terminal):

```bash
kubectl --context kind-order-saga -n shop get pods -l app.kubernetes.io/name=orders -w
```

You should see, within about 20 seconds, three `orders` pods: the two old ones `1/1 Running` and one new pod `Running` but `0/1`. It stays that way. Stop the watch with Ctrl-C. To see why it is not Ready, reach the new pod directly (a port-forward is not filtered by the network policies):

```bash
POD=$(kubectl --context kind-order-saga -n shop get pods -l app.kubernetes.io/name=orders --sort-by=.metadata.creationTimestamp -o name | tail -1)
echo "$POD"
kubectl --context kind-order-saga -n shop port-forward "$POD" 18080:8080
```

That port-forward runs until Ctrl-C, so use a **second terminal** for the next command:

```bash
curl -i localhost:18080/readyz
```

You should see `HTTP/1.1 503 Service Unavailable` and a body `{"failed":["db"],"status":"unavailable"}`. `db` is the check that you changed. (`/healthz`, the liveness probe, still answers 200, so the pod is not restarted either: it is alive and not ready.) Stop the port-forward with Ctrl-C. Note the time of what you saw.

Both old pods are still serving, so customers feel nothing:

```bash
promq 'saga:slo_good_ratio:rate5m'
make order
kubectl --context kind-order-saga -n shop rollout status deploy/orders --timeout=30s
```

You should see `{} 1`, a normal order response (`CONFIRMED` or `CANCELLED` by the usual 10 % decline), and `Waiting for deployment "orders" rollout to finish: 1 old replicas are pending termination...` (or `1 out of 2 new replicas ...`) followed by `error: timed out waiting for the condition`. The exact wording varies; what matters is that it waits and does not finish.

After 180 seconds from the start of the rollout (the progress deadline), Kubernetes marks the Deployment, and Argo CD shows it:

```bash
kubectl --context kind-order-saga -n shop get deploy orders -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl --context kind-order-saga -n argocd get application svc-orders -o jsonpath='{.status.health.status}{"\n"}'
```

You should see, after about three minutes, `Progressing=False ProgressDeadlineExceeded` among the conditions and `Degraded` from Argo CD (before that, `Progressing`). About a minute later (the alert's `for: 1m`) `SagaRolloutStuck` fires, and about 30 seconds after that the email arrives:

```bash
promq 'ALERTS{alertname="SagaRolloutStuck"}'
mails SagaRolloutStuck
```

You should see `'alertstate': 'pending'`, then `'firing'` with `'deployment': 'orders'`, and an email `[FIRING:1] SagaRolloutStuck ...`, about 5 minutes after the push. Write a note at each step. With the failure visible, take the snapshot:

```bash
make drill-evidence DRILL=bad-rollout PHASE=during
```

You should see the `during` files written, including `during-rollout.txt` with the new ReplicaSet at `1` and the old one at `2`.

**Roll back, with Git.** Revert the tag commit and then the code commit, in that order (`git revert` takes the commits in the order given, newest first):

```bash
git revert --no-edit HEAD HEAD~1
git push
note "pushed the reverts: $(git log --format=%h -2 | tr '\n' ' ')"
kubectl --context kind-order-saga -n argocd annotate application svc-orders argocd.argoproj.io/refresh=hard --overwrite
kubectl --context kind-order-saga -n shop rollout status deploy/orders
```

You should see `deployment "orders" successfully rolled out`. The old tag `c07e0ca` is still on the nodes from before, so no image is pulled and the rollout completes in seconds. Then the alert resolves, and the RESOLVED email comes (up to about 5 minutes, the `group_interval`):

```bash
promq 'ALERTS{alertname="SagaRolloutStuck"}'
mails SagaRolloutStuck
make drill-evidence DRILL=bad-rollout PHASE=after
```

You should see no `ALERTS` line, two emails (`FIRING` and `RESOLVED`), and the `after` files. Check that the repository is back where it started:

```bash
git diff main -- internal/orders deploy/local/values/orders.yaml
```

You should see no output.

**Why revert both commits.** If you reverted only the tag commit, `orders` would run `c07e0ca` again and everything would look fine, but the readiness bug stays on the branch. The next tag, built from any later commit, ships it again, and the next rollout stalls the same way. If you reverted only the code commit, the tag would still point at an image built from the bad code (`drill-<sha>`) and nothing would change until the next release. Reverting the tag first undoes the deployment, reverting the code second undoes the cause. The tag also names an image that exists only on your laptop, so it must never reach `main`. Commit the evidence:

```bash
git add docs/evidence/drills/bad-rollout
git commit -m 'docs(drills): bad-rollout evidence and notes'
git push
```

## 3. KEDA under load

This is a demonstration, not an incident: there is no postmortem for it. `payments` is scaled by a ScaledObject on the lag of its consumer on the `INVENTORY` stream: at a lag of 10 messages per replica, KEDA adds replicas up to 3. Normally the lag is 0 and there is one replica. `PAYMENT_LATENCY_MS` is the simulated charge time: it defaults to 200 ms, so one `payments` pod handles about five orders a second, far above loadgen's two. Raise it to 1000 ms and one pod handles one a second: the lag grows and KEDA reacts.

```bash
export NOTES=docs/evidence/drills/keda/notes.md
mkdir -p docs/evidence/drills/keda
note "start of the KEDA demonstration"
kubectl --context kind-order-saga -n shop get scaledobject/payments hpa/keda-hpa-payments deploy/payments
```

You should see the ScaledObject `READY True`, `ACTIVE False` (nothing to scale), the HPA at `0/10 (avg)` with 1 replica, and the Deployment at `1/1`. Start two watches in two more terminals (Ctrl-C stops each). The first shows the scaling (the HPA's `REPLICAS` column follows the Deployment):

```bash
kubectl --context kind-order-saga -n shop get hpa/keda-hpa-payments -w
```

The second shows the lag at the source: a port-forward to NATS's monitoring port, and a loop that prints the `payments` consumer's pending count on `INVENTORY` every five seconds:

```bash
kubectl --context kind-order-saga -n platform port-forward svc/nats 8222:8222
```

```bash
while true; do curl -s 'localhost:8222/jsz?consumers=1' | python3 -c '
import json, sys
for a in json.load(sys.stdin).get("account_details", []):
    for s in a.get("stream_detail", []):
        for c in s.get("consumer_detail", []):
            if s["name"] == "INVENTORY" and c["name"] == "payments":
                print("lag", c["num_pending"])
'; sleep 5; done
```

You should see `lag 0` repeated. (The NATS port-forward needs its own terminal, so that is one for the tunnel and one for the loop.) Make `payments` slow, in Git:

```bash
sed -i '' 's/PAYMENT_LATENCY_MS: "200"/PAYMENT_LATENCY_MS: "1000"/' deploy/local/values/payments.yaml
git add deploy/local/values/payments.yaml
git commit -m 'drill: payments latency 1000 ms (KEDA demonstration)'
git push
note "pushed latency 1000 ms $(git rev-parse --short HEAD)"
kubectl --context kind-order-saga -n argocd annotate application svc-payments argocd.argoproj.io/refresh=hard --overwrite
```

You should see the pod roll, the lag rise above 10, the HPA's `TARGETS` go above `10`, and about half a minute to a minute later `payments` go to `2/2` (measured on kind: the second replica about 26 seconds after the lag crossed the threshold, Ready about 5 seconds later). The lag then peaks (about 18) and holds low (3 to 8) with two replicas, which together handle two orders a second. Write a note at each step. Take the snapshot while it is scaled:

```bash
make drill-evidence DRILL=keda PHASE=during
```

You should see the `during` files, including `during-scaledobjects.txt` (the ScaledObject and the HPA). At 1500 ms the same load needs more than three replicas: KEDA goes to its maximum of 3 and the lag keeps growing. That is the saturation point, and it is why the maximum is a cost cap, not a guarantee.

Now put it back with Git and watch it scale down:

```bash
git revert --no-edit HEAD
git push
note "pushed the revert $(git rev-parse --short HEAD)"
kubectl --context kind-order-saga -n argocd annotate application svc-payments argocd.argoproj.io/refresh=hard --overwrite
```

You should see the lag fall to `0` within about a minute (the backlog drains quickly at 200 ms per payment), and then **nothing happens for minutes**. Scale-down is slow on purpose: the HPA keeps its highest recommendation of the last 300 seconds (the default scale-down stabilisation window) so that a brief dip in load does not remove capacity that is needed again a minute later. Measured on kind, from 3 replicas it took 5 minutes 41 seconds to return to 1. `cooldownPeriod: 60` does not apply here: KEDA uses it only for scaling to and from zero, and the minimum is 1. Wait for it, and stop the watches with Ctrl-C when the HPA shows `REPLICAS` back at `1`.

```bash
make drill-evidence DRILL=keda PHASE=after
git diff main -- deploy/local/values/payments.yaml
```

You should see the `after` files, and only the KEDA lines in the diff (no `PAYMENT_LATENCY_MS` change). Commit the evidence:

```bash
git add docs/evidence/drills/keda
git commit -m 'docs(drills): keda evidence and notes'
git push
```

## 4. Drill 3: losing a worker node

**Predict first.** This drill is about the gap between what you expect and what happens, and the gap is the heart of the postmortem, so write your predictions down before you break anything. List which pods run on which node, and where the storage is:

```bash
export NOTES=docs/evidence/drills/node-loss/notes.md
mkdir -p docs/evidence/drills/node-loss
kubectl --context kind-order-saga get pods -A -o custom-columns='NODE:.spec.nodeName,NS:.metadata.namespace,POD:.metadata.name' --sort-by=.spec.nodeName | grep -v control-plane
kubectl --context kind-order-saga get pv -o custom-columns='CLAIM:.spec.claimRef.name,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]'
```

You should see every pod on `order-saga-worker` or `order-saga-worker2`, and two persistent volumes, `data-postgres-0` and `nats-js-nats-0`, each pinned to one node. The scheduler places pods however it likes, so the split differs per cluster. For each pod on the node you choose, write down in `notes.md` what you expect, in your own words:

- **Stateless Deployments** (`orders`, `inventory`, `payments`, `notifications`, `loadgen`, Argo CD, Grafana and so on): the node is lost, so the pods are replaced elsewhere, but only after a delay. Which one, and how long?
- **`postgres-0` and `nats-0`:** their local-path volumes are pinned to a node, so a replacement pod cannot start on the other worker. What happens to them, and therefore to the saga? Which of your alerts and SLO would see it, and which would not?
- **Prometheus and Alertmanager:** if the node you choose runs them, you lose the very thing that detects the failure. What does that mean for your alerts and your emails?

Choose the node (`order-saga-worker` or `order-saga-worker2`) and write down why (for example: "the one with postgres and nats, to see the saga fail", or "the one with Prometheus, to see what happens when monitoring is the casualty"):

(Use `order-saga-worker2` instead if you prefer: set `NODE=order-saga-worker2` in the next block.)

```bash
NODE=order-saga-worker
note "predictions written; chosen node $NODE because: <your reason>"
```

You should see no output. Stop the node (a node here is a Docker container, and stopping it is a power cut):

```bash
docker stop "$NODE"
note "stopped $NODE"
```

You should see the node name echoed. Watch it go:

```bash
kubectl --context kind-order-saga get nodes -w
```

You should see the node go `NotReady` after about 40 seconds (the node controller's grace period). Ctrl-C stops the watch; write a note. Then the pods:

```bash
kubectl --context kind-order-saga get pods -A -o wide | grep "$NODE"
```

For the first five minutes nothing moves: the pods on the lost node still show `Running` or `Ready`, because Kubernetes cannot tell a dead node from a slow network. When the `node.kubernetes.io/unreachable` toleration (300 seconds, added to every pod by default) expires, the pods are marked `Terminating` and the Deployments create replacements on the other worker. Pods of `postgres` and `nats` (StatefulSets) are not replaced: their volumes are pinned to the lost node, and a StatefulSet never starts a second copy of a pod it cannot confirm is dead. Write down what you see and when. Meanwhile, check what the saga and the alerts do:

```bash
promq 'saga:slo_good_ratio:rate5m'
promq 'ALERTS{team="saga"}'
mails FIRING
make order
```

You should see whatever your prediction said, or a surprise. If the node held Postgres or NATS, `make order` fails or hangs (the orders readiness depends on both) and the SLO and `OrdersStuckPending`, `EventsDeadLettered` or `SagaSLOFastBurn` may react. If it held Prometheus, `promq` returns nothing and the `curl` fails, and no alert can fire at all. Write down every observation, including "no alert fired".

After about six minutes, take the snapshot:

```bash
make drill-evidence DRILL=node-loss PHASE=during
```

If the lost node ran Prometheus or Mailpit, the script cannot reach it: the affected files (`alerts` and `metrics`, or `emails`) contain `(unreachable: ...)`, every other file is still written, and the script exits with status 1. That is itself evidence (what you could not see during the failure), and the notes cover the rest. Now bring the node back:

```bash
docker start "$NODE"
note "started $NODE"
kubectl --context kind-order-saga get nodes -w
```

You should see the node go `Ready` within about a minute. Ctrl-C stops the watch. The pods that were `Terminating` are cleaned up, and `postgres` and `nats` start again on their volumes. Wait until everything is back:

```bash
kubectl --context kind-order-saga get pods -A | grep -v -e Running -e Completed
promq 'saga:slo_good_ratio:rate5m'
kubectl --context kind-order-saga -n argocd get applications.argoproj.io -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status
```

You should see only the header line from the first command (every pod is `Running`), the SLO back near `1` after a few minutes, and all eight Applications `Synced` and `Healthy`. Write the time everything was green again, then:

```bash
make drill-evidence DRILL=node-loss PHASE=after
```

**Compare the prediction with what happened.** Open `notes.md` and put the two side by side: each prediction and each observation, with the difference named. A pod you thought would move and did not, an alert you thought would fire and stayed silent, a recovery that took twice as long as you guessed: those are the postmortem's findings and its follow-ups. Commit:

```bash
git add docs/evidence/drills/node-loss
git commit -m 'docs(drills): node-loss evidence and notes'
git push
```

## 5. Hand-off to the postmortem drafts

The postmortems are drafted from your evidence by an agent, then reviewed by you. What it reads: `docs/evidence/drills/*` (the `*-apps`, `*-rollout`, `*-events`, `*-nodes`, `*-alerts`, `*-metrics`, `*-emails`, `*-scaledobjects` and `*-git` files, and your `notes.md`) and `git log main..day6/drills`. It follows [`docs/postmortems/TEMPLATE.md`](postmortems/TEMPLATE.md) and writes `docs/postmortems/NNNN-<title>.md`. Every time and number comes from those files; wherever the evidence is missing it writes `TODO(author)` instead of inventing something.

That is why your notes matter. The cluster cannot tell a draft when you pushed, when you saw the first symptom, what you expected or why you chose a node; only `notes.md` can. A drill with thin notes yields a postmortem full of `TODO(author)`.

**You must review every line**, and especially two sections. **Root cause** is a claim about why the system allowed the failure; an agent can describe the mechanism it sees in the evidence but cannot know what you intended or what the code was meant to guarantee. **Follow-ups** are commitments with an owner and a place to track them; they are the only part of a postmortem that changes anything, so each one must be something you actually intend to do (or consciously park in `docs/backlog.md`). Delete every `TODO(author)` by filling it in or by recording that the evidence does not exist.

## 6. When it does not work

**1. Argo CD did not pick up the push.** First force a look (section 0). If `REVISION` in the Applications table is not your latest commit, check where the cluster is looking:

```bash
kubectl --context kind-order-saga -n argocd get application root -o jsonpath='{.spec.source.targetRevision}{"\n"}'
git rev-parse --short origin/day6/drills
```

You should see `day6/drills` and the SHA you just pushed. If the first prints `main`, `make local-up` ran without the variable (it moves the cluster back to `main` every time): run `ARGOCD_REVISION=day6/drills make local-up` again. If the second is not your commit, the push did not reach GitHub: `git push`.

**2. The alert never fires, or no email comes.** Check the alert itself, then the route:

```bash
promq 'ALERTS{alertname=~"PaymentErrorRateHigh|SagaRolloutStuck"}'
make alerts
```

(`make alerts` port-forwards Alertmanager on 9093 and runs until Ctrl-C; open `http://localhost:9093`.) An alert is in Alertmanager but there is no email: only alerts labelled `team: saga` go to Mailpit, and both rules carry it. A `pending` alert that never becomes `firing` is waiting out its `for:` (5 minutes, or 1 minute for `SagaRolloutStuck`). No `ALERTS` line at all for `SagaRolloutStuck` means `Progressing` is not `False` yet: it takes 180 seconds from the start of the rollout.

**3. The drill image shows `ErrImageNeverPull` or `ImagePullBackOff`.** The image exists on your laptop and on the kind nodes only if `make drill-image` loaded it, and it is built for your CPU architecture. A pod scheduled on a node that does not have it cannot pull it (it is not on GHCR). Load the image again (`$TAG` is the variable from section 2; otherwise read the tag in `deploy/local/values/orders.yaml`) and restart the pod:

```bash
kind load docker-image --name order-saga ghcr.io/jmmorell/k8s-order-saga/orders:$TAG
kubectl --context kind-order-saga -n shop rollout restart deploy/orders
```

You should see `deployment.apps/orders restarted`, and the new pod pulls nothing. `make drill-image` itself needs a clean tree and builds a new tag from `HEAD`, so use it only for a fresh drill.

**4. The ScaledObject is not Ready.**

```bash
kubectl --context kind-order-saga -n shop describe scaledobject payments
kubectl --context kind-order-saga -n keda logs deploy/keda-operator --tail=30
make policy-test
```

`READY False` with a message about the NATS endpoint means KEDA cannot reach `nats.platform.svc.cluster.local:8222`: the NATS Service must expose the monitoring port, and `nats-ingress` must admit the KEDA operator ([ADR 0012](adr/0012-keda-autoscaling-on-nats-lag.md)). `make policy-test` checks both and the KEDA metrics API, and prints `POLICY OK` when it all works. A `FAILED` HPA with `no metrics` means the metrics API server pod in `keda` is not running.

**5. The node does not come back.**

```bash
docker ps -a --filter name=order-saga
docker start "$NODE"
kubectl --context kind-order-saga get nodes
```

You should see the container `Up` and the node `Ready` within a minute or two. If the container is up and the node stays `NotReady`, give it a couple of minutes for the kubelet to rejoin; `docker restart "$NODE"` often helps. If the node does not recover at all, the last resort is `make local-down && ARGOCD_REVISION=day6/drills make local-up`, which rebuilds the cluster (you lose the data and the clean timeline, not the repository).

**6. `make drill-image` says the working tree is not clean.** It needs everything committed (the tag names the code that was built). `git status --short` lists what is left; untracked evidence or notes from an earlier drill are the usual cause, so commit them (section 1 does).

## 7. Before you leave

The drills must leave no trace on `main` or in the workload:

```bash
git diff main --stat
git grep -n -e 'drill-[0-9a-f]' -e 'FAILURE_RATE: "1"' -- deploy
kubectl --context kind-order-saga -n argocd get applications.argoproj.io -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status
kubectl config current-context
```

You should see, in order:

1. Only the files you intended: day 6's code and docs, the evidence under `docs/evidence/drills/`, and the revert pairs (which cancel out in the diff). In `deploy/local/values` only `keda.yaml`, `nats.yaml` and `payments.yaml` differ from `main`, and `internal/orders` does not differ at all.
2. No output from `git grep`: no `drill-<sha>` tag and no `FAILURE_RATE: "1"` is left in `deploy`.
3. All eight Applications `Synced` and `Healthy`, with `payments` at one replica.
4. `kind-order-saga`.

Stop the port-forwards in your terminals with Ctrl-C. After the pull request merges, run `make local-up` (without `ARGOCD_REVISION`) so Argo CD tracks `main` again; otherwise every Application shows an error once the branch `day6/drills` is deleted. Then read the drafts when they arrive, and see the [day-6 checkpoint in the README](../README.md#day-6-checkpoint).

## Going further

[ADR 0012](adr/0012-keda-autoscaling-on-nats-lag.md) records why `payments` scales on consumer lag instead of CPU, and why only `payments`. [ADR 0010](adr/0010-gitops-pull-model.md) explains the pull model that makes Git the only lever, and its two exceptions. The day-3 version of the payment outage, with the SLO and the alert rules explained, is in the [day-3 tour](day3-tour.md).
