# securesign-pqc ci

Reusable workflows and scripts for the securesign-pqc lanes: the forks of the sigstore projects, the SecureSignPQC operator and its catalog.

## How the workflows connect

Rounded boxes are PRs and red hexagons are where a maintainer approves. Every other step runs by itself once its checks pass.
A merge that changes nothing an image is built from, such as a ci pin or a carried workflow, pushes no image and opens no bump.

### Upstream to the alpha channel

```mermaid
flowchart LR
  upstream[("upstream")] -->|"sealhouse-sync<br/>06:17"| mirror["fork main<br/>upstream mirror"]
  mirror -->|replay carries| syncpr(["sync PR<br/>rhtas/sync"])
  syncpr -->|"PR lane green<br/>sealhouse-sync fast-forwards"| rhtas["fork rhtas/main"]
  rhtas -->|merge lane| image[("fork image<br/>ghcr.io")]
  image -->|sealhouse-bump| bumppr(["operator bump PR<br/>images.env"])
  update["sealhouse-bump-update"] -.->|rebuild on main| bumppr
  bumppr -->|"sealhouse-bump-update: bot-merge.sh<br/>green, bot-signed, its image's digest only"| opmain["operator main"]
  opmain -->|"merge lane<br/>upgrade test"| alpha[("pqc-catalog:alpha")]
  alpha -->|sealhouse-catalog| record[("pqc-catalog repo<br/>alpha/head.env")]
  alpha -.->|"sealhouse-nightly<br/>08:40"| nightly["e2e, soak, scans"]

  classDef gate fill:#fde2e1,stroke:#c0392b,color:#000
  classDef pr fill:#e8f0fe,stroke:#1a73e8,color:#000
  class syncpr,bumppr pr
```

The PR lane runs a caller's e2e tests on a runner of their own, beside the unit tests and linters; the `pr / pr` check the rulesets require passes once both have. The operator's merge lane pushes the operator, bundle and candidate catalog once, runs the upgrade test on each Kubernetes minor `images.lock` pins a kind node for, each on its own runner, and moves `pqc-catalog:alpha` only when every minor passed. The operator's caller holds one concurrency group over the whole run, and the promotion refuses an alpha that moved since the publish.

Bumps go one at a time, each rebuilt on the operator's main when main moves, so a bump of one image never conflicts with another's. A red bump waits for a maintainer and holds no other, unless it failed only at the PR lane's Replaces step and main has since merged a replaces PR: then it is tried once on main; a newer image closes the older bump of the same image.

### A ci change

```mermaid
flowchart LR
  cipr(["ci PR"]) --> review{{"maintainer review"}}
  review -->|squash| cimain["ci main"]
  cimain -->|sealhouse-repin| pinpr(["ci-pin PRs<br/>forks and operator"])
  pinpr -->|"sealhouse-bump-update: bot-merge.sh<br/>green, bot-signed, pin only"| callers["fork rhtas/main<br/>operator main"]
  callers -.->|"a fork's new image"| bumppr(["operator bump PR"])

  classDef gate fill:#fde2e1,stroke:#c0392b,color:#000
  classDef pr fill:#e8f0fe,stroke:#1a73e8,color:#000
  class review gate
  class cipr,pinpr,bumppr pr
```

A bot PR merges only as tested on the branch it lands on. On a fork, `bot-merge.sh` brings the oldest green bot PR that rhtas/main has moved past up to date, or one that failed only at Replaces before rhtas/main merged a replaces PR,, one at a time and only once no other bot PR is running its checks; its lane hands off to the next run, which merges it. On the operator, `bump-update.sh` does this for main.

### A library fix in a fork

```mermaid
flowchart LR
  fix["fork rhtas/main<br/>library fix"] -->|"sealhouse-replaces 07:23<br/>release-library.sh"| tag[("fork module tag")]
  tag --> invpr(["replaces.lock PR on ci"])
  invpr --> review{{"maintainer review"}}
  review -->|auto-merge| lock["ci replaces.lock"]
  lock -->|"sealhouse-replaces<br/>replace-consumers.sh"| reppr(["replaces PRs<br/>consumer forks"])
  reppr -->|"sealhouse-bump-update: bot-merge.sh<br/>green, bot-signed, go.mod and go.sum only"| consumers["consumer rhtas/main"]

  classDef gate fill:#fde2e1,stroke:#c0392b,color:#000
  classDef pr fill:#e8f0fe,stroke:#1a73e8,color:#000
  class review gate
  class invpr,reppr pr
```

A `replaces.lock` line is `<module> <fork module> <fork release> <drop when> <reason>`, the reason running to the end of the line. Its drop condition is `upstream>=vX.Y.Z`, or `upstream-pr=N` for a fix upstream has as PR `N`, met once a plain upstream release tag holds the PR's merge. A change only the fork has, with no upstream PR, is `carry=N`, `N` being the fork's own merged PR: upstream can never meet it, so the line stays until a maintainer deletes it or sets it to `promote=vX.Y.Z`. The PR lane checks that the PR is merged on the line's fork. The timer's `sealhouse-replaces` run lists the lines whose condition upstream has met, with the release that met it. The report shows each line, how far upstream is with its condition, and which forks' `go.mod` files have its replace.

Deleting a line takes its consumers back to the version their own `go.mod` requires, which may lack the fix. To move them to the upstream release instead, a maintainer sets the line's drop condition to `promote=vX.Y.Z`, which ci's PR lane accepts only for an upstream release tag the fork holds. The lanes read ci main's `replaces.lock` with their pinned scripts, so the PR lane also refuses a `promote=` line until every fork and the operator pins a ci that reads it. From the merge on, `sealhouse-replaces` runs `replace-promote.sh`:

1. Every fork and the operator that replaces the module, or builds with a version below the release, gets a PR, `replaces/promote-<module>-<release>`, that drops the replace and runs `go get` to the release. A fork's is the `<drop>` carry `UPSTREAM: <drop>: Take <module> <release>`, its `Go-Get` trailers redone by each sync until upstream requires the release itself. Bot-merge merges them as it does replaces PRs; a red one is reported, and holds the line; one its base has moved away from is opened again.
2. While the line is promoted, a consumer that requires the release or newer needs no replace: the Replaces step passes it, `apply-replaces.sh` drops its replace rather than add one, and a sync drops a replace that a carry's `Go-Get` bump takes past the fork release.
3. Once no consumer still replaces the module or builds below the release, the run opens a ci PR deleting the line, which merges on a maintainer's approval.

### A vulnerability with a fix

```mermaid
flowchart LR
  scan["sealhouse-nightly<br/>govulncheck, every repo"] -->|"a module's fix<br/>vuln-fix.sh"| vpr(["vulns PRs<br/>forks and operator"])
  vpr -->|"sealhouse-bump-update: bot-merge.sh<br/>green, bot-signed, go.mod and go.sum only"| fixed["fork rhtas/main<br/>operator main"]
  scan -->|"Go's fix<br/>vuln-trend"| gowatch["sealhouse-watch<br/>watch-pr.sh"]
  gowatch -->|"once HI_GO_BUILDER has it"| gopr(["watch PR on ci<br/>tools.lock and HI_GO_BUILDER"])
  gopr -->|"sealhouse-bump-update: bot-merge.sh<br/>green, bot-signed, what watch.lock lets it move"| cimain["ci main"]

  classDef gate fill:#fde2e1,stroke:#c0392b,color:#000
  classDef pr fill:#e8f0fe,stroke:#1a73e8,color:#000
  class vpr,gopr pr
```

A fork's fix is a `<drop>` carry with `Go-Get` trailers, which each sync redoes until upstream has the fix. `sealhouse-bump` opens no bump for an image whose commit reaches a vulnerability with a fix.

A fix bakes first: ci takes it once its release, or for Go's own fixes the Go release, is `DAYS` old in `vulns.lock`, 7 by default. Until then the PR, the Go watch and the bump gate all wait. A vulnerability `vulns.lock` names is taken as soon as its fix is out.

### A stale pin

`sealhouse-watch` runs `hack/watch.sh` at 10:15, after the nightly's scans, which checks every `images.lock` pin against its line in `watch.lock`: `<pin> <policy> <note>`. `follow` pins track their tag and are stale once it has a newer `version` label or a build `STALE_DAYS` (7) newer; Hummingbird rebuilds its tags about daily. `release` pins are stale once the repository tags a newer `vX.Y.Z`, and a `minor` family once it tags a newer minor, which is pinned as a new line. `none` says why a pin is not watched. A `follow` or `release` note starts with the other files that pin the image, as `<repo>:<path>` words, ci's or the operator's, the path a glob. Go is stale when `HI_GO_BUILDER` builds with another Go than `GO` in `tools.lock`, or when a newer Go fixes a vulnerability the last scan's `vuln-trend` rows reach.

`hack/watch-pr.sh` then opens a sealhouse-bot PR on ci, `watch/<hash>`, taking every stale pin: a pin moves to the image the watch offers and ci's files the note names move with it; a `minor` family gains its new minor's pin and a version in the nightly's matrix; `GO` moves to the Go `HI_GO_BUILDER` builds with, its checksum from go.dev. A Go fix waits until the builder's tag has it. The operator's files take ci's merged pins in a PR of their own, the run after ci's merges. A newer watch PR closes the one it supersedes, and one with nothing left to take is closed. Its green lane hands off to `sealhouse-bump-update`, whose `bot-merge.sh` merges it if it changes only what `ci` main's `watch.lock` lets the watch move: on ci a watched pin by its policy, the ci files its note names, a minor family's new pin and matrix version, and `GO`; on the operator, the files the notes name moving to ci main's pins, brought up to date with main first. Anything else waits for a maintainer. The nightly is the first to run a new base image. A stale pin is no failure; the run fails when the watch cannot tell, or an open watch PR's checks failed. The PR lane's `watch.sh --check` refuses an `images.lock` pin without a `watch.lock` line, and a note's file that does not exist in ci.

### An upstream PR in a fork

A fork carries an upstream PR that has not been released as an `UPSTREAM: <N>: <subject>` commit, one commit per PR, with a line in ci's `carries.lock`: `<fork> <N> <head>`, the PR head it was taken from. The PR lane refuses a carry without its line, so the line merges on ci first. Each sync replays the carry and asks upstream about the PR:

- merged into the commit being synced, the replay should come out empty and the carry drops; if it still changes something, or conflicts, that fork's sync stops;
- `<fork> <N> <head> remove` drops the carry from the next sync, for a PR upstream merged differently or one no longer wanted;
- a fork PR with a later `UPSTREAM: <N>:` commit, the delta to the PR's new head, folds into the carry; `replaced-by <M>` on `<N>`'s line folds `<N>`'s carry into `<M>`'s.

A fork that stops does not hold back the others. The sync run then fails, and ends by naming each fork that stopped with the errors it printed, also shown as annotations and in the run's summary. A sync notes a `carries.lock` line whose carry has gone, for its PR to delete. The report shows each carried PR's state upstream, and links the changes since the carried head.

## Workflows

| Workflow | Trigger | Acts as |
|---|---|---|
| `sealhouse-timer` | its previous run, after the `timer` environment's wait; reports' `sealhouse-tick` when no run is waiting | the job token; sealhouse-dispatch for the operator |
| `sealhouse-sync` | 06:15 starts syncs; a sync PR's lane, and every six hours, finish green ones | sealhouse-sync |
| `sealhouse-repin` | push to `main` | sealhouse-bot |
| `sealhouse-bump` | a fork's merge lane | sealhouse-bot |
| `sealhouse-bump-update` | a ci-pin, replaces, vulns, bump or watch PR's lane; a sync fast-forward; the operator's merge lane; every six hours | sealhouse-bot |
| `sealhouse-catalog` | the operator's merge lane | sealhouse-bot |
| `sealhouse-replaces` | 07:30; `replaces.lock` push; dispatch | sealhouse-sync tags, sealhouse-bot opens PRs |
| `sealhouse-nightly` | 08:45; the e2e, soak and rebuilds only when their inputs changed or weekly | the job token; sealhouse-bot opens vulns PRs |
| `sealhouse-watch` | 10:15 | the job token records the trend; sealhouse-bot opens watch PRs |
| `sealhouse-report` | every hour: today so far, and yesterday until it is final | the job token reads; sealhouse-bot commits to reports |
| `pr.yaml`, `merge.yaml`, `sync-merge-guard.yaml` | called from each repo's `sealhouse-*.yaml`, pinned to one ci commit | the caller; lanes hand off through sealhouse-dispatch |

Times are UTC, from `schedule.lock`. GitHub's own schedules started hours late or not at all, so `sealhouse-timer` keeps its own time: each run starts each workflow whose time has passed with no run it started for that time, then starts the next run, a `timer link`, which waits in the `timer` environment (a 13 minute wait timer, `main` only), then up to five minutes more for the quarter hour, before it does the same. A link that did not wait fails rather than start another. Reports' `sealhouse-tick` is the only GitHub schedule left; when it fires and no link is waiting, it starts the timer again. A missed time runs once, late, and a cancelled run is started again. The timer's runs are named `timer <time>`; a run started by hand is not, and leaves the timer's alone. The operator's `sealhouse-resilience` runs at 09:45 the same way. Times are on the quarter hour, when the timer runs; a link that comes late runs at once and the next one is back on the quarter hour.

`hack/status.sh` prints what waits on a maintainer, the active runs, the timer chain and the open PRs across the org.
