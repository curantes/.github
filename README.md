# .github

The GitHub settings my repositories share, the script that applies them,
and the [Renovate preset](#renovate) they extend. GitHub has no
account-wide rulesets for personal accounts, so this repository is the
source of truth instead.

GitHub also shows this repository's [`SECURITY.md`](SECURITY.md) in every
repository of mine that doesn't have its own.

## Use

Needs `gh`, logged in with admin rights, and `jq`.

```bash
scripts/repo-settings.sh                      # compare every repo, change nothing
scripts/repo-settings.sh sbx-config           # compare one
scripts/repo-settings.sh --apply sbx-config   # apply, then compare
```

Change a setting here, merge, then apply it. To see what was changed in the
web UI, run the comparison; it also lists public repositories without a
config file. It runs by hand on purpose: GitHub shows a ruleset's bypass list only
to someone who can edit the ruleset, so a scheduled job would need a stored
admin token.

## What every repository gets

[`config/baseline.json`](config/baseline.json):

- `main` changes only by pull request: squash merges, linear history,
  signed commits, resolved review threads, no force-push or deletion.
  No approvals, because I can't approve my own pull requests.
- **Nobody bypasses the rules**, admins included. Tools and agents that use
  my `gh` login would bypass them too. In an emergency, disable the ruleset
  in the web UI and apply again afterwards.
- The pull request's title becomes the commit title. Merged branches are
  deleted. Wiki and projects are off.
- Workflows get a read-only token, and actions must be pinned to a full
  commit SHA. Workflows of outside contributors wait for my approval.
- Secret scanning, push protection and private vulnerability reporting are
  on. Dependabot alerts are on, because Renovate reads them. Dependabot's
  own update pull requests are off.

On a private repository GitHub Free has no rulesets, secret scanning or
private vulnerability reporting, so the script leaves those out until the
repository is public.

**Never name a private repository here: this one is public.** Private
repositories need no file: the script finds them through `gh` and gives
them the baseline. CI can't catch a file that names one, because it has no
access to private repositories. Run the comparison for a new file before
pushing it: it fails if the repository is private.

## What differs per repository

`config/repos/<name>.json`:

| Key | Default | Meaning |
|---|---|---|
| `required_checks` | required | Jobs that must pass, accepted only from GitHub Actions |
| `up_to_date` | `false` | Branches must contain the latest `main`. Not with automerge: every merge would restart the other pull requests |
| `auto_merge` | `false` | Allow auto-merge, for repositories where a bot uses it |
| `signed_commits` | `true` | Require signed commits |
| `actions_create_prs` | `false` | Let workflows open pull requests with the built-in token |
| `note` | | Why the repository differs |

A required check has to report on every pull request. A workflow that a
`paths` filter skips never does, and the pull request waits forever. Skip
the job with `if:` instead, which counts as passed.

## Renovate

[`renovate-config.json`](renovate-config.json) is the shared part of my
Renovate configs. A repository extends it and adds only what differs:

```json
{ "extends": ["github>curantes/.github:renovate-config"] }
```

Renovate suggests this itself when it onboards a new repository.

- **A merge here reaches every repository** on Renovate's next run: they
  follow `main`, not a tag.
- It has no automerge, on purpose. Each repository decides what may merge
  unattended, next to the checks that guard it.
- Its `packageRules` override a repository's top-level settings. To change
  `minimumReleaseAge`, for example, a repository needs a package rule too.
- The weekly lock file PR is exempt from Renovate's PR limits (two new per
  hour, ten open). Renovate handles it last, so other updates could
  otherwise use up the limit and make it wait another week.
- `nix flake check` validates the preset, but not that a preset named in
  `extends` exists.

## Add a public repository

1. Add `config/repos/<name>.json`, at least `{ "required_checks": ["…"] }`.
2. Merge, then run `scripts/repo-settings.sh --apply <name>`.
