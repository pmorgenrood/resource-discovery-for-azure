# Consumption (billing/usage) data — how it works

This document explains how Resource Discovery for Azure (RDA) collects the
consumption data that lands in `Consumption_<ReportName>_<timestamp>.csv`, what
each column means, what is deliberately **not** included, how it is obfuscated,
and how to recover a subscription whose consumption pull failed partway through.

The consumption phase runs unless you pass `-SkipConsumption`.

## Where the data comes from

RDA calls the Azure Billing cmdlet **`Get-UsageAggregates`** (from the
`Az.Billing` module). This returns metered **usage quantities**, not billed
cost (see [What is NOT included](#what-is-not-included)).

Per subscription, the collector:

- Sets the time window to the **last 31 days, ending at the start of yesterday**
  (`ReportedStartTime = today − 31 days`, `ReportedEndTime = yesterday`, both
  floored to midnight), where today is the UTC date of the run, so every host
  collects the same days for the same moment.
- Requests **`Daily`** aggregation granularity with **`ShowDetails = $true`**
  (so per-resource instance data is included).
- Pages through the results using the API's **`ContinuationToken`** until there
  are no more pages.
- Writes each page to the CSV as it goes (`Export-Csv -Append`), so rows are
  flushed incrementally rather than held in memory to the end.

### Up-front consumption data check

Before any inventory or metrics work, both entry points check that every
subscription in the run (every one the up-front role check found readable;
the others are skipped) returns at least one usage row with a quantity above
zero for this same window, and stop with exit code 1 if one does not, unless
the up-front role check confirmed the usage permission for it (it then passes
with a warning and an empty consumption sheet). The window is worked out
once per run (`Get-ConsumptionWindow` in `Functions/Common.Functions.ps1`)
and both the check and the phase use that one value: a direct run computes it
before the check, and `Run-AllSubscriptions.ps1` computes it before its check
and passes it to every `ResourceInventory.ps1` it starts
(`-ConsumptionWindowStart` / `-ConsumptionWindowEnd`). So a subscription
collected after midnight, hours after the check, still collects the window
that was checked. For a direct `-ResourceGroup` run, the check counts only
the usage rows of that resource group, by the same test the phase uses to
keep rows (`Test-ConsumptionResourceUriInResourceGroup`). The check calls the
API that `Get-UsageAggregates` wraps, with the same window and options and the
subscription in the request path, up to 8 subscriptions at a time, so it
switches no Azure context. See
[Consumption data check](../README.md#consumption-data-check-up-front) in the
README.

### Authentication pre-check

Before paging, the phase verifies a usable Azure context/token exists
(`Test-DataPlaneAuthReady`). `Get-UsageAggregates` silently returns **zero**
records when the token is missing, which would otherwise leave an empty
consumption sheet that looks like "this tenant has no billing data." If the
check fails, RDA attempts **one** reconnect; if that still fails it logs a loud
error, records the subscription in the run health, and skips only the
consumption phase (the rest of the inventory continues). In a
`Run-AllSubscriptions.ps1` run, the main summary marks that subscription's row
**consumption incomplete** (see below).

### Transient-failure retry

Each page request is retried up to **3 times, with exponential backoff (2, 4
and 8 seconds)**, unless the failure is one a retry cannot change: access
refused (401, 403, or an error that says access was denied), a sign-in that
cannot be used (an expired or invalid token, one that needs the user, or an
error that says to run `Connect-AzAccount`), a bad request (400) or not found
(404, or an error that says it could not be found), named by the error or by
an error inside it. Every other failure is retried, for example 429
throttling, a timeout, a server error (5xx), a transfer cut off part-way
(`Error while copying content to a stream`), a sign-in service error that
names only its code, or an error that is not recognised. The **same** page is retried (the previous page's
`ContinuationToken` is preserved), so no rows are duplicated or skipped. This
is the rule the up-front consumption data check uses. Either way
a page that still fails is handled by the per-subscription failure path (see
[Recovering from a consumption crash](#recovering-from-a-consumption-crash)).

### Page limit

One subscription's pull reads at most 10,000 pages (about 10 million rows at the
usage API's page size of up to 1,000 rows). If the API still offers more, the
pull stops there, keeps the rows written so far, and reports that subscription's
consumption INCOMPLETE with a message naming the limit, so a paging token that
never runs out cannot keep a run going without end.

### A pull that Azure ends early

The pull ends when an answer has no `ContinuationToken`. Azure can send such
an answer too early: a full page of 1,000 rows with no next-page marker (or an
empty answer after a full page) while it still holds usage of later days. So
when the last page with rows was full, the phase asks for the days after the
latest usage day it read: reported from the day after it (the window start at
the earliest) to the window end, with the same options, and it reads that
answer's pages until one holds a row of a later day or the pages end. These
rows are read, never written. A row of a later day records the subscription's
consumption INCOMPLETE (`Azure ended the usage pages early: …`), and so does a
check that fails; the next run reads the subscription again whole (under
`Run-AllSubscriptions.ps1`, up to its retry limit). A whole pull already holds
every row reported in that range, none of them of a later day, so the check
never flags a subscription whose usage ends early or arrives late. A pull
whose last page is part-full, or whose last usage day read is the window's
last day, asks for nothing more. The page size of 1,000 rows is what the usage
API sends; Microsoft's documentation does not give it.

## The columns

The CSV has 15 columns. Ten come straight from each usage-aggregation record;
five are derived from the `InstanceData` JSON on each record. A record whose
`InstanceData` is missing or is not JSON is kept: its other columns are as
returned and these five are empty.

| Column | Source | Meaning |
|--------|--------|---------|
| `InstanceData` | usage record (re-serialized) | JSON blob describing the resource the usage belongs to (`Microsoft.Resources.resourceUri`, `location`, `additionalInfo`). Under `-Obfuscate` this is the obfuscated form. |
| `MeterCategory` | usage record | Top-level meter grouping, e.g. `Virtual Machines`, `Storage`, `Stream Analytics`. |
| `MeterId` | usage record | Azure's global meter GUID. Same for every customer using that meter — **not** customer-specific. |
| `MeterName` | usage record | Specific meter, e.g. `Standard Streaming Unit`, `P10 Disks`. |
| `MeterRegion` | usage record | Region the meter applies to. |
| `MeterSubCategory` | usage record | Meter sub-grouping, e.g. `Dv2 Series`. |
| `Quantity` | usage record | **Amount of usage** in the meter's unit (not a cost). |
| `Unit` | usage record | Unit for `Quantity`, e.g. `1 Hour`, `10000 GB`. |
| `UsageStartTime` | usage record | Start of the aggregation interval, written as `M/d/yyyy h:mm:ss tt` with a plain space before `AM`/`PM` (e.g. `3/15/2024 12:00:00 AM`) on every host. |
| `UsageEndTime` | usage record | End of the aggregation interval, in the same format. |
| `ResourceId` | `InstanceData.Microsoft.Resources.resourceUri` | ARM resource URI the usage is attributed to. Under `-Obfuscate`, identifying segments are masked but the ARM path *structure* is preserved (see below). |
| `ResourceLocation` | `InstanceData.Microsoft.Resources.location` | Location of the resource. |
| `ConsumptionMeter` | `InstanceData.Microsoft.Resources.additionalInfo.ConsumptionMeter` | Meter identifier from the resource's additional info (may be empty). |
| `ReservationId` | `additionalInfo.ReservationId` | Reservation the usage was applied to, if any. Masked to `obfuscated` under `-Obfuscate`. |
| `ReservationOrderId` | `additionalInfo.ReservationOrderId` | Reservation order, if any. Masked to `obfuscated` under `-Obfuscate`. |

## What is NOT included

- **Cost / dollar amount.** `Get-UsageAggregates` returns *usage quantity*
  (`Quantity` + `Unit`), not billed cost. There is no price or spend column.
  Deriving spend requires the rate card / Cost Management APIs, which RDA does
  not call. Use `Quantity` × your negotiated rates, or Cost Management, for money
  figures.
- **A dedicated `Subscription` column.** The subscription is embedded in
  `ResourceId` (`/subscriptions/<id>/…`). In a multi-subscription run each
  subscription has its own folder/CSV, so the owning subscription is implicit.
- **Every `additionalInfo` key as its own column.** Only `ConsumptionMeter`,
  `ReservationId`, and `ReservationOrderId` are broken out. Any other
  `additionalInfo` keys remain inside the raw `InstanceData` JSON (column 1) —
  not lost, just not columnarised.

## Obfuscation of consumption data

When `-Obfuscate` is used, consumption is masked with a scheme **separate** from
the inventory obfuscation dictionary:

- `ResourceId` / `resourceUri` is rebuilt segment-by-segment. The subscription
  id, resource group name, and resource name segments are replaced with
  `prod_`/`nonprod_` tokens, but the **ARM path structure is preserved**
  (`/subscriptions/<tok>/resourcegroups/<tok>/providers/<rp>/<type>/<tok>`),
  including the resource provider and type and the `mc_` AKS-managed-RG marker.
  This lets the ingestion dashboard categorise rows (AKS, VMSS, etc.) without
  seeing real identifiers.
- The tokens use per-run caches keyed by the real value, so the same real
  sub/RG/name always maps to the same token **within a run** (deterministic).
- These caches are **independent of** the inventory `ObfuscationDictionary`.
  Consumption tokens are therefore internally consistent but do **not** equal the
  inventory tokens for the same resource — categorisation relies on the path
  structure, not an ID-to-inventory join.
- `ReservationId` and `ReservationOrderId` are flattened to `obfuscated`.

## Per-subscription health and failure-point reporting

Consumption is tracked per subscription. A subscription whose pull fails is
recorded (in `$Global:ConsumptionFailedSubs`) with:

- `Complete = $false`
- `PageAtFailure` — the paged `Get-UsageAggregates` call it stopped on
- `RecordsCollected` — how many rows were written before it stopped
- `ReportFolder` — the name of the report folder the run writes to
- a message ending `… this subscription's consumption is INCOMPLETE`

In a `Run-AllSubscriptions.ps1` run, the main summary marks that
subscription's row **consumption incomplete** (found through `ReportFolder`),
so the obfuscated main summary also says which subscription it is. Both
`Run-AllSubscriptions.ps1` and a direct run of `ResourceInventory.ps1` list
these subscriptions by name and id under **Consumption Failures** at the end
of the run.

On an obfuscated run this is surfaced in the shareable
`Diagnostics_<ReportName>_<timestamp>.log` under **"Consumption
failed/incomplete subscriptions"**, so a truncated billing sheet is obvious in
the shared bundle rather than something you have to infer from a suspiciously
round row count. Subscriptions **not** listed there collected consumption
cleanly (the loop exited because the `ContinuationToken` was exhausted, and a
pull that ended on a full page found no later usage; see
[A pull that Azure ends early](#a-pull-that-azure-ends-early)).

## Recovering from a consumption crash

If a subscription's consumption is incomplete (see the diagnostics log, or a
`Complete = $false` health entry), you do not need to re-run the whole tenant.
The rows already written to the CSV up to the failed page are valid and kept —
you re-collect that subscription's consumption and splice the fresh copy back in.

**Step 1 — re-collect the subscription with consumption enabled.** Seed with the
original run's obfuscation dictionary so the recovered data lines up with the
rest of the bundle. (You can also narrow inventory with `-Service` to keep it
fast; the consumption phase runs for the whole subscription regardless of
`-Service`.)

```powershell
./ResourceInventory.ps1 `
    -TenantID <tenant> `
    -SubscriptionID <the-failed-subscription> `
    -Obfuscate `
    -ObfuscationDictionary "<original ObfuscationDictionary_*.json for that subscription>" `
    -SkipMetrics
```

On the current build the per-page retry makes the fresh pull far more likely to
complete through the transient that truncated the first attempt.

**Step 2 — splice the fresh consumption into the original bundle** with
`Merge-RecoveryData -RecoverConsumption`, which whole-file replaces the
(truncated) consumption CSV with the recovery run's copy:

```powershell
. ./Functions/RecoveryMerge.Functions.ps1
Merge-RecoveryData `
    -GapBundlePath      "<the original subscription's report folder>" `
    -RecoveryBundlePath "<the folder Step 1 produced>" `
    -OutputPath         "<a new empty folder>" `
    -RecoverConsumption
```

The rebuilt bundle has complete consumption; inventory and metrics are carried
over from the original run unchanged, the HTML report is regenerated, and a
fresh ZIP is written. `Merge-RecoveryData` returns `ConsumptionSource = recovery`
so you can confirm the replacement happened.

> Note: consumption uses the per-run token scheme described above, so the
> replaced consumption file is internally consistent and categorises correctly
> even though its tokens differ from the original run's — nothing downstream
> joins consumption tokens to inventory tokens.

See also: [Recovery and diagnostics features](recovery-and-diagnostics.md).
