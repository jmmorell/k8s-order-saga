# Day 7 Portfolio README Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Turn `README.md` into a one-minute overview for visitors from the author's GitHub profile, moving the detail into `docs/` without losing anything.

**Architecture:** Documentation only. The current README body moves verbatim into `docs/guide.md` (run instructions, platform sections, semantics, limitations) and `docs/checkpoints.md` (the six day checkpoints), with relative links rewritten; a new short README links to them. Two screenshots go under `docs/images/`.

**Tech Stack:** Markdown, Mermaid (rendered by GitHub), PNG screenshots.

**Spec:** `docs/superpowers/specs/2026-12-15-day7-portfolio-readme-design.md`

## Global Constraints

- English, like the rest of the repository.
- No GCP project ID, bucket name or email in screenshots or text.
- `README.md`: 60 to 90 lines of Markdown, not counting the Mermaid block.
- Nothing is lost: every current README section survives in `docs/`, with working links.
- No changes to code, charts, deploy files or scripts.
- Branch: `day7/portfolio-readme` (already created from `main` at `f301aef`).

## Review Focus

- A relative link that worked from the repository root breaks once its section moves one level down into `docs/` (`docs/adr/...` must become `adr/...`, `scripts/...` must become `../scripts/...`). Pinned by the link check in Task 1 and Task 2.
- Another document deep-links a README anchor that no longer exists (`docs/day6-tour.md` links `../README.md#day-6-checkpoint`; the day 2 to 5 tours say "the Day N checkpoint in the README" in prose). Pinned by the anchor check in Task 1.
- A screenshot shows a secret, a password field, or the GCP project ID. Pinned by the inspection step in Task 3.
- The README links an image that does not exist yet (Task 2 runs before Task 3). Pinned by the final link check in Task 3.
- The Mermaid block fails to render on GitHub (unquoted labels with parentheses or `<br/>`). Pinned by the mermaid-cli render in Task 2.

The link check used throughout (run from the repository root; prints nothing and exits 0 when every relative link target and every `README.md#anchor` exists):

```bash
python3 - <<'EOF'
import re, os, sys, glob
def anchors(path):
    out=set()
    for line in open(path):
        m=re.match(r'^#+\s+(.*)', line)
        if m:
            a=m.group(1).strip().lower()
            a=re.sub(r'[^\w\- ]','',a).replace(' ','-')
            out.add(a)
    return out
bad=0
files=['README.md']+glob.glob('docs/*.md')
for f in files:
    text=re.sub(r'```.*?```','',open(f).read(),flags=re.S)
    for t in re.findall(r'\]\(([^)\s]+)\)', text):
        if re.match(r'(https?:|mailto:|#)', t): continue
        path,_,anc=t.partition('#')
        p=os.path.normpath(os.path.join(os.path.dirname(f),path))
        if not os.path.exists(p): print(f'{f}: missing {t}'); bad=1; continue
        if anc and p.endswith('.md') and anc not in anchors(p): print(f'{f}: missing anchor {t}'); bad=1
sys.exit(bad)
EOF
```

---

### Task 1: Move the detail into `docs/guide.md` and `docs/checkpoints.md`

**Files:**
- Create: `docs/guide.md`, `docs/checkpoints.md`
- Modify: `docs/day6-tour.md:594` (the `../README.md#day-6-checkpoint` link), `docs/day2-tour.md:512`, `docs/day3-tour.md:654`, `docs/day4-tour.md:556`, `docs/day5-tour.md:359` (the prose "the Day N checkpoint in the README"), `docs/backlog.md:7` ("documented in the README")

**Interfaces:**
- Produces: `docs/guide.md` with these H2 sections in this order, headings unchanged from the current README: "The saga", "Run it", "Run on Kubernetes (kind)", "Observability", "Security", "Deploy from Git", "Run on GKE (Google Cloud)", "Failure drills and autoscaling (day 6)", "Delivery semantics", "Known limitations". `docs/checkpoints.md` with the six "Day N checkpoint" H2 sections, headings unchanged. Task 2 links both files and these anchors.

- [ ] **Step 1: Create `docs/guide.md`**

Title `# Guide`, one sentence saying this is the full how-to-run and how-it-works reference behind the README, then the ten sections above copied verbatim from `README.md` (the current file at `f301aef`). Rewrite every relative link for its new location: `docs/X` → `X`, any other repository path `P` → `../P`. Leave URLs and in-page anchors alone. The README intro paragraphs (lines 1 to 9) and the "Decisions" table stay out: Task 2 rewrites them.

- [ ] **Step 2: Create `docs/checkpoints.md`**

Title `# Day checkpoints`, one sentence saying these are the author's self-checks after each day, then the six "Day N checkpoint" sections copied verbatim, links rewritten as in Step 1.

- [ ] **Step 3: Repoint the references**

`docs/day6-tour.md`: `../README.md#day-6-checkpoint` → `checkpoints.md#day-6-checkpoint`. In the day 2 to 5 tours, "the Day N checkpoint in the README" → "the [Day N checkpoint](checkpoints.md#day-n-checkpoint)". `docs/backlog.md:7`: "documented in the README" → "documented in [the guide](guide.md#known-limitations)".

- [ ] **Step 4: Check nothing was lost**

Run: `git show f301aef:README.md | grep '^## ' ; grep -h '^## ' docs/guide.md docs/checkpoints.md`
Expected: every H2 of the old README except "Decisions" appears in the second list.

Run: the link check from Review Focus.
Expected: no output, exit 0. (README.md still holds the old text at this point, which is fine.)

- [ ] **Step 5: Commit**

```bash
git add docs/guide.md docs/checkpoints.md docs/day2-tour.md docs/day3-tour.md docs/day4-tour.md docs/day5-tour.md docs/day6-tour.md docs/backlog.md
git commit -m "docs: move the run guide and day checkpoints out of the README"
```

### Task 2: Write the new README

**Files:**
- Modify: `README.md` (rewritten)

**Interfaces:**
- Consumes: `docs/guide.md` and its anchors, `docs/checkpoints.md` (Task 1).
- Produces: image references `docs/images/saga-trace.png` and `docs/images/saga-dashboard.png`, which Task 3 creates.

- [ ] **Step 1: Rewrite `README.md` with these sections, in order**

1. `# k8s-order-saga`, the CI badge (`https://github.com/jmmorell/k8s-order-saga/actions/workflows/ci.yml/badge.svg`, linking to that workflow), and one paragraph: five Go services running an order saga by choreography over NATS JetStream, deployed to Kubernetes (kind locally, GKE once) with GitOps, observability, security policies, failure drills and autoscaling on consumer lag.
2. `## Architecture`: one Mermaid `flowchart` adapted from `docs/diagrams/01-cluster-overview.mmd` (or `03-saga-the-order-flow.mmd` if it reads better at a glance), at most about 30 lines; a link to `docs/architecture-diagrams.md` for the other diagrams.
3. `## Screenshots`: `![A saga trace across the services in Grafana Tempo](docs/images/saga-trace.png)` and `![The saga dashboard in Grafana](docs/images/saga-dashboard.png)`, each with a one-line caption.
4. `## What it demonstrates`: one bullet per day, each with a link: day 1 services, idempotent handlers and Docker Compose (`docs/guide.md#run-it`); day 2 kind, one generic Helm chart, Gateway API (`docs/day2-tour.md`); day 3 OpenTelemetry, Tempo/Loki/Prometheus, SLO and alerts (`docs/day3-tour.md`); day 4 Pod Security, default-deny NetworkPolicies, CI and Argo CD (`docs/day4-tour.md`); day 5 GKE, Cloud SQL via Auth Proxy and Workload Identity, Terraform (`docs/day5-tour.md`, `docs/evidence/gcp/`); day 6 failure drills, a real JetStream incident and its fix, KEDA scaling on NATS lag (`docs/day6-tour.md`, `docs/evidence/drills/`).
5. `## Decisions`: the current ADR table, unchanged (links stay `docs/adr/...`).
6. `## Built with AI agents`: the existing line "The code in this repository was written by AI agents under the author's direction." plus two to four sentences on what the author owned: choosing the scope and the architecture, approving every design and ADR, reviewing the work, running the tours, the GKE run and the drills, and handling the JetStream incident. Mark the paragraph for the author to confirm before the pull request.
7. `## Cost`: a table, EUR, from the December 2026 billing report for the day-5 GKE run: Compute Engine 0.26, Kubernetes Engine 0.21, Networking 0.07, Cloud SQL 0.02, usage total 0.56, all covered by credits, paid 0.00. One line: local runs on kind cost nothing.
8. `## Roadmap (iteration 2)`: four to six bullets from `docs/backlog.md` and the old "Known limitations": the transactional outbox first, then picks such as a version marker on JetStream streams, a JetStream-level `nats` readiness check, shellcheck in CI, drill 3 (node loss) and the postmortems.
9. `## Run it`: `make up` and `make smoke` (Docker Compose), `make local-up` (kind), each one line, then links to `docs/guide.md` and `docs/checkpoints.md`.

- [ ] **Step 2: Check length and links**

Run: `awk '/^```mermaid/{m=1} !m{n++} /^```$/{if(m){m=0}} END{print n}' README.md`
Expected: between 60 and 90.

Run: the link check from Review Focus.
Expected: only `README.md: missing docs/images/saga-trace.png` and `README.md: missing docs/images/saga-dashboard.png` (Task 3 creates them).

- [ ] **Step 3: Check the Mermaid block renders**

Run: `npx -y @mermaid-js/mermaid-cli -i README.md -o /tmp/readme-check.md` (renders every Mermaid block in the file; `scripts/diagrams.py` only extracts, it does not render).
Expected: renders without a parse error.

- [ ] **Step 4: Commit**

```bash
git add README.md
git commit -m "docs: README as a one-minute portfolio overview"
```

### Task 3: Screenshots

Done by the controller with the author: Grafana needs the author's sign-in, so the author takes the screenshots.

**Files:**
- Create: `docs/images/saga-trace.png`, `docs/images/saga-dashboard.png`

- [ ] **Step 1: The author takes the screenshots**

With the kind cluster up and `loadgen` running: `make grafana`, sign in, then (a) Explore → Tempo, a trace of one confirmed order showing spans from `orders`, `inventory`, `payments` and `notifications`; (b) the saga dashboard over the last 30 minutes. Crop to the Grafana content, light or dark theme as the author prefers, saved at those two paths, each under 1 MB.

- [ ] **Step 2: Inspect them**

Open both images. Expected: no password, token, project ID or email visible; the trace shows at least four services.

- [ ] **Step 3: Final link check**

Run: the link check from Review Focus.
Expected: no output, exit 0.

- [ ] **Step 4: Commit**

```bash
git add docs/images/saga-trace.png docs/images/saga-dashboard.png
git commit -m "docs: saga trace and dashboard screenshots"
```
