# Day 7: portfolio README (design)

## Intent

Someone browsing the author's GitHub profile opens this repository and, in about a minute, understands what the project is and what it demonstrates. An overview, not a manual: the detail stays in the repository, one click away.

## Goals

- `README.md` fits on roughly one or two screens (60 to 90 lines of Markdown).
- The visitor sees: what it is, the architecture, real screenshots, what each day demonstrates, the key decisions, how it was built with AI agents, and what comes next.
- Nothing is lost: every current README section survives in `docs/`, with working links.

## Non-goals

- No GitHub Pages site, no new diagrams beyond what exists, no changes to code or deploy.
- No postmortems (the author decided on day 6 not to write them); the README links the drill evidence instead.

## Anti-goals

- A README that still reads as a to-do list (checkpoints with empty boxes on the front page).
- Claims the repository cannot back: every statement links to a file, an ADR or evidence.

## Approaches

- **A. Short README, detail moved to `docs/` (chosen).** The front page is an overview; the run instructions and checkpoints move to `docs/`. Clean first impression, nothing lost.
- **B. Summary prepended to the current README.** Cheapest, but the visitor still faces 300 lines and open checkboxes.
- GitHub Pages: dropped, too much for an overview.

The author chose A.

## The README, top to bottom

1. **Title and one-paragraph pitch:** five Go services running an order saga by choreography over NATS JetStream, deployed to Kubernetes (kind locally, GKE once) with GitOps, observability, security policies, failure drills and autoscaling on lag. The CI badge.
2. **Architecture:** one Mermaid diagram (GitHub renders it), adapted from `docs/diagrams/01-cluster-overview.mmd` or the saga flow, whichever reads better at a glance; a link to `docs/architecture-diagrams.md` for the other eleven.
3. **Screenshots:** a saga trace in Grafana/Tempo spanning the services, and the saga dashboard. Captured from the kind cluster, stored under `docs/images/`.
4. **What it demonstrates:** one line per day (services and compose; kind, Helm, Gateway API; OpenTelemetry, SLO and alerts; Pod Security, NetworkPolicies, CI and Argo CD; GKE, Cloud SQL and Terraform; failure drills, a real JetStream incident and KEDA), each linking to its tour or evidence.
5. **Decisions:** the existing ADR table, unchanged.
6. **Built with AI agents:** the code was written by AI agents under the author's direction; what the author owned (direction, decisions, reviewing, running the drills). Drafted by the builder, wording confirmed by the author.
7. **Cost:** the day-5 GKE run from the billing report (December 2026, by service, EUR): Compute Engine 0.26, Kubernetes Engine 0.21, Networking 0.07, Cloud SQL 0.02; usage 0.56 in total, all of it covered by credits, so 0.00 paid. Local runs on kind cost nothing. The billing CSV is not committed (it names the project and the billing account).
8. **Roadmap (iteration 2):** four to six items taken from `docs/backlog.md` and the known limitations (the outbox first).
9. **Run it:** three commands (`make up`/`make smoke`, `make local-up`) and a link to the full guide.

## Where the rest goes

- `docs/guide.md`: the current sections "The saga", "Run it", "Run on Kubernetes (kind)", "Observability", "Security", "Deploy from Git", "Run on GKE", "Failure drills and autoscaling", "Delivery semantics" and "Known limitations", moved as they are, with relative links fixed.
- `docs/checkpoints.md`: the six day checkpoints, as they are.
- Any link into the moved README sections (tours, ADRs, docs) is repointed.

## Constraints

- English, like the rest of the repository.
- No GCP project ID, bucket name or email in screenshots or text.

## Left to the builder

- Which diagram to adapt, and the exact wording of the pitch and the day lines.
- Screenshot framing (time range, panels), as long as no secret or project ID is visible.
