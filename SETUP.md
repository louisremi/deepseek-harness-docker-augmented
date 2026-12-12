# Repository setup (one time)

Only needed when setting up this repository, or a fork of it, from scratch.
Day-to-day use is in [README.md](README.md) and [docs/install.md](docs/install.md); development is in
[AGENTS.md](AGENTS.md).

## Steps

1. **Docker Hub:** secrets `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` (access
   token with read/write). The first publish creates the public repository
   `louisremi/deepseek-harness-augmented`.
2. **Renovate** runs as a private GitHub App of your own (Settings → Developer
   settings → GitHub Apps → New GitHub App):
   - Webhook: uncheck *Active* (the URL is then no longer required). No
     callback URL, no setup URL. *Only on this account*.
   - Repository permissions: Contents, Pull requests, Issues, Workflows,
     Commit statuses = read & write; Checks = read-only; Metadata = read-only
     (mandatory).
   - Create it, generate a private key, then **Install App** on this
     repository only. Without the installation, the workflow fails with
     `Not Found … get-a-repository-installation-for-the-authenticated-app`.

   Then set the variable `RENOVATE_APP_CLIENT_ID` (the app's Client ID) and
   the secret `RENOVATE_APP_PRIVATE_KEY` (the `.pem` content).
   [renovate.yml](.github/workflows/renovate.yml) mints a one-hour token from
   them on each run.
3. **Settings:** enable *Automatically delete head branches*. Add branch
   protection on `main` requiring the status checks `validate` and `images`
   (the aggregate of the eight variant × arch builds), **including for
   administrators**, so nobody pushes to `main` or merges past a red build.
4. **Required review** (Settings → Rules → Rulesets → New branch ruleset):
   target the default branch, rule *Require a pull request before merging*
   with 1 required approval and *Dismiss stale approvals* on. In the bypass
   list add, both **For pull requests only**:
   - the Renovate app, so Renovate can merge its own green PRs directly without
     a review (Renovate cannot approve its own PRs, and GitHub's native
     auto-merge ignores ruleset bypasses, so [renovate.yml](.github/workflows/renovate.yml)
     re-runs via `workflow_run` as soon as `CI` passes);
   - *Repository admin*: GitHub does not let you approve your own PR, so on a
     repository with a single maintainer the admin merges their own PRs with
     *Merge without waiting for requirements to be met (bypass rules)*. This is
     a deliberate click on each PR, never a direct push (the status checks
     above still apply).

   A ruleset, not the classic protection's review setting, because only
   rulesets can exempt an app on a personal repository.

## The same settings via `gh`

```bash
R=louisremi/deepseek-harness-docker-augmented
gh repo edit $R --delete-branch-on-merge
gh secret set DOCKERHUB_USERNAME -R $R; gh secret set DOCKERHUB_TOKEN -R $R
gh variable set RENOVATE_APP_CLIENT_ID -R $R
gh secret set RENOVATE_APP_PRIVATE_KEY -R $R < ~/Downloads/<app-slug>.*.private-key.pem
gh api -X PUT repos/$R/branches/main/protection --input - <<'EOF'
{"required_status_checks":{"strict":false,"contexts":["validate","images"]},
 "enforce_admins":true,"required_pull_request_reviews":null,"restrictions":null}
EOF
# The app's numeric ID is not exposed by the API for a private app: read it
# from the "Add bypass" suggestions of a new ruleset (Integration, actorId).
APP_ID=<renovate-app-id>
gh api -X POST repos/$R/rulesets --input - <<EOF
{"name":"main: require a pull request review","target":"branch","enforcement":"active",
 "conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},
 "bypass_actors":[
   {"actor_id":5,"actor_type":"RepositoryRole","bypass_mode":"pull_request"},
   {"actor_id":${APP_ID},"actor_type":"Integration","bypass_mode":"pull_request"}],
 "rules":[{"type":"pull_request","parameters":{
   "required_approving_review_count":1,"dismiss_stale_reviews_on_push":true,
   "require_code_owner_review":false,"require_last_push_approval":false,
   "required_review_thread_resolution":false}}]}
EOF
```

## Releases

Publishing needs no extra secrets: `ci.yml` pushes with the Docker Hub secrets
above and creates releases with the workflow's own `GITHUB_TOKEN`
(`contents: write` on the `publish` job only). A release created by hand
(`gh release create "$(scripts/next-tag.sh)" --generate-notes`) is built from
its commit, which must be on `main`, and must be tagged `<X-rN>-augmented.<N>`
(the default variant's tag; CI publishes the four variant tags for that N).
If a guard rejects it, the release stays on GitHub with no image: delete it
(`gh release delete <tag> --cleanup-tag`) and create it again. Releases whose
name is not `<X-rN>[-bwrap.<B>]-augmented.<N>` (the bwrap form names releases
made before the variant split) or whose commit is not on `main` are ignored
when CI looks for the previous release.
Optionally add a tag ruleset (Settings → Rules) restricting who may create
`*-augmented.*` tags, since a release triggers a publish. Its pattern must
follow `TAG_SUFFIX` in [scripts/tag-scheme.sh](scripts/tag-scheme.sh) if the
scheme is ever renamed.

## Afterwards

With `enforce_admins` on, your own direct pushes to `main` are refused too.
Work through PRs: another collaborator approves them, or, as the only
maintainer, merge your own with the bypass option once CI is green.

To check the setup, run the Renovate workflow once by hand (Actions → Renovate
→ Run workflow, optionally with *Dry run*). PRs should appear as opened by
`<app-slug>[bot]` and auto-merge once `validate` and `images` are green.
