# Mask a finished plain report offline (`Protect-RdaReport.ps1`)

A run without `-Obfuscate` writes real names and ids. To share such a report masked, you do not
need to collect again: `Protect-RdaReport.ps1` masks the finished report on your machine. It needs no
Azure sign-in and makes no Azure call.

```powershell
./Protect-RdaReport.ps1 -Path ~/InventoryReports/AllSubscriptions_ResourcesReport_<timestamp>.zip
```

`-Path` takes the consolidated `AllSubscriptions_ResourcesReport_*.zip`, one report zip of
`ResourceInventory.ps1` (`<ReportName>_<stamp>.zip`, `ResourcesReport_<stamp>.zip` when `-ReportName`
was not given, under any name it was renamed to), or a folder that holds `ResourcesReport_*.zip` files
(an unzipped consolidated zip). `-OutputDirectory` is a new or empty folder; by default it is next to
`-Path`, named `<name of -Path>_masked`.

Mask a report with the copy of the tool that made it, or a newer one: a copy that does not know a
switch named in the run summary stops with "ERROR: RunSummary.log is cut off or not as a run writes
it. Nothing was written."

## What it writes

The same layout a `-Obfuscate` run leaves in its inventory folder:

| File | Share it? |
|---|---|
| `<OutputDirectory>/AllSubscriptions_ResourcesReport_<timestamp>.zip` (the name of `-Path` when it is the name a run gives one, else a new one with the time of the mask) | Yes: this is the masked report |
| `<OutputDirectory>/<ReportName><stamp>/<ReportName>_<stamp>.zip` | Yes (it is also inside the consolidated zip) |
| `<OutputDirectory>/<ReportName><stamp>/ObfuscationDictionary_<ReportName>_<stamp>.json` | No: it maps the tokens back to the real values |
| `<OutputDirectory>/PrivateNames_<name of the consolidated zip>.csv`, when the run summary names a subscription | No: the real name and id of each token in `RunSummary.log` and `MainSummary.html` |

`<ReportName>` is the report name of the run, `ResourcesReport` in a consolidated zip (the wrapper
gives no other). A report made with `-ReportName` keeps that name as written, as a `-Obfuscate` run
of that name keeps it: in its folder, its zip, its file names, its dictionary's name and its page
title. A name that holds a subscription name of the report (case aside, or across the edge of a name
made of it) is refused before anything is written; one that holds another real name or id of the report
is refused by the leak scan (see below).

Every report keeps its file names and members. The masking is the `-Obfuscate` run's own code
(`Add-RdaObfuscationToken`, `Protect-RdaCollectorRow`, `Protect-RdaMetricRecord`,
`Protect-RdaUsageRow` and `Get-RdaObfuscationDictionary`, loaded from `ResourceInventory.ps1` and
`Extension/Metrics.ps1`), so ids keep their ARM shape, one real value gets one token in every file
of a report, links between rows hold, and the prod/nonprod prefixes come from the same words. As in a
`-Obfuscate` run, each subscription's report has its own tokens and its own dictionary, and the tokens
are new each time. The consumption `InstanceData` column changes only its `ResourceUri`.

The collector fields that a `-Obfuscate` run writes from Azure's data (a cross-reference to another
resource, a free-text field, a field written as `obfuscated`) are listed in
`Get-RdaOfflineFieldRule` (`Functions/OfflineObfuscation.Functions.ps1`), each from its plain value.
A test reads every collector and fails when a collector masks a field that list does not name.

The masked `RunSummary.log` and `MainSummary.html` name a subscription that has no metrics, no report in
the zip, or is not listed or not confirmed, by its token, with the reason the run gave. `RunSummary.log`
names those without their Marketplace usage so too. A subscription with a report in the zip has the token of
that report.

To map the masked report back: `./Reveal.ps1 -InventoryRoot <OutputDirectory>`.

## When it stops

It stops with exit code `1` and leaves nothing behind when:

- the report is already masked: an id or a log of it is masked, or more than half of its resources have a token
  (`prod_` or `nonprod_` and a GUID) in their id, name, resource group or subscription. So a masked report that
  `Reveal.ps1` turned back in part stops too: mask the plain report of that run. A report turned back whole
  (`-All`) is plain and can be masked. A few resources really named like a token are no sign. A plain report where
  most resources, or their group or subscription, are really named so is refused, also a small one with one
  resource: run the inventory again with `-Obfuscate`;
- a file cannot be read whole (a cut-off inventory, metrics or consumption file, report page, run summary,
  diagnostics log or main summary), or the main summary's failure counts do not fit the run summary's;
- the report holds a file it does not know how to mask, or text a run does not write where it is (a
  phase or collector name the code has not, a line of a summary not in the writer's form);
- the report name, given with `-ReportName`, holds a subscription name of the report;
- a masked field, or any file it wrote, still holds a real name or id of the report.

Its messages print no value from the report. Exit code `2` means `-Path` was not found, a script file
the mask needs is missing, `-OutputDirectory` is not empty, is a drive or share root, or is inside a folder given
as `-Path` (or holds it).

The mask writes into a work folder beside the output folder, `<OutputDirectory>.rda-work-<id>`, and
moves the result into `-OutputDirectory` only once every check has passed; it removes the work folder
when it ends. A mask that is killed (the process ended from outside) cannot remove it: that folder then
holds plain copies of the report, so delete it.

## How it differs from a `-Obfuscate` run

- An App Service's `SiteProperties` is masked part by part by the same function a `-Obfuscate` run uses (see
  docs/obfuscation-and-unmask.md); its keys can come out in another order, as the plain report is read without
  their order. Nothing reads the field or the order.
- Like a `-Obfuscate` run, it copies the words Azure writes in fields no run masks (a size, a region, an id's
  provider and type words such as `microsoft.compute/virtualmachines`). It checks those words have Azure's form: an
  inventory or metric record whose id has another form is refused, and a usage row's id of another form is one
  token, as a run writes it. Its leak scan finds one that is a name, group or subscription of the report of at least 5 characters that is 12 or
  more long or holds a digit, and is not equal to or inside a value of a field no run masks. A shorter or letters-only one (a group
  `rg1` or `finance` written as a type word) is not found: no offline check can tell a word of Azure's form from
  Azure's own.
- The leak scan finds a value only as a whole word. A value of digits only is also not found inside a number:
  next to a `.` or `,` that has a digit on its far side, with no letter in the run of letters, digits, `.` and `,`
  around it (`0.4500123`, `4500123.25`), as Azure writes quantities. Otherwise (`4500123.blob.core.windows.net`,
  `storage1.4500123.blob`, `4500123.25abc`, `4500123, failed`) it is found.
- The leak scan reads each file twice: as written, and with its URL escapes decoded level by level, up to 32 levels,
  as `[uri]::UnescapeDataString` decodes one (`%2F`, `%252F`, `%28`, and a UTF-8 character's escapes such as
  `%C3%A9`, nested or not), so a real value inside an encoded URL is found as if written plain. The full-id search
  decodes a field the same way. A value is also looked for as ConvertTo-Json writes it (`\n`; its `\uXXXX` covers
  control characters only, so `caf\u00e9` written by another tool is not read as the letter) and with a space written
  as `+`. Each level of decoding is read on its own, so a value that reads plain at one level only is found. Limit: an escape of a byte that is no UTF-8 character (`%A0`, a Latin-1 form) stays as written,
  so a value glued to it is not found in that reading; Azure writes UTF-8.
- Any full id (`/subscriptions/...`, with or without its first `/`, or URL-encoded) in any field of the plain report,
  a field no rule masks too, is a real value:
  its subscription, group and name parts must not be in the masked report, or it is refused.
- A record of a subscription the report names nowhere (no display name on any record, and none on the page) is
  refused: the run's token loop would not give its id a token, so the id could not keep its ARM shape.
- A `-Obfuscate` run times one more phase, the network id query for masked ids; a plain run does not,
  so the masked diagnostics log and report page list one phase fewer than a `-Obfuscate` run's.
- One rule covers every reference the plain report cannot tie to exactly one resource it holds: it is
  written `obfuscated`, the value a `-Obfuscate` run writes for a resource it does not know. Where the
  run's Azure pull held that resource, the run would have written its token instead. The cases:
  - a field that holds another resource's whole id, when the report holds no row of that id (a deleted
    disk, a scale set's VM, a NIC's IP configuration, a resource of a type no collector reports). A
    Front Door's WAF policies are always such ids, as no report section holds them. When the page of
    the plain report names the collector of that resource as failed, the ids are masked as the run
    masks them, since the run's pull held them; a disk's, an availability set's and a public IP's link
    is `obfuscated` then too;
  - a field that holds only a resource's name, in a report of an earlier build that wrote names there,
    when the report holds no row of that name, or several (a disk's VM, an availability set's VMs, a
    Machine Learning workspace's storage account, key vault or registry, a scale set's container
    cluster). A workspace's insights name and a WAF policy's name are always `obfuscated`. A database's
    server and a managed instance are found from the database's own id, with either form;
  - a database's `ElasticPoolID`, the pool's name, when the report holds no row of that pool. Otherwise
    it is the pool's name token, the last part of the pool's masked id.

  The script prints how many references it wrote `obfuscated` per field.
- The dictionary holds the report's resources only, not every resource the run read from Azure.
- The report pages and logs are written again from the masked data: the report HTML by
  `Extension/Summary.ps1`, the diagnostics log by `Write-RdaShareableDiagnosticsLog`, and the
  consolidated zip's `RunSummary.log` and `MainSummary.html` by the wrapper's own functions, from the
  counts the plain files hold. They show no run time a plain report does not hold, and an obfuscated
  run's network id query time is not there. A run time in minutes on a report page is written in this machine's
  decimal mark, which can differ from the collecting machine's (`1.44` or `1,44`). A report that
  `Merge-RecoveryData` rebuilt has a page with no run time and the title `Azure Resource Inventory`,
  and holds no diagnostics log; its masked page has no run time and that title too. A failure's message in the diagnostics log is never kept, by a run or by this script
  (it can name a resource the report does not hold, or carry a credential); the log keeps the collector, the subscription token, the count and
  closed-list facts of the error object only: its .NET exception type (only from an exact list of common types), an HTTP status number, an Azure error code on a fixed list
  (`$Global:RdaDiagnosticErrorCodes`) and, for a consumption pull, the page and record count where it stopped. A plain log written before
  this change has the message text; its text is dropped and no facts are read from it.
- The `Which flag to use` guide in the masked `RunSummary.log` keeps the plain run's own commands, without
  `-Obfuscate`, so they continue that run: a run that would continue it with `-Obfuscate` stops with exit
  code `1`, as its settings differ from those of the unfinished run (`-Obfuscate` off), and
  `Run-AllSubscriptions.ps1` takes `-Obfuscate` with `-Service` only with `-SubscriptionID` and the
  `-ObfuscationDictionary` of an earlier masked run. Its last line says to mask the finished run's
  consolidated zip again. A guide that holds only the `-Fresh` command (the run said a run that
  continues it is not safe) keeps that one command, which starts a new run of the plain run's settings
  rather than continuing it, and its last line says the command runs that run again as it ran.
