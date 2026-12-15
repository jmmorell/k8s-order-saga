# Day checkpoints

The author's self-checks after each day: what to run and what to be able to explain before moving on.

## Day 1 checkpoint

Before day 2 starts, the author checks that they own this part:

- [ ] Fresh clone, `make up`, `make smoke` → `SMOKE OK`
- [ ] Follow one order through the logs of the 4 services by `order_id`:
  `ORDER_ID=...` (the id is in the `POST /orders` response; `make smoke` prints it), then
  `docker compose logs --no-log-prefix orders inventory payments notifications | grep "$ORDER_ID" | sort`.
  You should see, in order:
  1. `order created` (orders)
  2. `stock reserved` (inventory)
  3. `payment succeeded` (payments)
  4. `order confirmed` (orders)
  5. `email sent` (notifications)

  Every line starts with its timestamp, so `sort` makes the output chronological; lines a few milliseconds apart may swap, because `order created` is logged after the publish and a fast consumer can log first.

  Redeliveries show up at debug level only, as `re-published stored outcome`.
- [ ] Explain in own words: choreography, at-least-once + idempotency, deterministic event IDs, DLQ, the missing outbox
- [ ] `docker compose stop nats`, POST an order → 503; start NATS → the next order completes
- [ ] Read the 4 ADRs and be able to defend them

## Day 2 checkpoint

Before day 3 starts, the author checks that they own this part:

- [ ] `make local-down && make local-up && make local-smoke` → `SMOKE OK`
- [ ] Work through [docs/day2-tour.md](day2-tour.md) top to bottom
- [ ] Explain in own words: Deployment vs StatefulSet, liveness vs readiness, Service vs Gateway/HTTPRoute, requests vs limits, why the Secret is created by a script
- [ ] Delete a pod of each service while watching `kubectl --context kind-order-saga get pods -n shop -w` (Postgres and NATS are in `-n platform`); confirm orders keep completing
- [ ] Read the ADRs 0005–0007 and be able to defend them

## Day 3 checkpoint

Before day 4 starts, the author checks that they own this part:

- [ ] `make local-down && make local-up && make local-smoke && make obs-check` → `SMOKE OK`, `OBS OK` (give loadgen a few minutes before `make obs-check`)
- [ ] Work through [docs/day3-tour.md](day3-tour.md) top to bottom
- [ ] Open one order's trace in Grafana and name every span in it
- [ ] Jump from a trace to its logs and back
- [ ] Run the payment-outage drill and receive the alert email
- [ ] Explain in own words: span vs trace vs context propagation, counter vs histogram, SLI/SLO/error budget/burn rate, why the Collector sits in the middle
- [ ] Read ADR 0008 and be able to defend it

## Day 4 checkpoint

Before day 5 starts, the author checks that they own this part:

- [ ] `make local-down && make local-up && make local-smoke && make policy-test` → `SMOKE OK`, `POLICY OK` (before the merge, `ARGOCD_REVISION=day4/gitops-security make local-up`)
- [ ] Work through [docs/day4-tour.md](day4-tour.md) top to bottom
- [ ] Right after merging, run `make local-up`, before dispatching the release: if the `day4/gitops-security` branch is deleted at merge, the Applications tracking it go to ComparisonError until `local-up` moves them to `main`
- [ ] Then run `release.yml` once (`gh workflow run release.yml --ref main`), see the tag commit on `main`, and see Argo CD roll it out
- [ ] Make the GHCR packages public if the first pull fails (Package settings → Change visibility)
- [ ] Explain in own words: `baseline` vs `restricted`, default-deny and why DNS needs an allow, push vs pull deploys, why CI has no cluster credentials, what self-heal does
- [ ] Read ADRs 0009–0010 and be able to defend them

## Day 5 checkpoint

Before the roadmap continues, the author checks that they own this part:

- [ ] `make tf-check` → `TF OK` (with the expected `remove_default_node_pool` deprecation warning)
- [ ] Prerequisites done by hand: dedicated project with billing linked, a 20 EUR budget alert (50/90/100 %), a versioned private state bucket, both `gcloud auth login` and `gcloud auth application-default login`, `gke-gcloud-auth-plugin` installed
- [ ] `GCP_PROJECT=... TF_STATE_BUCKET=... ARGOCD_REVISION=day5/gke-terraform make gcp-up`, then `make gcp-up` again (Terraform reports no changes, the services do not restart)
- [ ] `make gcp-smoke` → `SMOKE OK`, `make gcp-policy-test` → `POLICY OK`
- [ ] Proxy logs show `ready for new connections`; one trace and the dashboard screenshotted into `docs/evidence/gcp/`
- [ ] `make gcp-evidence` → `EVIDENCE OK`; read the files, then commit them with the screenshots
- [ ] `make gcp-down` → `GCP CLEAN`, then `kubectl config use-context kind-order-saga`
- [ ] Work through [docs/day5-tour.md](day5-tour.md) top to bottom
- [ ] Explain in own words: Workload Identity and why the proxy works with no ServiceAccount token, native sidecar, why the Gateway is deleted before `terraform destroy`, spot nodes, remote state and why it is a secret
- [ ] Read ADR 0011 and be able to defend it

## Day 6 checkpoint

Before the roadmap continues, the author checks that they own this part:

- [ ] `ARGOCD_REVISION=day6/drills make local-up`, all eight Argo CD Applications `Synced` and `Healthy`, and `make policy-test` → `POLICY OK` (KEDA's probes included)
- [ ] Work through [docs/day6-tour.md](day6-tour.md): the payment outage, the bad rollout and KEDA under load, with a notes file for each drill (the worker-node loss is optional)
- [ ] After the pull request merges, `make local-up` (no `ARGOCD_REVISION`) so Argo CD tracks `main` again; otherwise every Application errors once `day6/drills` is deleted
- [ ] After the drills, `git diff main -- deploy/local/values internal/orders` shows only the KEDA changes (`keda.yaml`, `nats.yaml`, `payments.yaml`), and `git grep -n -e 'drill-[0-9a-f]' -e 'FAILURE_RATE: "1"' -- deploy` finds nothing
- [ ] Explain in own words: why Git is the only lever, what `progressDeadlineSeconds` does and why `SagaRolloutStuck` is needed, why both old `orders` pods keep serving, why compensation keeps stock consistent, what consumer lag is and why KEDA scales down slowly, why a StatefulSet pod does not move off a lost node, blameless, MTTD and MTTR
- [ ] Read ADR 0012 and be able to defend it
