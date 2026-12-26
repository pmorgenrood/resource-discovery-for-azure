# Obfuscation and Reveal

How the `-Obfuscate` feature in `ResourceInventory.ps1` protects customer data,
and how the local `Reveal.ps1` helper turns an obfuscated report
back into one with only the dimensions you choose un-masked.

> **TL;DR**
> - Run with `-Obfuscate` to produce a shareable report whose subscription,
>   resource group, resource ID, resource name, and tag **values** are replaced
>   with opaque `prod_`/`nonprod_` tokens.
> - The run also writes a **local** `ObfuscationDictionary_*.json` that maps
>   each token back to the real value, and a **local** `PrivateNames_*.csv` with
>   the real names of the tokens on the screen and in the logs. **The ZIP is safe
>   to share; those two files are not.**
> - The screen, the transcripts and the logs of the run show tokens too.
> - A report already run without `-Obfuscate` can be masked offline, with the
>   same code and no new collection: `Protect-RdaReport.ps1`
>   ([offline-obfuscate.md](offline-obfuscate.md)).
> - When you want real names in the report, run `Reveal.ps1`
>   **locally** to produce a new ZIP with only the dimensions you
>   select (Resource Group + Subscription by default) un-masked.

---

## 1. What gets obfuscated

When `-Obfuscate` is supplied, five identifier classes are replaced everywhere
they appear in the report:

| Class | Example real value | Example obfuscated token |
|---|---|---|
| Resource ID | `/subscriptions/<guid>/resourceGroups/rg-app/providers/.../vm01` | `/subscriptions/prod_2b2b.../resourcegroups/prod_4c4c.../providers/.../prod_9f8e...` |
| Resource Name | `vm01` | `prod_9f8e7d6c-...` |
| Subscription | `Contoso Production` | `prod_2b2b2b2b-...` |
| Resource Group | `rg-app` | `prod_4c4c4c4c-...` |
| Tag value | `payments` | `prod_7e7e7e7e-...` |

### Tags: keys kept, values tokenized

Resource tags are **not dropped**. Instead:

- The tag **key** (e.g. `environment`, `costCenter`, `owner`) is kept
  **verbatim** — keys are low-risk and are what makes tag-based grouping useful —
  but for a key that holds a resource id (`hidden-link:/subscriptions/...`), which
  is replaced whole with a free-text token (`-Fields FreeText` or `-All` gives it back).
- The tag **value** (which frequently carries owner emails, cost-centre codes,
  and free-text PII) is replaced with a deterministic `prod_`/`nonprod_` token,
  exactly like the other identifier classes.

Because tokenization is deterministic within a run, every resource tagged
`environment = production` shows the **same** value token, so the obfuscated
report can still group and correlate by tag value without exposing it. The
real value is recoverable locally via the dictionary's `TagMap` (see §4, §5).

Everything else in a record (location, SKU, sizes, metric values, counts) is
**not** obfuscated — it carries no customer identity and is what makes the
report useful for assessment.

### Free-text / identity fields: tokenized, not dropped

Free-form fields that can carry arbitrary PII — resource `Description`,
`FriendlyName`, `CreatedBy` (user identity), `RoleName`, container image/name,
IoT host/endpoint, automation account/runbook names, and similar — were
previously dropped under obfuscation (set to `null` or the literal
`obfuscated`), which made them unrecoverable. They are now tokenized
deterministically into `$Global:FreeTextDictionary` (same real value → same
`prod_`/`nonprod_` token within a run) and recorded in the dictionary's
`FreeTextMap`, so `Reveal.ps1` can restore them locally
(`-Fields FreeText` or `-All`). They remain masked in the shared report.
The vendor of a VPN site's device (`DeviceVendor` of `VirtualWAN`), which a person types,
is such a token too. A report that an older version masked holds the word itself: mask the
plain report again (`Protect-RdaReport.ps1`) to get a token there.

An App Service's `SiteProperties` (Azure's own object: its runtime or container
image settings) is masked part by part, with the same tokens. Its own keys (and
`name`/`value` in its `properties` and `metadata` lists), null values, numbers,
booleans and times stay. Azure's words stay only in the value of
a setting Azure names (`{name: LinuxFxVersion, WindowsFxVersion or CURRENT_STACK,
value: ...}`) in the object's `properties` or `metadata` list; any other value (an
app setting's value, another key) keeps only a time, the keys of such an object (an
app setting's name) are masked too, and a value with a `|` whose head is no stack word is masked whole. In such a
setting's value, Azure's words stay only in their place: a setting name (`LinuxFxVersion`), a stack word before the
`|` (`DOCKER`, `DOTNETCORE`), a registry host word (`azurecr.io`), a runtime
version word (`lts`, `java17`), and a tag of digits or `latest`. Short numbers
(up to 6 digits) stay only where Azure writes one: in a runtime version after the
`|`, an image tag and a registry port. Anywhere else (an app setting's value, an
image path, a registry host) a number is masked like any other part. An IP address (IPv4, bracketed or bare IPv6), with any letters
or digits it runs into, is one real part anywhere; so is a 4-part version such as
`1.0.0.123`, which reads as an IPv4 address, and words joined by `::` (`std::string`). Every other part, in any script, and every GUID becomes
one token, so `DOCKER|myreg.azurecr.io/team-app/web:1.2.3` is shared as
`DOCKER|<token>.azurecr.io/<token>-<token>/<token>:1.2.3`. The tokens have the
`prod_`/`nonprod_<guid>` form, so a masked value holds more `-` and `_` than the
plain one. Nothing reads this field.

---

## 2. Token format: `prod_` / `nonprod_` + GUID

Every obfuscated token is a prefix followed by a fresh GUID:

```
prod_a1b2c3d4-e5f6-...        (prod_ followed by a GUID)
nonprod_5e6f7a8b-1c2d-...     (nonprod_ followed by a GUID)
```

The **prefix preserves the production / non-production signal** so the report
is still useful for environment-level analysis without revealing names. A value
is classified `nonprod_` when its source name matches either:

- one of the words `dev | test | qa | tst | development | non-prod | uat | nonprod | np | stg | staging | sandbox | sbx | demo | perf`
  as a whole word, in any letter case: a word ends at the start or end of the name or at any
  character that is not a letter or a digit, so `_` splits words as `-` does
  (`web_dev_01`, `app-np-02`, `Demo Subscription`), or
- a leading/segment hint like `d-`, `t-`, `s-`, with `_` in place of either `-`
  (regex `(^|[-_])([dts])[-_]`).

Otherwise it is `prod_`. `dr` is not one of the words, so a disaster recovery copy
(`dr-site-01`) is `prod_`. The classification is computed independently per class:

- Resource ID / Name prefix is derived from the **resource name**.
- Subscription token prefix is derived from the **subscription name**.
- Resource Group token prefix is derived from the **resource group name**.
- Tag value token prefix is derived from the **tag value**.

### Resource-type hints in obfuscated names

To keep certain managed resources recognisable by type, the obfuscated
**name** (not the ID) embeds a type marker for a few cases:

| Real ID contains | Obfuscated name becomes |
|---|---|
| `databricks` | `prod_databricks_<guid>` |
| `/resourcegroups/mc_` (AKS managed RG) | `prod_aks_<guid>` |
| a scale set, VM or disk named `aks-<pool>-<8 digits>-vmss...` (an AKS node pool, in any group) | `prod_aks_<guid>` |
| `virtualmachinescalesets` | `prod_vmss_<guid>` |

The first row that fits is used. A scale set of your own with `aks` in its name, but not in
that form, gets `vmss_`. A run with `-ObfuscationDictionary` keeps the tokens that
dictionary holds, so a node pool it has as `prod_vmss_<guid>` stays so.

---

## 3. Determinism (the important guarantee)

**Within a single run, the same real value always maps to the same token.**
This is what keeps the report internally consistent — relationships survive
obfuscation.

- **Subscription** and **Resource Group** tokens are looked up by the real
  *name* in per-run lookup tables. Every resource in `Contoso Production`
  therefore shows the *same* subscription token, and every resource in `rg-app`
  shows the *same* RG token.
- **Resource ID** and **Resource Name** tokens are generated once per real
  resource ID during the build pass, so each resource keeps one stable ID token
  and one stable name token for the rest of the run.
- The **hub name** of a Virtual WAN (`HUBName`) has a token of its own kind. The row
  of the same hub in the bill has another token, so the two cannot be joined by it,
  and two hubs of one name share one token. `Reveal.ps1 -All` gives both back.
- A masked **Resource ID** keeps the ARM shape: every name segment is replaced
  with the token of what it names (the subscription, the resource group, and
  each resource, a parent included), and the type and provider segments are
  kept. A child's id therefore carries its parent's own name token
  (`.../servers/<server token>/databases/<database token>`), so ids still join
  across the inventory, metrics and consumption files. A consumption row for a
  resource that is not in the inventory is masked the same way, reusing the
  inventory's tokens where they exist; any new segment token is stored in the
  dictionary (a name token is keyed by the real id up to that segment).
- A value that does not read as a resource ID from its first part to its last
  (an empty part, a slash at its end, a part too many or too few) gets one token
  for the whole of it, `prod_<guid>`, the same each time in the run, since a real
  name can stand where a type is read. The `ResourceIdMap` gives it back.
- **Tag values** are looked up by the real value, so the same value always
  yields the same token across every resource that carries it.

### Cross-references stay linked

When one resource points at another (e.g. a disk's owning VM, a SQL VM's parent
compute VM, a VM's scale set), the collector resolves the *target's real ID*
through `$ResourceIdDictionary` and emits the **same token** the target resource
uses. So a relationship that existed in the real data still resolves to a single
shared token in the obfuscated report.

Such a field has one form. Without `-Obfuscate` it holds the target's whole id;
with `-Obfuscate` it holds that id masked, the same value as the `ID` of the
target's own row:

| Inventory part | Field | Target |
|---|---|---|
| `VMDisk` | `AssociatedResource` | the VM |
| `AvSet` | `VirtualMachines` | a VM of the set |
| `VirtualMachines` | `Set` | the scale set |
| `VMSS` | `AKS` | the AKS or Service Fabric cluster |
| `ComputeSnapshots` | `SourceResourceId` | the disk |
| `PublicIP` | `AssociatedResource` | the NAT gateway or IP configuration |
| `AVD`, `AVDUsers` | `HostId` | the VM |
| `AppServices` | `ServerFarmId` | the plan |
| `SQLVM` | `ParentVirtualMachine` | the VM |
| `SQLDB` | `DatabaseServer` | the server |
| `SQLMIDB` | `ManagedInstance` | the managed instance |
| `SQLMI` | `InstancePoolName` | the instance pool |
| `MachineLearning` | `StorageAccount`, `KeyVault`, `ApplicationInsight`, `ContainerRegistry` | that resource |
| `Databricks` | `StorageAccount` | the workspace's storage account in its managed resource group |
| `Frontdoor` | `WebApplicationFirewall` | each WAF policy, joined with `, ` |

Three fields hold a name instead. `ElasticPoolID` in `SQLDB` is the name of the
database's elastic pool, and `Hostname` in `AVD` and `AVDUsers` the
name of the session host's VM; with `-Obfuscate` each is that resource's name
token, the last part of its masked id. `AutomationAccountName` in
`AutomationAcc` is the name of a runbook's account; with `-Obfuscate` it is a
token of its own, the same in every row of that account, and not the token in the
account's id. The row's `ID` ties a runbook to its account.

- If there is **no target**, the field holds the same with and without
  `-Obfuscate`: empty, or `None` where the collector writes that word.
- If the cross-reference target is **in scope** (was inventoried) → its shared
  token is used.
- If the target is **out of scope / not in the dictionary** → the literal
  sentinel `obfuscated` is emitted (a deliberate, non-recoverable marker).
- For metric rows whose resource is not in the main dictionary (e.g. a
  transient/deleted resource), a fresh `prod_`/`nonprod_<guid>` is cached so the
  same resource still correlates across its own metrics.

### Determinism does NOT hold across runs

GUIDs are regenerated every run. The same resource will get a **different** token
in tomorrow's run. Tokens are only meaningful together with the dictionary
produced by that *same* run. Do not compare tokens between two different report
ZIPs.

---

## 4. The dictionary file (`ObfuscationDictionary_*.json`)

At the end of an obfuscated run the tool writes:

```
ObfuscationDictionary_<ReportName>_<timestamp>.json
```

It contains seven maps. **A subtlety to understand:** the four core maps resolve a
token back to the real **resource ID** (an ARM path), *not* to a bare name. The
`SubscriptionNameMap` stores the subscription **display name** directly so the
subscription can be resolved fully offline; `TagMap` stores the real **tag
value** directly; and `FreeTextMap` stores the real **free-text value**
(Description, FriendlyName, CreatedBy, etc.) directly:

```jsonc
{
  "GeneratedAt": "2026-06-30 12:00:00",
  "ResourceIdMap":      { "prod_a1b2...": "/subscriptions/<guid>/resourceGroups/rg-app/providers/.../vm01" },
  "ResourceNameMap":    { "prod_9f8e...": "/subscriptions/<guid>/resourceGroups/rg-app/providers/.../vm01" },
  "SubscriptionMap":    { "prod_2b2b...": "/subscriptions/<guid>/resourceGroups/rg-app/providers/.../vm01" },
  "ResourceGroupMap":   { "prod_4c4c...": "/subscriptions/<guid>/resourceGroups/rg-app/providers/.../vm01" },
  "SubscriptionNameMap":{ "prod_2b2b...": "Contoso Production" },
  "TagMap":             { "prod_7e7e...": "payments" },
  "FreeTextMap":        { "prod_3d3d...": "Enterprise data catalog" }
}
```

That is how the reveal step derives the friendly values:
- Resource Group name is parsed from `/resourceGroups/<name>` in the ID.
- Subscription name is read from `SubscriptionNameMap` when present (offline).
  Inside a resource id (after `/subscriptions/`) the subscription token is
  revealed as the subscription GUID from the `SubscriptionMap` id instead, as
  a run without `-Obfuscate` writes it.
  Older dictionaries that predate this map only carry the `/subscriptions/<guid>`
  GUID, so the reveal step falls back to the subscription **GUID**.
- Tag value is read directly from `TagMap`. Older dictionaries that predate tag
  obfuscation have no `TagMap` (it is optional, not part of the required-map
  check), so tag reveal is skipped.

> The `ResourceIdMap` and `ResourceNameMap` are not used by default — Resource
> Ids and names stay masked unless you explicitly add them to `-Fields`, since
> they are the bulk of the identifying surface.

### Handling rules — what is and isn't shareable

| Artifact | Shareable? |
|---|---|
| The report **ZIP** (obfuscated) | ✅ Yes — safe to share with AWS / partners |
| `ObfuscationDictionary_*.json` | ❌ **No — local only** |
| `PrivateNames_*.csv` | ❌ **No — local only** (the real name and id of each token on the screen) |
| The **transcripts**, the debug log and the failure log | ⚠️ They show tokens. Read one before you send it: a text of Azure in it can hold a name the run does not know |
| `.resume-state-*`, `.run-lock-*`, `.rda-stream-*` | ❌ **No — local only** (the run's own state, with real names and ids) |
| A `Reveal.ps1` output ZIP | ⚠️ Only with the person who asked for the report — it contains the dimensions you chose to reveal |

Delete the dictionary, `PrivateNames_*.csv` and the transcripts when they are no
longer needed.

### What the screen and the logs of a masked run show

An `-Obfuscate` run shows a token wherever a run without it shows a real name or
id: on the screen, in the wrapper's and the per-subscription transcripts, in
`DebugLog_*.log`, in `ErrorLog_*.log` and in the failure log.

- A name shows as its token, `prod_<guid>` or `nonprod_<guid>`, and the tenant as
  `tenant_<guid>`. A subscription has the same token on the screen as in the report.
- An id that stands alone shows as the GUID part of its token, so a command the
  run prints can be typed as it is.
- Your home folder shows as `~`. Azure's request and correlation ids stay as they
  are: Azure support asks for them.
- Text the run does not know as a name (a word of your own inside a message of
  Azure) stays as Azure wrote it. Read a log before you send it.
- A name of one or two letters, of digits only, or that is a common word of the
  run's own lines (`prod`, `test`, `data`) is masked where a name stands (in
  quotes, in an Azure id, before its id), not inside a sentence.
- Azure's region names and IP addresses stay as they are, and so do the values you
  type that are part of a path the run prints: `-ReportName`, `-OutputDirectory`
  and the folder of `-ObfuscationDictionary`. Give them names you can share.
- The lines about the lock or the sign-in copy of a run on another computer show a
  token for that computer. The path of the sign-in copy
  (`.rda-stream-azcontext-<computer>-*.json`) holds its name and stays as it is, so
  the command that removes the file works as printed.

The run writes the real values to `InventoryReports/PrivateNames_<run key>.csv`,
with the columns `Token`, `Kind`, `Name` and `Id`. To see which subscription a
token is:

```powershell
Import-Csv -LiteralPath './InventoryReports/PrivateNames_<run key>.csv' |
    Where-Object Token -like '*<token, or part of it>*'
```

- On Linux and macOS only your own user can read the file. On Windows the run makes
  it for you, the system and the administrators only. It checks the rights and
  warns when others may be able to read the file (on a disk that keeps no rights,
  for example).
- Each run has its own file. A run that continues an unfinished run adds to that
  run's file. The file stays after the run, like the dictionary, and is in no zip.
- The file holds each name as it is. A spreadsheet program can take a name that
  starts with `=`, `+`, `-` or `@` for a formula: import the columns as text.
- Close the file before you continue a run with `-Resume`: a program that has it
  open can keep the run from writing to it. The run says so at its start, still
  shows tokens only, and tries again until its end.
- `-SubscriptionID` and `-TenantID`, and `-ResourceGroup` and `-Appid` of
  `ResourceInventory.ps1`, take a token of a file in the inventory folder (your
  `-OutputDirectory`, when the run had one) as the real id or name. A run started
  with a token keeps that token. A token with its prefix (`prod_<guid>`) that is in no file there
  stops the run with exit code `1`, before it writes anything. A bare GUID that is
  in no file goes to Azure as a real id, and when Azure does not list it the run
  says it can be a token of another run or machine.
- `-PreflightOnly` writes no file, so its lines show real names, with `-Obfuscate`
  too. It says so.
- A line the run cannot mask is left out, on the screen and in the logs, with a
  fixed text in its place; the run goes on and gives the number of such lines at
  its end. It also says there when real names could not be written to the
  `PrivateNames` file.
- When a run signs you in, the Az module does not ask which subscription to use:
  that list shows real names. Its warnings are shown with tokens, and of its other
  lines only the one with the web address and the code. A direct
  `ResourceInventory.ps1` run whose sign-in reaches more than one tenant stops with
  exit code `1` and asks for `-TenantID`, since it does not show the tenants' ids.
- What the run cannot mask: Azure's own sign-in window or page, a subscription name
  in a warning of the Az module that comes before the run has read the subscriptions,
  the lines of `-Debug` that Azure's own modules print, a transcript you started
  yourself before the run, and an error that ends a run started inside your own
  PowerShell session, which that session shows after the script has ended.

---

## 5. Partial reveal (`Reveal.ps1`)

The steps are: **scan → obfuscated ZIP → choose the dimensions you want to
reveal → a new ZIP with those real names in it.** `Reveal.ps1` does the last
step: it reads a fully-masked ZIP and writes a second one with real names in the
dimensions you choose. The masked ZIP stays as it is.

`Reveal.ps1` runs in one of two modes:

- **Single-report mode** (`-InputZip`): reveal one obfuscated report ZIP against
  its matching dictionary — described in this section.
- **All-subscriptions mode** (`-InventoryRoot`, or no mode parameter): walk a
  multi-subscription inventory tree, reveal every per-subscription report, and
  consolidate the results into one outer ZIP — see §5.1.

In single-report mode it takes an obfuscated report ZIP + the matching
dictionary and produces a NEW ZIP in which **only the dimensions you choose are
un-obfuscated**, leaving everything else masked. The output keeps the **same
filenames/structure** the `-Obfuscate` run produced: the same members at the
root of the ZIP, with the same names, just with (say) real
resource group and subscription names.

It rewrites the selected dimensions' tokens across **every** text member of the
ZIP (Inventory/Metrics JSON, Consumption CSV, the HTML report).

### Selectable dimensions

| Dimension | Revealed to | Default |
|---|---|---|
| `ResourceGroup` | real resource group name | **on** |
| `Subscription` | real subscription **display name** (from `SubscriptionNameMap`) | **on** |
| `Tag` | real tag value (from `TagMap`) | off — must be requested |
| `ResourceName` | real resource short name | off — must be requested |
| `ResourceId` | full real ARM resource Id | off — must be requested |
| `FreeText` | real free-form values (Description, FriendlyName, CreatedBy, RoleName, container image, etc.) | off — must be requested |

By default only `ResourceGroup` and `Subscription` are revealed; anything you do
not name in `-Fields` stays masked. Tokens that are not part of a selected
dimension are left untouched, so selecting one dimension never bleeds another.
Revealing `ResourceId` un-masks the full ARM path, which embeds the real
subscription GUID and resource group name for that resource: every segment
token inside a resource id is revealed, and a whole masked id found in
`ResourceIdMap` is replaced by its real id (this also restores ids from older
dictionaries whose segment tokens were not stored one by one). The other
dimensions reveal their tokens inside ids too: `Subscription` the subscription
GUID, `ResourceGroup` the group, `ResourceName` the name segments.

The report HTML's "Obfuscated report" banner is replaced with one that names
the dimensions revealed. The HTML is not re-rendered: it still lacks the ID
column an obfuscated report leaves out.

### How it stays valid

Replacements are escaped to match each destination format so a revealed value
with special characters (e.g. a subscription display name containing `&` or a
comma, or a free-text tag value) cannot corrupt the output:
- **JSON** members → value is JSON-string-escaped.
- **CSV** members → revealed in-field then re-written through the CSV writer,
  so a value with a comma/quote is correctly quoted.
- **HTML** report → value is HTML-entity encoded (matching the report's own
  encoding).

### Usage

```powershell
# Default: reveal Resource Group + Subscription name, leave the rest masked
./Reveal.ps1 -InputZip ./ResourcesReport_2026....zip -DictionaryPath ./ObfuscationDictionary_2026....json

# Also reveal tag values
./Reveal.ps1 -InputZip ./report.zip -DictionaryPath ./dict.json -Fields ResourceGroup,Subscription,Tag

# Explicit output path
./Reveal.ps1 -InputZip ./report.zip -DictionaryPath ./dict.json -OutputZip ./report_real_names.zip

# Full reveal - un-obfuscate everything the dictionary can reverse (as if -Obfuscate had not been used)
./Reveal.ps1 -InputZip ./report.zip -DictionaryPath ./dict.json -All
```

### Parameters (single-report mode)

- `-InputZip` — an obfuscated report ZIP from `-Obfuscate` (required; selects
  single-report mode).
- `-DictionaryPath` — the matching `ObfuscationDictionary_*.json`. If omitted,
  the newest match under `-SearchDirectory` is used.
- `-SearchDirectory` — where to auto-discover the dictionary (default: current
  directory).
- `-Fields` — dimensions to reveal: `ResourceGroup`, `Subscription`, `Tag`,
  `ResourceName`, `ResourceId`, `FreeText`. Defaults to `ResourceGroup, Subscription`.
- `-All` — reveal every dimension the dictionary can reverse (overrides
  `-Fields`); a full un-obfuscate. Fields destroyed at obfuscation time (nulled
  values, `obfuscated` sentinels) are still not recoverable.
- `-OutputZip` — output path (default: the input name with a `_revealed`
  suffix).

> **The output ZIP contains the real values you chose to reveal.** It is no
> longer fully obfuscated — share it only with the person who asked for the
> report. The dictionary and this script stay local. Older dictionaries that predate
> `SubscriptionNameMap` reveal the subscription **GUID** instead of the name
> (with a warning); those that predate tag obfuscation have no `TagMap`, so
> `-Fields Tag` is skipped with a warning.

### What Reveal cannot give back

A masked run keeps no real value for these fields, so `-All` leaves them as
the masked report has them:

| Inventory part | Field | Masked report |
|---|---|---|
| `DataExplorerCluster` | `StateReason` | empty |
| HTML report | tenant id | not shown |

In a report of an older version of the tool, these fields hold `obfuscated` in every
row too: `DomainName` of `ARCServers`, `NetAppAccount`, `CapacityPool` and `Volume` of
`NetApp`, `HUBName` and `LinkProviderName` of `VirtualWAN`, `Provider` of
`ExpressRoute`, and `Clusters` of `ARO`. Run the tool again with `-Obfuscate`, or mask the
plain report again (`Protect-RdaReport.ps1`), to get a token there.

A field that points at another resource holds that resource's token when the
run collected it. When the run did not (another subscription, or a type the
tool does not read), the field holds `obfuscated`, which Reveal cannot give
back either.

### 5.1 All-subscriptions mode (whole-tree reveal + consolidation)

A multi-subscription run (`Run-AllSubscriptions.ps1 -Obfuscate`) leaves, under
the inventory root, one folder per subscription — each holding an obfuscated
report ZIP and its matching dictionary. Run `Reveal.ps1` with no mode parameter
(or an explicit `-InventoryRoot`) to walk those folders, reveal each report
against the dictionary sitting next to it, and consolidate the revealed
per-subscription ZIPs into **one** outer ZIP. It holds one report ZIP per
subscription at its root, as the outer ZIP of a multi-subscription run does, just
with the chosen dimensions un-masked. It has no `MainSummary.html` and no
`RunSummary.log`.

A zip in a folder is a report when it is named `ResourcesReport_*`, or when the
dictionary of its own run is beside it: a run with `-ReportName` writes
`<ReportName>_<stamp>.zip` and `ObfuscationDictionary_<ReportName>_<stamp>.json`. A
`*_revealed.zip` is never a report. A folder that holds several reports has each one
revealed with the dictionary of its own name; one with no such dictionary is listed as
`SKIP`. So the folder `Protect-RdaReport.ps1` writes for a
report made with `-ReportName` is revealed with `./Reveal.ps1 -InventoryRoot <OutputDirectory>`.

```powershell
# Reveal Subscription name + Resource Group across every sub into one outer zip
./Reveal.ps1

# Continue an interrupted large run (skips folders already revealed last time)
./Reveal.ps1 -Resume

# Custom root, full reveal, clean up the staging directory afterwards
./Reveal.ps1 -InventoryRoot D:\Reports -All -RemoveStaging
```

All-subscriptions-mode parameters: `-InventoryRoot`, `-StagingDirectory`,
`-RemoveStaging`, `-Resume` (plus the common `-Fields`, `-All`, `-OutputZip`).
Each per-folder reveal runs in a time-bounded background job so one pathological
report cannot stall the whole batch; failed/timed-out folders are reported and
recoverable with `-Resume`.

---

## 6. Typical workflow

1. Run the inventory obfuscated:
   ```powershell
   ./ResourceInventory.ps1 -TenantID <tenant> -Obfuscate
   ```
2. Share **only** the obfuscated report ZIP with AWS / your partner. Keep the
   dictionary, `PrivateNames_*.csv` and the logs local.
3. When you want real names in the report, reveal the dimensions you need into a
   new ZIP — locally, against the matching dictionary:
   ```powershell
   ./Reveal.ps1 -InputZip ./ResourcesReport_2026....zip -DictionaryPath ./ObfuscationDictionary_2026....json
   ```
   Send that `_revealed.zip` only to the person who asked for the report: it
   holds the real values you chose to reveal.
4. Delete the dictionary, `PrivateNames_*.csv`, the transcripts, and any revealed
   ZIP once the engagement no longer needs them.

---

## 7. Security notes

- The obfuscation is **one-way for the shared artifact**: the ZIP alone cannot
  be de-obfuscated. Reversal is only possible with the matching dictionary,
  which never leaves the customer environment.
- Because tokens are per-run GUIDs, leaking a ZIP does not expose identity even
  if an attacker has a *different* run's dictionary.
- Keep the dictionary out of any public surface (commits, PRs, tickets, email).
  It maps tokens straight back to real ARM resource IDs. The same goes for
  `PrivateNames_*.csv`.
- A `Reveal.ps1` output ZIP is **partially de-obfuscated** by design
  (it contains the dimensions you chose to reveal). Treat it like the dimensions
  it exposes — share it only with the person who asked for the report, never on a
  public surface.

*All identifiers in this document are illustrative placeholders, not real
Azure values.*
