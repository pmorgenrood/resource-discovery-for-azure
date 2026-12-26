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
  collects the same days for the same moment. The window is by
  [the time Azure recorded the usage](https://learn.microsoft.com/en-us/powershell/module/az.billing/get-usageaggregates),
  not the time of use, so the first and the last day in the file can hold only
  part of that day's usage. The log names both days (a `Run-AllSubscriptions.ps1` run
  writes that line to each subscription's debug log).
- Requests **`Daily`** aggregation granularity with **`ShowDetails = $true`**
  (so per-resource instance data is included).
- Pages through the results using the API's **`ContinuationToken`** until there
  are no more pages.
- Writes each page to the CSV as it goes, so rows are
  flushed incrementally rather than held in memory to the end.

### Marketplace usage

`Get-UsageAggregates` gives Azure Marketplace usage at most as bare rows with only
a meter ID, and no category, name, unit, offer, plan or tags, so models sold
through Marketplace, such as Anthropic Claude in Microsoft Foundry, can't be told
apart there. Before the usage pages of a subscription, RDA reads the same window
from the **`Microsoft.Consumption/marketplaces`** API, and writes a row for the
Marketplace usage:

- `MeterCategory` is `SaaS`, `MeterSubCategory` is the offer name, and `MeterName`
  is `<offer> - <plan> - <meter>`.
- `MeterId` is the Marketplace meter ID, such as `claude-consumption-units`. Azure
  can leave it out of a record; it is then the meter ID of the bare usage row of
  the same usage (below).
- `ResourceId` is the resource the usage belongs to (for Claude, the Foundry
  account). `ResourceLocation` is the region of a Foundry account. For any other
  resource it is empty, or the region the bare usage row gives when the record has no
  meter ID.
- `Tags` holds the record's tags as JSON. Claude consumption-unit records name the
  model and token type only there, for example
  `{"model":"claude-sonnet-5","usage_type":"input-tokens"}`.
- `DeploymentSku` is the type of the model deployment the `deployment` tag names,
  such as `GlobalStandard` or `DataZoneStandard`, read from the Foundry account.

When Azure sends Marketplace usage without tags, the row has its offer, plan and
unit, and `Tags` and `DeploymentSku` stay empty.

RDA reads the region and model deployments only of a Foundry account
(`Microsoft.CognitiveServices/accounts`) that a kept record names. With
`-ResourceGroup`, a Marketplace record is kept by the same test as a usage row: the
resource group in its resource ID must be the one given.

The file holds no usage twice: each is there as a Marketplace row or as the bare
usage row (no category). Usage that Azure lists only in a Marketplace record without a
meter ID, with no usage row for it, is not in the file. How a record finds its bare row
depends on its meter ID:

- **A record with a meter ID** is written after the last usage page. While it writes
  the usage pages, RDA skips a bare usage row when such a record covers the same
  resource, meter and day (the UTC day the usage starts); a bare row of a day with
  no such record is kept.
- **A record without a meter ID** is written for the bare usage row with the
  same resource, day and quantity, with that row's meter ID, quantity and times. RDA
  holds such bare rows until the last usage page is read, and then writes each record,
  or the bare row when no record takes it, after the other rows. Each
  record and each bare row is used once. When there are more such rows than records and
  they name different meters, a record takes the row of the meter its plan has on other
  days of the window, if only one of the meters is one; else the first row. RDA holds at
  most about 20,000 rows of a subscription at a time (one usage page more at most, about
  11 KB each); above that it matches the rows read so far and writes them. A record that finds no such row is not
  written: its usage is in the file only when Azure sent a bare row of another quantity
  for it, which stays. So usage of the last day can stay
  without a category: the file can hold only part of that day, while the record has the
  whole day. When two records of the same resource, day and
  quantity name different plans, both are written if Azure sent as many bare rows, all of
  one meter; else the bare rows stay, as nothing tells which row is whose.
- **On a day when one resource has records of both kinds**, a record with a meter ID
  covers only a bare row of its own quantity. When it finds none, and the usage pages
  have another bare row of its resource, meter and day, the record is not written.
- **A monthly plan charge** (`isRecurringCharge`, no meter ID) is not usage and is not
  written.

The log says how many records were read and written, and why the others were not:

```text
Marketplace records found: 16...
Marketplace usage of <subscription>: 16 record(s) read, 12 written, 4 not written: 4 monthly plan charge(s), 0 with no matching usage row.
```

A record of the last day with no matching usage row is normal. For a record of an earlier
day, the line says whether no usage row is left for it (Azure sent none, or other records
took each one: that usage is not in the file) or rows are left that can't be matched to
it (they stay as they came). A record that names no day or no resource is only counted.
When Azure marks records as an estimate (`isEstimated`), the line ends with how many: their
amounts can still change
([Marketplaces list](https://learn.microsoft.com/en-us/rest/api/consumption/marketplaces/list)),
so a later run can give other ones. The rows in the file have no such mark.

The bare usage rows that a record with a meter ID covers can hold more usage than the records
of their resource, meter and day, when Azure has no record for a part of it. That part is not
in the file, and a line in the log says how much it is, by meter.

A pull can stop before its last page: a usage page that still fails after its
retries, a page that can't be written to the file, the page limit, a next-page marker
sent twice, a pull that Azure ended early (below), or an Azure context that is on
another subscription when a page is due (the page is not asked for). Of the records with
a meter ID, RDA then writes those whose bare rows the pages in the file leave out, and it
matches and writes the rows it holds, so no usage that was read is lost, and none is
there twice.
Such a pull reports the subscription's consumption INCOMPLETE, and the next run
reads the subscription again whole (under `Run-AllSubscriptions.ps1`, up to its retry
limit).

Each Marketplace page, and each read of a Foundry account, has the time limit,
network wait and retries listed in
[Time limits on Azure calls](network-resilience.md#time-limits-on-azure-calls):
throttling (429), a timeout (408) and a server error (5xx) are asked again up to
4 times in all, after the `Retry-After` Azure gives (from a budget of 600
seconds for the page), else after 2, 4 and 8 seconds. RDA follows only the path
and query of the API's next-page link, reads at most 10,000 pages, and stops on a
link that names a page it has already read.

If the Marketplace usage can't be read after that (no answer, a network loss,
throttling or a server error after the retries, access refused, or a sign-in
that can't be used), RDA logs a warning, keeps the rest of the consumption, and
reports that subscription's consumption INCOMPLETE, as for a failed usage page:
the run ends with exit code 3. The Marketplace API serves only Enterprise
Agreement and Web Direct (pay-as-you-go, MSDN, Visual Studio) subscriptions
([permissions](https://learn.microsoft.com/en-us/azure/role-based-access-control/permissions/management-and-governance),
[API scope](https://learn.microsoft.com/en-us/azure/cost-management-billing/automate/migrate-consumption-marketplaces-api)).
When Azure answers a Marketplace read with the error code
`SubscriptionTypeNotSupported` or `DisallowedOperation`, which Microsoft lists
for an offer it does not support
([error codes](https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/cost-management-error-codes)),
the subscription's consumption is not marked incomplete. Microsoft does not show which
answer a Microsoft Customer Agreement or CSP subscription gets. So when Azure refuses
the read (HTTP 4xx, but not 401, 408 or 429) with another error code, but not
`AuthorizationFailed`, RDA asks once for the subscription's
[billing agreement](https://learn.microsoft.com/en-us/rest/api/billing/billing-property/get)
and reads its type only: for a Microsoft Customer Agreement or a Microsoft Partner
Agreement the consumption is not marked incomplete either. Any other answer counts as a
failed read.

The Marketplace usage of a subscription on such a plan is not in the file. Two info lines
in the log say so, and the end of the run names each such subscription under
`Marketplace Not Included`.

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
switches no Azure context. When every subscription has passed, the run asks once per
subscription for its Marketplace usage and warns when Azure refuses it (HTTP 403); that
does not stop the run. See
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
names only its code, or an error that is not recognised. A call that gives back
nothing at all, not even an empty page, is retried too. The **same** page is retried (the previous page's
`ContinuationToken` is preserved), so no rows are duplicated or skipped. This
is the rule the up-front consumption data check uses. Either way
a page that still fails is handled by the per-subscription failure path (see
[Recovering from a consumption crash](#recovering-from-a-consumption-crash)).

### Page limit

One subscription's pull reads at most 10,000 pages (about 10 million rows at the
usage API's page size of up to 1,000 rows). If the API still offers more, the
pull stops there, keeps the rows written so far, and reports that subscription's
consumption INCOMPLETE with a message naming the limit, so a paging token that
never runs out cannot keep a run going without end. The Marketplace read of a
subscription has the same limit of 10,000 pages (see
[Marketplace usage](#marketplace-usage)).

If Azure sends a next-page marker it has already sent in the same pull, the pull
stops at once and the page that brought it is not written, so no page is in the
file twice. The reported days then decide, as after a check that proves nothing (next
section): when they hold the same usage as the pull, the consumption is complete, else it
is INCOMPLETE too:
`Azure sent the same next-page marker a second time, so this page and any page after it were not used`.
The check of the next section is guarded the same way, with its own markers.

### A pull that Azure ends early

The pull ends when an answer has no `ContinuationToken`. Azure can send such
an answer too early: a full page of 1,000 rows with no next-page marker (or an
empty answer after a full page) while it still holds more usage. So when the
last page with rows was full, the phase asks again from the latest usage day it
read: reported from that day (the window start at the earliest) to the window
end, with the same options. These rows are read, never written. The phase counts
the rows of that day in the pull and in this check:

| The check finds | The subscription's consumption |
|---|---|
| as many rows of that day as the pull, none of a later day | complete |
| a row of a later day, or more rows of that day than the pull | INCOMPLETE (`Azure ended the usage pages early: …`) |
| fewer rows of that day than the pull, or its own last page is full with no next-page marker | the check proves nothing, so the reported days decide (below): complete, or INCOMPLETE (`The usage pages may have ended early: …`) |
| a next-page marker sent twice | the same: the reported days decide |
| an error | INCOMPLETE (`The usage pages may have ended early: …`) |

When the check proves nothing, the phase reads each reported day of the window on its own.
A window of one day has its own pages and its own end, so it does not end where the long
one did. The subscription's consumption is complete only when every day ends on a page that
is not full, no next-page marker comes twice, and the days hold the same usage as the pull,
both ways: the same meter, usage time and instance, with the same quantity (to one part in
1,000,000,000, as Azure rounds). Usage of one day that was reported on two days can be one
row of the long window and two rows of its days, so the quantities are added up first.
That is 30 more requests at least, about 20 seconds on a small subscription. The first day
with no answer, or with a doubt of its own, ends it: INCOMPLETE. A pull of more than
1,000,000 usage rows is not settled this way. A line in the debug log says what the days
showed. A pull that leaves no doubt is not read again.

After INCOMPLETE the next run reads the subscription again whole (under
`Run-AllSubscriptions.ps1`, up to its retry limit). A whole pull and its check
hold the same rows of that day: usage of a day is never reported before that
day, and a query by reported time
[gives the same rows each time](https://learn.microsoft.com/en-us/previous-versions/azure/reference/mt219001(v=azure.100)).
So usage that ends early or arrives late is not flagged. A whole pull is
flagged only when its own last page and the last page of the check are both full (its
row count and that of the check are then both exact multiples of 1,000) and the reported
days do not settle it. A run
that continues the unfinished run reads the same window again, so it can flag
the subscription again, up to the retry limit. A new run on a later day reads
another window, with other counts.
The page size of 1,000 rows is what the usage API sends;
Microsoft's documentation does not give it.

Azure can also end the pages early on a page that is not full. So before each pull the phase
reads the last reported day of the window on its own (one request on most subscriptions,
about 1 second), and the pull must bring every row of it: a row of the same resource, meter
and usage day, as the rest of the text of a row, such as a tag, can change in a day. A row whose
usage adds up to zero doesn't count. When a row is missing, that day is read
again, with the same retries as a usage page. The subscription's consumption is INCOMPLETE
when a row is in both reads and not in the pull: `Azure ended the usage pages early: the
newest usage is missing, …`. It is INCOMPLETE too when the second read gets no answer, only
a part of the day, no usage at all, or not every row of the first read that the pull has: a
row the first read brought and the pull lacks then counts as missing, and the line adds that
Azure did not confirm it. The first read of the day is asked for again once, by the
rule for a usage page: after a wait of 2 seconds, or once Azure answers again after a lost
network. When it still gets no answer, one line in the log says that the newest usage was not
checked, the debug log has the day and the HTTP status, and the pull runs as always.
Azure sends the rows mostly in order of
usage day, and the rows of the last reported day stand near the end but not always last. So
this read can't see usage missing from the middle of a pull, or a pull that lacks only the
few rows after those of the last reported day, or only one of two rows of the same resource,
meter and usage day.

## The columns

The CSV has 17 columns. Ten come straight from each usage-aggregation record;
five are derived from the `InstanceData` JSON on each record; the last two are set
only on Marketplace rows. A record whose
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
| `ReservationId` | `additionalInfo.ReservationId` | Reservation the usage was applied to, if any. Under `-Obfuscate` it holds its own token, one per reservation, which Reveal gives back with `-Fields FreeText`. |
| `ReservationOrderId` | `additionalInfo.ReservationOrderId` | Reservation order, if any. Masked like `ReservationId`. |
| `Tags` | Marketplace record tags | JSON of the record's tags. Under `-Obfuscate` only `model` and `usage_type` are kept. Empty on other rows or when Azure sends no tags. |
| `DeploymentSku` | Foundry model deployment | Deployment type of the Marketplace usage, such as `GlobalStandard`. Empty on other rows, when Azure sends no tags or when the deployment can't be read. |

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

When `-Obfuscate` is used, consumption is masked with the run's own obfuscation
dictionaries, the ones the inventory uses, so a resource has one masked id in both
files:

- `ResourceId` / `resourceUri` is rebuilt segment-by-segment. The subscription
  id, resource group name, and resource name segments are replaced with
  `prod_`/`nonprod_` tokens, but the **ARM path structure is preserved**
  (`/subscriptions/<tok>/resourcegroups/<tok>/providers/<rp>/<type>/<tok>`):
  the resource provider and type segments are kept, so rows can still be
  grouped by type without real identifiers. A resource group is one token with
  no marker; the name token of a resource in an AKS node resource group
  (`mc_...`), in an id that holds `databricks`, or in a scale set path carries
  an `aks_`, `databricks_` or `vmss_` hint.
- A `ResourceId` the inventory holds takes that resource's masked id. Any other
  one is masked the same way, reusing the tokens the run already gave its
  subscription, resource group and parent resource; its new tokens are recorded
  in the run's `ObfuscationDictionary_*.json`, so `Reveal.ps1` can reverse them.
  A tenant-scope `/providers/...` id keeps that shape, with no subscription or
  group; a value that is no ARM path gets one `prod_`/`nonprod_` token, as the
  inventory's masker gives it.
- The same real subscription, resource group, or resource at the same id path
  maps to the same token **within a run** (deterministic); a run seeded with
  `-ObfuscationDictionary` reuses the seed's tokens.
- `ReservationId` and `ReservationOrderId` each hold the run's free-text token of
  the value (`FreeTextMap` in the dictionary), so within one subscription's run
  the rows of one reservation share one token. Each subscription of a
  `Run-AllSubscriptions.ps1` run makes its own dictionary, so in the consolidated
  report a reservation that several subscriptions use has one token for each.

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
cleanly (the loop exited because the `ContinuationToken` was exhausted, and for
a pull that ended on a full page the check found no more usage; see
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

The rebuilt bundle has complete consumption. Its inventory takes, in place of
the original run's, each collector the recovery run's inventory holds (all of
them, or only the `-Service` ones when step 1 had `-Service`; `-Service` on the
merge narrows it again) and keeps the original run's other collectors. Metrics
are carried over from the original run unchanged unless the merge has
`-RecoverMetrics` (step 1 then without `-SkipMetrics`). The HTML report is
regenerated, and a fresh ZIP is written. `Merge-RecoveryData` returns
`ConsumptionSource = recovery` and `MergedServiceKeys` so you can confirm what
was replaced. `ConsumptionSource = gap` means the recovery run's CSV was left out
(a warning names it and says why, for example that it holds no usage row).

> Note: the recovery run is seeded with the original run's
> `ObfuscationDictionary_*.json`, and consumption is masked with the same run
> dictionaries as the inventory, so the replaced consumption file gives a
> resource the same masked id as the inventory of the original run. The merge
> stops, before it writes anything, when the two dictionaries share no id (a
> recovery run that was not seeded) or when only one of the two bundles has a
> dictionary.

See also: [Recovery and diagnostics features](recovery-and-diagnostics.md).
