# Consumer contract (v1)

Task 1 owns this hub only. Consumers keep release_config, lanes, triggers, environments,
checks, runner labels, cleanup/recovery and distribution/publication policy.

## Stable action inputs

The seven app composites accept `repo-root` (default `.`), resolved safely inside
`GITHUB_WORKSPACE` before reading the lock or running helpers. For nested checkouts
set `repo-root: Kotatsu`; `working-directory` and adapter paths are relative to that
app root. `release-record` accepts `expected-source-sha` (default `github.sha`);
every present `sha`, `source_sha`, or `merge_sha` must equal this full SHA, and at
least one source field is required. Stale receipts fail without being uploaded.
`apple-toolchain` accepts major profiles `26`/`27` or a full Xcode version; it
checks Darwin ARM64, matching macOS and iphoneos SDK majors without changing the
global developer selection.

All remote `qtmleap/actions/actions/*@<revision>` references use one full lowercase
40-character SHA. No branch/tag refs. `.github/shared-actions.lock.json` has
`{"revision":"<same SHA>","runtime_files":{"runtime/...":"<sha256>",...}}`.
The file list is exact, including runtime scripts; generate it with
`bun tools/runtime-lock.mjs <revision>`. YAML/lock coherence is checked before use.
No unchecked local override. Local precommit tests alone may use the zero SHA with
an explicitly supplied root, with every digest still checked.

| Action | Inputs | Outputs |
| --- | --- | --- |
| ruby-check | `command`, `working-directory` (default `.`) | none |
| verify-merge | `adapter`, `github-token`, `working-directory` (default `.`) | `sha`, `pr_number` |
| apple-toolchain | `xcode-version`, `developer-dir` | none |
| setup-ruby | `ruby-version` (default `3.4.10`), `working-directory` (default `.`) | none |
| repository-token | `client-id`, `private-key`, `repository` (`match` or `QuantumLeap`) | `token` |
| run-adapter | `adapter`, `operation`, `argv-json` (default `[]`), `working-directory` (default `.`) | none |
| release-record | `name`, `path`, `if-no-files-found` (`ignore`, `warn`, `error`; default `ignore`) | none |
| retry-unacquired | `github-token`, `run-id`, `run-attempt`, `workflows`, `per-branch-workflows` (default empty), `runner-label`, `max-attempts` (default `10`) | none |

`retry-unacquired` is separate: it runs from a `workflow_run` workflow without any
checkout, so it has no `repo-root` and reads no lock. See "Retry of jobs that never
got a Mac" below.

Verify jobs need caller permissions `contents: read`, `pull-requests: read`,
`checks: read`, `actions: read`, a full-history exact-SHA checkout with
`persist-credentials: false`, and the existing self-hosted Linux Docker labels.
Distribution jobs keep the caller's protected environment, concurrency, labels and
precredential/preupload clean-source authorization. The shared verifier does not
replace the consumer's live-source policy gate.

Commands/adapters are trusted caller source, not PR/user input. `adapter` is a
repository-relative Ruby file; `operation` is a lowercase hyphenated identifier;
`argv-json` is an array of strings. v1 adapters accept operation followed by those
arguments. Verify adapters accept no arguments and append sha/pr_number to
GITHUB_OUTPUT using MergeVerifier.write_output. No eval/shell construction of argv.
Cleanup is a **separate caller `if: always()` run-adapter step**, with no secret env.
Dispatch `cleanup` before requiring Bundler/fastlane so a failed frozen install
cannot disable credential-free recovery. setup-ruby exports the verified installed
MRI path before installation; it never falls back to another Ruby version.
Record preservation is another independent `if: always()` step even if cleanup fails.
Only bounded parsed JSON receipts may be recorded, never IPA/key/recovery directories.
A receipt is a nonempty object with scalar values; <=20 files, <=1 MiB/file, <=4096
bytes/string. Accepted fields are `sha`, `source_sha`, `merge_sha`, `pr`, `pr_number`,
`build`, `build_number`, `upload_result`, `version`, `platform`, `uploaded_at`,
`upload_confirmed`, `app_identifier`, `bundle_id`, `file`, `filename`, `sha256`,
`checksum`, `status`, `receipt_id`, `run_id`, `run_attempt`, `artifact_id`,
`notarization_id`, `release_id`, `tag`, `url`, `size`, `created_at`, `confirmed_at`,
`core_sha`, `timestamp`. `core_sha` identifies a dependency and is not a release source
binding; every release `sha`/`source_sha`/`merge_sha` must match expected-source-sha.
Unknown/nested fields and symlinks fail; missing receipts honor the caller setting.
App adapters must map specialized receipts into this nonsecret schema.

CI executes pinned Ruby Docker with source/runtime readonly and only temporary output
writable. Native consumers call the loader template before loading runtime modules.
`QTMLEAP_ACTIONS_ROOT` names the verified runtime repository root outside source;
`QTMLEAP_ACTIONS_REVISION` is the expected full SHA. Both are revalidated, not trusted.
Native cold bootstrap retrieves the exact public Git commit, validates Git objects and
all runtime digests and materializes outside source; it uses no app/dependency token.

## Ruby APIs

After loader verification, require `<QTMLEAP_ACTIONS_ROOT>/runtime/shared_ci` for
the public API (or the individual module). Runtime roots refer to the hub repository
root, not its `runtime` subdirectory. Native actions need an installed Ruby; Linux
Ruby checks/merge verification use Docker. Checkout must set `persist-credentials:
false`. Apple consumers must also pin any shared backmerge reference to the same
revision; tag-pinned backmerge usage outside this rollout is unchanged.

`SharedCI::MergeVerifier.new(config:, env:, event:, api:, git:, sleeper:,
attempts: 6, delay: 10).call -> {sha:, pr_number:}`. Config is an explicit Hash with
`repository`, `branches`, `workflow`, `required_checks` (workflow path => job names),
`record_only_paths`. Empty/invalid config fails closed at construction. API responds
to get(path); Git responds to call(*argv). SharedCI owns credential-free Git children.
`SharedCI::MergeVerifier::Error`, `Api.new(token:)`, `Git.new(directory)` and
`.write_output(path, sha:, pr_number:)` are public. See compatibility template for
factory retaining legacy REQUIRED/Error/Api/Git/initialize/write_output/CLI and
translating shared errors to the consumer error superclass.

`SharedCI.load_legacy(name, app_root:)` loads that app's
`fastlane/lib/release_config.rb` **before** one of the eleven legacy modules.
One app config per Ruby process; switching app roots fails. Existing top-level
legacy APIs are retained. No hub release_config and no inferred app root.
Policy CLI: `ruby runtime/policy_cli.rb <app-root>`;
merge CLI: `ruby runtime/merge_cli.rb <config.json> <app-root>`.

`SharedCI::MacDMG.new(runner:).call(app:, dmg:, team:, identity:, volume:,
app_name:, checksum_path:, key_id:, issuer:, key_path: nil, key_content: nil)`
returns final SHA256. Supply exactly one ASC key source; decoded key_content is
written mode 0600 to a private temporary directory and deleted on every exit.
The injected runner receives `(credential_free_environment, argv)` and returns
stdout or raises. Shared lifecycle verifies Developer ID/team, notarizes/staples/
assesses app, stages named app and Applications symlink, creates UDZO, signs,
notarizes/staples/assesses/verifies DMG (including hdiutil verify after stapling)
and hashes final bytes. checksum_path contains `digest  basename\n`, not JSON;
DMG creation refuses overwrite. setup-ruby exports job-owned outside-source
`FL_REPORT_PATH` and `FASTLANE_SKIP_DOCS=true` alongside its owned Bundler config.
Children use `Environment.child(provided_env)` and `unsetenv_others: true`; omitted
noncredentials are not inherited, agent sockets/registry credentials are scrubbed. Adapters retain
entitlements/icons/Sparkle validation and all build/promote/physical evidence,
R2/website destination and publication decisions. The runtime never publishes.

## Retry of jobs that never got a Mac

GitHub cancels a job after about 15 minutes when no hosted runner is available.
`actions/retry-unacquired` reruns the failed jobs of such a run. The caller is a small
workflow on `workflow_run` / `completed`. **GitHub only starts it from the file on the
default branch.** Caller permissions are `actions: write` (rerun), `checks: read`
(annotations) and `pull-requests: read` (is the PR still open at this commit).

```yaml
on:
  workflow_run:
    workflows: [Integration, Deployment]
    types: [completed]
permissions: {}
jobs:
  retry:
    if: github.event.workflow_run.conclusion != 'success'
    runs-on: ubuntu-latest
    permissions: { actions: write, checks: read, pull-requests: read }
    steps:
      - uses: qtmleap/actions/actions/retry-unacquired@<FULL_SHA>
        with:
          github-token: ${{ github.token }}
          run-id: ${{ github.event.workflow_run.id }}
          run-attempt: ${{ github.event.workflow_run.run_attempt }}
          workflows: .github/workflows/integration.yaml .github/workflows/deployment.yaml
          per-branch-workflows: .github/workflows/integration.yaml
          runner-label: xcode-27
```

A run is rerun only when all of these hold; everything else is left alone.

1. The event's attempt is still the current one, it is completed, and it is below
   `max-attempts`. This is checked again right before the rerun.
2. The run is a `push` or `pull_request` run of a listed workflow path.
3. At least one job was never acquired, and every other job succeeded or was skipped.
   "Never acquired" needs all of: conclusion `cancelled`, the `runner-label` label, no
   runner, no steps, the annotation "The job was not acquired by Runner of type hosted
   even after multiple attempts", and no annotation about a cancellation.
4. No newer run of the same workflow is listed, on any branch, for any event and in any
   state: branches often ship to the same app, and a run may have uploaded before it
   failed. For workflows in `per-branch-workflows` only newer runs of the same branch and
   event count. List only workflows without side effects there. A pull request must be
   open with this head commit. For a push, no other run of the workflow may be waiting.

Every job of attempt N must carry `run_attempt` N ("Re-run failed jobs" lists finished
jobs again with a new id and the new number), and every list must hold exactly
`total_count` different records. A list that changes while it is read is read again, up
to three times.

**These are reads, not locks.** A newer run can be created after the last check and before
the rerun request. The caller's concurrency groups must make that harmless:

- A group with side effects needs `queue: max` and `cancel-in-progress: false`. The
  default keeps one waiting run, and a rerun would evict it. GitHub keeps up to 100
  waiting runs and does not guarantee their order, so the job itself must refuse an older
  revision (see below). actionlint 1.7.12 does not know `queue` yet; ignore that one
  message for that one file.
- A group with `cancel-in-progress: true` needs a separate group for reruns, for example
  by appending `${{ github.run_attempt > 1 && format('-rerun-{0}', github.run_id) || '' }}`.
  A newer push then no longer stops a rerun that is already active.

A retry is best effort and can be missed. A refusal is a green run with the reason in the job summary. An API error or malformed
answer reruns nothing and fails the job, so the lost retry is visible.

Upload jobs must not trust the rerun. Before using credentials they call
`SharedCI::HostedRunner::RerunGuard.verify!(api:, repository:, run_id:, attempt:, sha:,
branch:, workflow:, job_name:, label:)`, which reads every earlier attempt from the API
and raises `SharedCI::HostedRunner::Error` unless `job_name` was never acquired in all of
them, no job id appears in two attempts, and no newer run of the workflow is listed on any
branch. A newer manual run counts too, even if it would not upload. It needs
`actions: read` and `checks: read`. Call it again where the policy is enforced; never pass
its result along as a variable or output. It cannot notice a list that GitHub serves
consistently out of date, so the job must also compare its commit with the live branch tip
right before the upload, inside a concurrency group that serializes uploads. The tip check
covers only the job's own branch. First attempts do not use this guard: if two branches
ship to one app, their first attempts can still upload in either order.
Workflow-level job names must be unique for the guarded job.

## Pin publication gate

No final consumer pin exists until Codex reviews/publishes the hub. Verify any
new official third-party SHA before activation. Placeholder third-party pins are
not permitted: unavailable official pins block the affected action explicitly.
Tests and Docker actionlint must pass before publication; see README.

User runner-label simplification: retain macos-26/macos-27 profiles, but caller runs-on uses only [self-hosted, macos-26] or [self-hosted, macos-27]. Remove redundant macOS/ARM64 labels; existing runtime toolchain validation remains.

Central behavioral suites ship in runtime/test/legacy and are covered by the runtime digest lock. Consumers set SHARED_CI_TEST_APP_ROOT and delegate to these verified files; native cold bootstrap needs no unverified test download. Hub test/legacy files are forwarding entrypoints.
