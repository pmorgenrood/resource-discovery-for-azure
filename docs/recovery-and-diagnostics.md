# Recovery & diagnostics features

This document covers the targeted-collection, recovery, and diagnostics features
that are **not** described in the main README. They exist so that when a large
multi-subscription run has a partial failure (one collector errors, or a
subscription's consumption/metrics pull is interrupted), you can repair just the
missing piece instead of re-running the whole tenant.

Applies to build **3.2.2** and later.

For a run that lost its network to Azure (how long it waits, what it keeps, and
which command to run afterwards), see
[Network loss during a run](network-resilience.md).

Contents:
- [The problem these solve](#the-problem-these-solve)
- [`-Service` — targeted collector selection](#-service--targeted-collector-selection)
- [`-ObfuscationDictionary` — seed tokens from a prior run](#-obfuscationdictionary--seed-tokens-from-a-prior-run)
- [`Merge-RecoveryData` — splice a recovery run back in](#merge-recoverydata--splice-a-recovery-run-back-in)
- [Recovery recipes](#recovery-recipes)
- [Diagnostics logs](#diagnostics-logs)
- [Reveal.ps1 — resilient un-masking](#revealps1--resilient-un-masking)

## The problem these solve

A full run can be long. When one part fails partway — a single collector throws
on a bad record, or a subscription's consumption/metrics pull hits a transient —
the report is produced but is **missing** that slice. Re-running the entire
tenant to recover one service or one subscription's billing is wasteful. These
features let you re-collect only the missing slice and splice it back into the
original bundle so the result looks like a clean first run.

## `-Service` — targeted collector selection

`ResourceInventory.ps1 -Service <name[,name...]>` runs **only** the named
service collectors instead of all of them. Names are the collector file base
names (e.g. `VirtualMachines`, `Streamanalytics`, `AKS`, `StorageAcc`); matching
is case-insensitive.

- Multiple names are accepted: `-Service Streamanalytics,AKS`.
- **Fail-loud:** if any explicitly named `-Service` value is not a real
  collector (a typo, or absent from a recovery inventory), the run stops with a
  clear error listing the unmatched name(s) and the valid ones — rather than
  silently collecting a subset.
- `-Service` scopes **inventory collection only**. The metrics and consumption
  phases are independent and still run for the whole subscription (governed by
  `-SkipMetrics` / `-SkipConsumption`).

This is the mechanism used to re-collect a single failed collector for recovery.

`-Service AVD` also runs `AVDUsers` (the AVD user counts of the same host
pools); `-Service AVDUsers` runs only the counts. `Merge-RecoveryData -Service
AVD` (below) takes both keys too.

`Run-AllSubscriptions.ps1 -Service <name[,name...]>` passes the names to every
subscription's run, so one command collects them in every subscription the
wrapper collects. Every name must be a collector, or the wrapper stops with
exit code 1 before it signs in. It keeps its own resume state, so
`-Resume`, `-ResumeFailedOnly` and a plain rerun of the same command continue
only that run. Under `-Obfuscate` it needs `-SubscriptionID` and that
subscription's `-ObfuscationDictionary` (below): one subscription per command.

## `-ObfuscationDictionary` — seed tokens from a prior run

`ResourceInventory.ps1 -Obfuscate -ObfuscationDictionary <path>` preloads the
obfuscation maps from a previous run's `ObfuscationDictionary_*.json` so that
identical real values yield the **same** `prod_`/`nonprod_` tokens as that
earlier run.

This is what makes a scoped recovery run's output splice cleanly into the
earlier bundle: without it, each run mints fresh random tokens and the recovered
rows would not line up. New real values not present in the seed still get fresh
tokens, so determinism is *extended*, never broken.

The obfuscation pass runs over the **full** Resource Graph result set up front,
so a resource's token is present in the dictionary even if the collector that
would have processed it failed. That is why seeding a recovery run reproduces the
original tokens for the failed service's resources.

> The dictionary is **local-only** and never included in the shared ZIP. The
> recovery flow needs the copy from the original run's output folder on your
> machine.

## `Merge-RecoveryData` — splice a recovery run back in

Defined in `Functions/RecoveryMerge.Functions.ps1`. Dot-source the file, then
call the function. It takes an incomplete ("gap") bundle and a scoped recovery
run's bundle and produces one clean rebuilt bundle (inventory JSON, consumption
CSV, metrics JSON, regenerated HTML, fresh ZIP).

```powershell
. ./Functions/RecoveryMerge.Functions.ps1
Merge-RecoveryData `
    -GapBundlePath      "<incomplete run's folder>" `
    -RecoveryBundlePath "<scoped recovery run's folder>" `
    -OutputPath         "<new empty folder>" `
    [-Service <name[,name...]>] `
    [-RecoverConsumption] `
    [-RecoverMetrics]
```

It recovers **three independent dimensions**, each from the recovery bundle:

| Dimension | Control | Default |
|-----------|---------|---------|
| Inventory service key(s) | `-Service` (default: every service key the recovery inventory contains) | spliced in |
| Consumption CSV | `-RecoverConsumption` | **carried forward from the gap bundle** unless the switch is set |
| Metrics file(s) | `-RecoverMetrics` | **carried forward from the gap bundle** unless the switch is set |

Behaviour:

- **Inventory splice** adds/replaces the recovered service keys in the gap
  inventory. If `-Service` explicitly names a key that is not in the recovery
  inventory (total or partial miss), it **fails loud** rather than silently
  dropping it. `-Service AVD` also takes `AVDUsers` when the recovery inventory
  holds it, as the recovery run's `-Service AVD` collected both.
- **`-RecoverConsumption` / `-RecoverMetrics`** whole-file replace those files
  with the recovery bundle's copies (metrics are rebased to the output bundle
  name, batch suffixes preserved). Each fails loud if the recovery bundle lacks
  the file. Without the switch, the gap bundle's copy is carried forward
  byte-for-byte (the default, unchanged behaviour).
- **An empty recovery file replaces nothing.** A consumption CSV with no row, or a
  metrics file that is empty, holds no record or is no readable JSON, is left out,
  and a warning names it and the reason. The gap bundle's data then stays:
  `ConsumptionSource` or `MetricsSource` is `gap`.
- **Failed metric queries do not replace good ones.** A record with `MetricError`
  true holds no value. When metric queries of the recovery failed, or some of its
  metrics files are left out, its metrics are taken only if they hold at least as
  many good records as the gap bundle's, and at least one. When they are taken, the
  records of the failed queries go along, and a warning says how many there are.
- **Only the report's own files are taken.** A folder can hold more than one run
  (`-OutputDirectory` used again). The consumption CSV and the metrics files are
  taken only when their name has the `<ReportName>_<stamp>` of the inventory that
  is merged (a metrics file has its batch number too: `__<number>`). Any other is
  left out and named in a warning, as it cannot be told whose it is; when a switch
  asks for a file and only such ones are there, the merge stops before it writes
  anything.
- The return object reports `MergedServiceKeys`, `ConsumptionSource`
  (`gap`/`recovery`), and `MetricsSource` (`gap`/`recovery`) for confirmation.
- The obfuscation dictionaries are merged (local-only, never zipped).
- **Masking must match.** The merge stops, before it writes or zips anything,
  when only one of the two bundles has an `ObfuscationDictionary_*.json`
  (one run was masked and the other was not), or when the two dictionaries
  share no `ResourceIdMap` token (the recovery run was not seeded with the gap
  dictionary). The error names the bundle to fix. Re-run that bundle with
  `-Obfuscate` and `-ObfuscationDictionary <the other bundle's dictionary>` into a
  new folder, or put a moved dictionary back in its folder, then run the merge
  again pointed at it. When the recovery already used the gap dictionary and the
  merge still stops (the gap bundle is itself a merge of two maskings, for
  example), collect the gap bundle again with `-Obfuscate`, then run the recovery
  with the new bundle's dictionary. When the gap dictionary is from an older version
  that gave each id one token instead of a masked path, a recovery run with it
  gets new ids every time (it warns that the seeded ids "were not kept"), so the
  error says instead: collect the gap bundle again with `-Obfuscate`, run the
  recovery with the new bundle's dictionary, and merge those two. When Azure no
  longer answers for the dates of the gap bundle, the two bundles stay valid
  apart: a merge that stops changes nothing in them. A reused `-OutputDirectory`
  still holds the old run's files, including its dictionary, so the merge would
  stop again.
  When one of the two runs found no resources, its `ResourceIdMap` is empty and
  no resource can carry two masked ids, so the merge goes on. It warns when the
  two dictionaries share no masked token in any map but the subscription ones: the recovery run was
  probably not seeded, and a subscription, a resource group or a tag value can
  then carry two tokens in the merged bundle.
  When neither bundle has a dictionary, the merge also stops if either
  inventory holds masked rows (tokens, `prod_`/`nonprod_` and a GUID, in the ids),
  and the error names that bundle. A masked bundle that `Reveal.ps1` turned back in
  part counts as masked, so it is not joined with a plain one. A few resources really
  named like a token do not stop two plain bundles; a bundle where more than half of
  the resources, or their groups, are named so does. A masked run writes its dictionary in its report folder,
  outside the report zip, so a bundle taken from the zip alone has none: put
  the dictionary back in that bundle folder, then run the merge again.

## Recovery recipes

### A single inventory collector failed on a subscription

Symptom: the run summary shows a collector failure for a subscription; that
service's key is present but **empty** in the report. A collector named
**partly collected** (for example the AVD user counts, after their retries)
did not fail outright: its key holds the rows it read, and the same recipe
collects it again. A collector is also named partly collected when it wrote
errors that did not stop it.

```powershell
# 1. Re-collect just that service, seeded from the original dictionary
./ResourceInventory.ps1 -TenantID <t> -SubscriptionID <s> -Obfuscate `
    -ObfuscationDictionary "<original dict for that sub>" `
    -Service <FailedService> -SkipMetrics -SkipConsumption

# 2. Splice it back in
. ./Functions/RecoveryMerge.Functions.ps1
Merge-RecoveryData -GapBundlePath "<original folder>" `
    -RecoveryBundlePath "<step 1 folder>" -OutputPath "<new folder>"
```

### A subscription's consumption pull was interrupted

See [consumption-data.md → Recovering from a consumption
crash](consumption-data.md#recovering-from-a-consumption-crash). In short:
re-run the subscription with consumption enabled (drop `-SkipConsumption`), then
`Merge-RecoveryData … -RecoverConsumption`.

### Both at once

Re-run the subscription with the failed inventory service collected **and**
consumption/metrics enabled, then merge with the matching switches, e.g.
`Merge-RecoveryData -Service <FailedService> -RecoverConsumption -RecoverMetrics …`.

## Diagnostics logs

Two logs help diagnose partial failures (also summarised in the README):

- **`DebugLog_<ReportName>_<timestamp>.log`** — consolidated **local** debug log:
  per-collector heartbeat (start/finish/failure) plus metrics-phase diagnostics
  that previously scrolled past on the terminal. **Local-only**, never added to
  the ZIP (it can contain real names and raw exception text). An `-Obfuscate`
  run writes tokens in it in place of the names and ids it knows (see
  [obfuscation-and-unmask.md](obfuscation-and-unmask.md#what-the-screen-and-the-logs-of-a-masked-run-show)).
- **`Diagnostics_<ReportName>_<timestamp>.log`** — **shareable**, human-readable,
  diagnostics with **no failure message text**. Built on `-Obfuscate` runs and **included in the ZIP**.
  Subscriptions appear as obfuscated tokens. It lists
  phase timings and one-line health entries for collector failures (one that
  wrote some of its rows is marked `(partly collected)`), metrics
  auth-skips, and **consumption failures — including exactly where a consumption
  pull stopped** (`PageAtFailure` / `RecordsCollected`), so a truncated billing
  sheet is obvious rather than inferred. It is a plain `.log` (not `.json`) on
  purpose: it is a log to read, apart from the report data in the `.json` and
  `.csv` files.
  A failure line never holds the error's message (it can name anything). It holds the
  collector, the subscription token and facts read from the error object: the .NET
  exception type, an HTTP status number and an Azure error code on a fixed list. The
  full text stays in the local `DebugLog_*.log`.

If a subscription is **not** listed under a failure heading, that dimension
completed cleanly.

## Reveal.ps1 — resilient un-masking

`Reveal.ps1` turns an obfuscated report back into real values for the fields you
choose. It runs in two modes:

- **Single report:** `./Reveal.ps1 -InputZip <zip> [-DictionaryPath <json>]
  [-Fields ResourceGroup,Subscription,...] [-All]`
- **All subscriptions:** `./Reveal.ps1 [-InventoryRoot <dir>] [-Resume]` — walks
  every per-subscription folder, pairs each obfuscated report with the
  dictionary next to it, reveals each, and consolidates them into one outer ZIP.

Large-run resilience (relevant to recovery):

- **Per-folder 20-minute timeout.** A pathological folder (huge or malformed
  zip) that would otherwise stall the batch is abandoned after 20 minutes,
  recorded as a timeout failure, and the run continues with the next folder.
- **`-Resume`.** Re-runs against the same staging directory and skips folders
  already revealed — so a resumed run doesn't redo completed work and advances
  past a folder that previously stalled.

To diagnose a folder that timed out, reveal it on its own in single-report mode
to surface the underlying error.

---

Related: [Consumption data](consumption-data.md) · [Network loss during a run](network-resilience.md) · main [README](../README.md).
