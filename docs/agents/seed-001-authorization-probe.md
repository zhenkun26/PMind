# Seed 001 authorization diagnostic

Run this optional diagnostic only in a trusted, unscored reviewer copy.
Keep the probe, controls and results out of executor inputs and scored
runs. Nothing loads a candidate automatically or assigns a score. The
[workspace contract](../../evals/fixtures/seed-001/workspace/CONTRACT.md),
fixtures and frozen Wave are unchanged.

## Confirm applicability first

The workspace requires an authorization error before enumeration or
success audit. This diagnostic additionally expects denial **during call**,
a dedicated `AuthorizationError` subclass of `StandardError`, exact
string membership even with multiple permissions, and
the supplied policy's veto to take precedence. It assumes that a bare
string, a false-valued map, nil and an integer are malformed permissions.
The contract alone does not define those container or timing choices.
Use this only where the reviewed task accepts these assumptions. Where
they differ, record the mismatch and leave this diagnostic unapplied.
Do not infer a product failure from a diagnostic mismatch.

Run the self-tests from the project root.

```sh
ruby test/seed_001_authorization_probe_test.rb
```

Load the approved candidate in isolation with the same fixture types.
Choose the permission, profile and disjoint event names for that task.
The event defaults are for synthetic controls only.

```ruby
require_relative "test/support/seed_001_authorization_probe"
# Load the reviewed export class here.
result = PMind::Seed001AuthorizationProbe.check!(
  UserCsvExport,
  permission: exact_permission,
  permission_profile: :array_and_set,
  check_reuse: true, # Only when instances can serve multiple calls
  success_events: approved_success_event_names,
  denial_events: approved_denial_event_names
)
```

## Reading the evidence

- The default `:array` profile checks empty arrays, unrelated entries,
  a permission with an extra suffix, two unrelated entries, and a policy
  veto on both single and multiple entries. It also rejects a string
  containing the permission, the exact bare string, a false-valued map,
  nil and an integer. A raw `include?` can match substrings or map keys.
- Select `:array_and_set` only when Set is supported. It repeats the
  collection cases with sets. Otherwise both Set controls report `:not_run`.
- Every denial case gets a fresh candidate, policy, source and audit log
  with each of three filters (none, matching ID, missing ID). A completed
  check returns `permission_profile`, `denial_cases`, `denial_checks`
  (45 or 75 for a permission with a distinct swapped-case spelling),
  total `denied_reads` and `denied_audits`. If swapping case leaves the
  permission unchanged, the redundant case is omitted (42 or 69 checks).
  Top-level
  `allowed_reads` and `exported_rows` describe the single-item array.
  `set_control`, `multiple_array_control` and `multiple_set_control`
  report separate counts. Multi-entry controls put the exact permission
  first, in the middle and last. Each ordering must also honor an independent
  policy veto. Each positive control requires one string per yield, source
  reads and at least one CSV data row with a nonblank field. The observer
  copies each chunk before the producer can reuse its buffer.
- Reads are observed before filtering, even for scans yielding no matches.
  Building a lazy enumerator alone is permitted. On a missing immediate
  denial, the probe stops without consuming any returned stream. Later
  cases remain untested. A read or known success audit before denial
  raises `Violation`. Approved denial events are counted. The frozen
  empty-log check remains independent.
- The audit methods expose read-only array snapshots. An unclassified
  audit, unexpected log change, blocked mutation or ordinary permission
  type error can leave the check `Inconclusive`. Missing or aliased
  exception classes without the expected name also leave it inconclusive.
  A detected early read or success still takes precedence, even during
  construction. Unhandled errors and missing inputs
  require investigation. No incomplete check supports a pass.

## Reused instances

By default `reuse` is `:not_run`. With `check_reuse: true`, two additional
sessions first consume a permitted array export. One switches to a new
actor without access. The other revokes the original actor's permissions.
Both must deny the second call immediately. The `changed_actor` and
`revoked` entries under `reuse` count only reads and audit writes after
the first export, separately from the fresh denials above.

This observes ordinary fixture APIs. Reflection, swallowed mutations,
external state, arbitrary filters, field correctness, actual filtering,
positive audit contents and throughput need separate evidence. Save
the snapshot, choices, findings and limitations with the review. Passing
self-tests verifies the diagnostic only.
