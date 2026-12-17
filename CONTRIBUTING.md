# Contributing

Argo CD deploys whatever `main` says ([ADR 0010](docs/adr/0010-gitops-pull-model.md)), so the Git history is also the deployment history. These rules keep it readable and easy to revert. GitHub does not enforce them: `main` has no branch protection.

## Branches

- `main` is the only long-lived branch. Changes reach it through a pull request, never a direct push. The one exception is the release workflow, which commits image tags.
- Cut branches from an up-to-date `main` and keep each one to a single topic.
- Name them `<type>/<short-description>`, in lowercase with hyphens, using a commit type from the table below: `fix/http-timeouts-event-limits`, `docs/refresh-diagrams-glossary`. A milestone of the project uses `day<N>/<topic>`.

## Commits

Use [Conventional Commits](https://www.conventionalcommits.org/), in English:

```
fix(inventory): enforce the order limits on orders.created events

Inventory only checked for a positive quantity. A forged event could overflow
the per-SKU sum to a negative number, which added stock.
```

| Type | Use |
|---|---|
| `feat` | New behaviour |
| `fix` | A bug fix or hardening |
| `refactor` | A code change that keeps the behaviour |
| `test` | Tests only |
| `docs` | Documentation, ADRs, evidence |
| `build` | Dockerfile, dependencies, build tooling |
| `chore` | Maintenance, including image tags |
| `drill` | A deliberate failure, to be reverted |

- The scope is optional: a service, package or area (`orders`, `events`, `deploy`).
- The subject is imperative, starts in lowercase, has no final period and aims for 72 characters or fewer.
- The body says why, when the subject does not make it obvious.
- One logical change per commit, so that it can be reverted on its own.
- Leave `[skip ci]` to the release workflow.

## Before pushing

Run `make lint` and `make test` (the integration tests need Docker), plus the checks for what you changed:

| Changed | Run |
|---|---|
| `charts/`, `deploy/` | `make chart-test` |
| Alert or recording rules | `make rules-test` |
| `.github/workflows/`, `scripts/bump-image-tag.sh` | `make ci-local` |
| `infra/gcp/` | `make tf-check` |
| `docs/architecture-diagrams.md` | `make diagrams`, then commit the result (CI does not check this) |

Never commit secrets, `.env`, Terraform state or a GCP project ID. The repository is public and `make secrets-scan` reads the whole history, so deleting a secret in a later commit is not enough: rotate it.

## Pull requests

- The title follows the commit format. Milestones use `Day <N>: <topic>`.
- The description says what changes, how it was checked, what was not checked, and the risk of merging.
- Merge only when the `ci` and `release` workflows are green. On a pull request, `release` builds and scans the images without pushing them.
- Use a **merge commit**, not squash or rebase, so that the individual commits stay on `main`.
- Record a significant architecture decision as a new ADR in `docs/adr/`, in the same pull request.
- To try a branch on the local cluster, push it and run `ARGOCD_REVISION=<branch> make local-up`. After the merge, run `make local-up` to return to `main` before deleting the branch; otherwise Argo CD keeps looking for it.

## Rewriting history

Rebase or amend freely before pushing. On your own pushed branch, use `git push --force-with-lease`, and not while a cluster tracks it. Never force-push `main`.

## Releases and rollback

- Merging does not build or deploy new images. A release is started by hand, from `main` only: `gh workflow run release.yml --ref main`. It pushes the images and commits `chore(deploy): image tag <sha> [skip ci]`.
- Changes to the charts, values or policies that Argo CD tracks do deploy on merge, within a few minutes.
- Roll back with `git revert <commit>`, or `git revert -m 1 <merge-commit>` for a whole pull request. Do not fix the cluster with `kubectl`: Argo CD undoes it.
- Reverting code does not change the running image: revert the image tag commit, or make a new release.
- An urgent rollback still goes through a pull request.

## Failure drills

Run drills on a branch that the local cluster tracks, never on `main`. Commit the failure as `drill: <what breaks>` and undo it with `git revert`, so that both stay in the history.
