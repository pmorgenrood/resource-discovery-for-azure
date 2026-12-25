# Network loss during a run

This document explains what `Run-AllSubscriptions.ps1` and `ResourceInventory.ps1`
do when the network to Azure drops during a run (a VPN reconnect, a DNS outage, a
laptop that sleeps, a Wi-Fi drop), and which command to run afterwards.

Contents:
- [In short](#in-short)
- [What starts network recovery](#what-starts-network-recovery)
- [Time limits on Azure calls](#time-limits-on-azure-calls)
- [The ten-minute wait and its health checks](#the-ten-minute-wait-and-its-health-checks)
- [When Azure answers again](#when-azure-answers-again)
- [When the wait gives up](#when-the-wait-gives-up)
- [What is kept, and what is collected again](#what-is-kept-and-what-is-collected-again)
- [Parallel streams](#parallel-streams)
- [Exit codes and output](#exit-codes-and-output)
- [Commands to run after an outage](#commands-to-run-after-an-outage)
- [A process that stays open after a stop](#a-process-that-stays-open-after-a-stop)
- [Limits](#limits)

## In short

| Outage | What the run does | What you run |
|---|---|---|
| Azure answers again within 10 minutes | Pauses, then sends the same failed call again and goes on. No retry is used and nothing is counted as failed. | Nothing. |
| Azure does not answer within 10 minutes, during the checks before collection | Stops before it collects anything, with exit code `1`. | The same command again, once Azure can be reached. |
| Azure does not answer within 10 minutes, while subscriptions are collected | Stops safely: it starts no further subscription (with parallel streams, the stream that hit the loss starts none of its share; the others go on), keeps every report it finished, and prints the command that goes on. | Exactly the command printed at the end of the run: `Run-AllSubscriptions.ps1 ... -Resume`, or `Run-AllSubscriptions.ps1 ... -Fresh` when the run says to start a new run (a run that continues it is not safe, or a report zip that run would have to carry is gone). For a direct run, the same `ResourceInventory.ps1` command again. |

The ten minutes are counted from the moment a call fails, not from the start of
the outage. A call on a connection that hangs instead of failing first runs out
of its own time limit (see [Time limits on Azure calls](#time-limits-on-azure-calls)).

## What starts network recovery

A failed Azure call starts the network wait when the failure shows that the
network did not carry it:

- the host name could not be looked up (DNS failed or did not answer);
- the connection was refused, reset or aborted, or the host or network was unreachable;
- the connection or the request timed out;
- the answer was cut off before its end;
- a TLS handshake was cut off by a lost link (an I/O or socket error, with no certificate or trust error);
- a proxy asks for a sign-in (HTTP `407`) in place of the tunnel to Azure;
- the call did not answer within this tool's own time limit for it (metric
  requests aside, see below). A slow answer does not prove the network is down,
  so such a call waits for the network only once; a second time limit on the
  same call uses the call's own retries. For the AVD user count calls that once
  is for the whole AVD user count step of the subscription, which waits for the
  network at most 5 times in all.

These failures do **not** start the network wait. Each keeps the retries its call already has:

- any answer from Azure that carries an HTTP status: for example `401`, `403`,
  `404`, `429` (throttled) or `5xx` (an Azure error);
- a TLS failure on a certificate, trust or protocol rule, and a handshake error with no cause;
- a proxy that refuses the tunnel to Azure for another reason than a missing sign-in (for example HTTP `403`);
- any other error.

The failure is read from the error's type and code, which are the same on
Windows, Linux and macOS. The message text is read only when the error carries no code.

On PowerShell 7.0 to 7.3 (.NET Core 3.1 to .NET 7) a TLS handshake cut off by a
lost link carries no code: it is read from the error's types and source, an
[IOException](https://learn.microsoft.com/en-us/dotnet/api/system.io.ioexception)
of the TLS layer inside the HTTP client's
[HttpRequestException](https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httprequestexception),
with no
[AuthenticationException](https://learn.microsoft.com/en-us/dotnet/api/system.security.authentication.authenticationexception)
(a certificate, trust or protocol rule). On those versions an answer on the TLS
port that is no TLS at all (for example a plain HTTP page of a captive portal)
has the same form, so it starts the network wait too; on PowerShell 7.4 it is a
TLS failure, which does not.

Behind a proxy, a refusal by the proxy is an answer of the proxy, not a lost
network, so it is not waited for, except for a proxy that asks for a sign-in
(HTTP `407`): no call reaches Azure then, whatever the subscription, so the run
waits, for a proxy that renews its sign-in. When three health checks in a row, at
15, 45 and 105 seconds, get `407` for Azure Resource Manager, the wait gives up
and the run stops as in [When the wait gives up](#when-the-wait-gives-up). When
Azure Resource Manager answers and only another host gets `407`, that host counts
as silent (see
[When only the other host stays silent](#when-only-the-other-host-stays-silent)).
Check that PowerShell reaches Azure through the proxy before a long run. The HTTP client takes the proxy from the `HTTPS_PROXY`,
`HTTP_PROXY`, `ALL_PROXY` and `NO_PROXY` environment variables, or, when they are
not set, from the user's proxy settings on Windows and the system's on macOS
([HttpClient.DefaultProxy](https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httpclient.defaultproxy)).

## Time limits on Azure calls

Every Azure call the run makes, except a person's sign-in with
`Connect-AzAccount` (see [Limits](#limits)), has a time limit, so a call on a
dead connection cannot hang the run. A call that runs out of time is given up
and the run goes on.

| Call | Time limit | Network waits for one call |
|---|---|---|
| Resource Graph page (resource discovery, resource counts) | 120 s | up to 5 |
| Usage (consumption) page | 180 s | up to 5 |
| Marketplace usage page, and the billing agreement asked for after a refusal | 180 s | up to 5 |
| Foundry account and model deployment reads for Marketplace usage | 120 s | up to 5 |
| Switch to a subscription before its usage is read | 120 s | up to 5 |
| Up-front role and usage checks | 120 s | up to 5 |
| Up-front question whether the Marketplace usage may be read (asked once, never repeated, and the billing agreement once after a refusal; none starts later than 60 s after the first) | 30 s | none |
| Sign-in token checks, tenant lookup, tenant switches, subscription lists | 120 s | up to 5 |
| Service principal and managed identity sign-in of a direct run, and their reconnect | 600 s | up to 5 |
| Microsoft Fabric capacity calls | 120 s | up to 5 for the subscription's Fabric step |
| AVD user count calls (diagnostic settings, workspaces, Logs query) | 120 s | up to 5 for the subscription's AVD user count step |
| VM size list for one region | 300 s | 1 |
| Azure Monitor metric request, per resource (one attempt) | 120 s | up to 3 for the requests of one batch of resources |
| Azure Monitor batch metric request (`-UseBatchMetrics`, one attempt) | 120 s | 1 |
| Azure Monitor data plane token (`-UseBatchMetrics`) | 120 s | none |
| Resource Graph count for the `Metrics:` line before collecting (one query for each 1,000 subscriptions, one attempt each; the line is left out when one fails) | 120 s | none |

A service principal or managed identity sign-in has the length of the whole
network wait as its limit. Besides its token it lists the subscriptions the
identity sees, to fill its contexts (25 by default, `-MaxContextPopulation` of
[Connect-AzAccount](https://learn.microsoft.com/en-us/powershell/module/az.accounts/connect-azaccount)),
so a principal that sees very many subscriptions, or a slow managed identity
endpoint, can take minutes and still sign in. One that has not answered after 10
minutes is tried once more, so a sign-in that never answers stops a direct run
after about 20 minutes, or about 30 when the sign-in address of a service
principal does not answer the health checks between the two tries either.

A metric request that runs out of its time limit is sent once more, within its
own retries, and a second time limit ends it; it does not start the network
wait. A metric request that fails because the network did not carry it does.
With `-UseBatchMetrics`, a batch request that gets no answer at all, before any
batch request of its region was answered in this run, is not retried, and the
rest of the run collects the metrics of that region one resource at a time (see
[Faster metrics for big tenants](../README.md#faster-metrics-for-big-tenants--usebatchmetrics)).

A network wait repeats only while each wait ends with Azure answering. When the
cap in the table is reached, the next network failure of that call uses the
call's own retries.

A Logs query of the AVD user counts shared by the pools of several
subscriptions (a direct run) waits only while each of those subscriptions
has a wait left, and each wait counts for each of them.

A switch to a tenant that runs out of its time limit is left running, and it
could still land later and move the run to that tenant. So when the switch has
failed, the run waits up to 120 seconds more for it to end before it checks the
context, and the log says so when it has not ended by then. Each usage page is
read only after a check that the context is on its own subscription.

The first time-limited call of each Az module in a process also starts the
PowerShell runspaces that run those calls, and loads the module there. That start
has its own time limit, equal to the call's, and the call's own limit counts from
after it, so a first call can take about twice its limit. A start that has not
ended within its limit is read as a call that ran out of time. When a module of
the session does not load there, the log says so once, with the module's name.

## The ten-minute wait and its health checks

After a network failure, the run pauses and checks whether Azure can be reached:

- The checks start 15, 45, 105, 225, 345, 465 and 585 seconds after the wait
  began (each at most about 1 second late). A slow check does not move the later ones.
- The wait has a budget of 600 seconds (10 minutes). No check starts at or after
  that time, and no check runs past it. When the last check (at 585 seconds)
  fails, the wait gives up: between 585 and 600 seconds after it began.
- Each check is one HTTPS `GET` of the Azure Resource Manager root page of the
  signed-in cloud (`https://management.azure.com/` for the public cloud), with no
  sign-in, no token and no redirects, and a time limit of 15 seconds. It reads no
  data and changes nothing.
- Some calls go to another host than Azure Resource Manager: the Logs query of the
  AVD user counts, a Microsoft Fabric API call, a sign-in token check, the tenant
  lookup, a service principal sign-in, a switch to a tenant or a subscription (it
  can need a new token), and a batch metric request of a region whose batch
  endpoint answered earlier in the run. With a managed identity the tokens come from
  the machine itself, so its checks ask Azure Resource Manager only.
  After such a call fails, each check asks Azure Resource Manager first and then
  the root page of that host, and the wait ends when both answer. That request
  has no token either, follows no redirect and takes the same proxy as the run's
  calls, and an answer of any HTTP status but `407` (also `401`, `403` or `404`)
  means the host was reached. Both requests share the check's 15 seconds; the second one always
  gets at least 1 second, so the last check can end up to 1 second after the budget.
- A check counts as "Azure answered" only when the answer carries Azure Resource
  Manager's request id header, or Azure Resource Manager's error body. A proxy,
  gateway or sign-in page that answers without them does not count. Nor does a
  redirect, `407` or `408`. An Azure `5xx` answer counts: the network is back, and
  the call's own retries handle the `5xx`.

The console shows the wait. For example, a sequential run whose DNS came back
after the second check:

```text
[network] Azure could not be reached during a Resource Graph query; pausing this run. No subscription attempt is counted.
[network] health check 1 at 15 s
[network] health check 1: DNS failed
[network] health check 2 at 45 s
[network] Azure answered again (HTTP 400) after 00:45; repeating the same call
```

The time after `Azure answered again` is the time measured since the wait began.
While one subscription is collected, each line can start with the first 8
characters of its subscription id, in brackets. In a parallel stream the first line says
`pausing this stream` instead (see [Parallel streams](#parallel-streams)). When
the call only ran out of this tool's time limit, the first line says so instead,
for example `[network] a Resource Graph query did not answer within 120 s (this tool's time limit for the call); checking whether Azure answers, pausing this run. No subscription attempt is counted.`

### When only the other host stays silent

When Azure Resource Manager answers and the host of the failed call does not, the
check says so and the wait goes on:

```text
[network] health check 1: Azure Resource Manager answered (HTTP 400), but api.loganalytics.io did not: DNS failed
```

When that host stays silent and Azure Resource Manager answered any check of the
wait, the network is not marked as down and the run does not stop, also when Azure
Resource Manager missed the last check. The same call is made again, and then ends as
its own retries end it (see [Limits](#limits)). The run (a stream, with parallel
streams) keeps the host in mind: a later wait for a call to it asks Azure Resource
Manager only. So a host that stays silent costs a run, or a stream, one whole
wait, and all such hosts together cost it at most 20 minutes: after that, every
wait asks Azure Resource Manager only. A host name with no address, such as a wrong
address in the settings, is given up after three checks in a row that find none
(at 105 seconds). The log says:

```text
[network] api.loganalytics.io did not answer for 09:45, while Azure Resource Manager did; repeating the same call and going on. This run does not wait for api.loganalytics.io again.
```

When Azure Resource Manager missed the last check, the line says that in place of
`while Azure Resource Manager did`. If all of Azure is lost by then, the next call to
Azure Resource Manager waits as described above, and that wait stops the run.

Each process counts its own 20 minutes: the run itself, and each parallel stream. The
streams wait at the same time, so silent hosts add at most about 40 minutes to a run
with parallel streams and at most about 20 minutes to one without. A stream never
starts a second time in a run, and the metric requests that run side by side wait in
the process that started them.

## When Azure answers again

- The run sends the same call again: the same Resource Graph page, the same usage
  page with the same continuation token, the same metric request, the same switch
  to the subscription.
- No retry of that call is used, and the subscription gets no failed run.
- A usage page is written to the report once, after it was read, so a page sent
  again is not written twice.
- The run goes on as if the outage had not happened. If no other problem
  occurred, the run ends with exit code `0`.

## When the wait gives up

When no health check finds Azure Resource Manager within the 10-minute budget, the run marks the
network as down for the rest of the process and stops safely. The last wait line
says so, with the time measured since the wait began (here the last check failed
at once):

```text
[network] Azure could not be reached for 09:45; stopping safely. Once Azure can be reached, run the command this run prints at its end to go on.
```

A direct `ResourceInventory.ps1` run says instead:
`Once Azure can be reached, run the same ResourceInventory.ps1 command again.`
When a proxy asked for a sign-in at three checks in a row, the wait gives up at the
third, and the line ends with
`The proxy between this machine and Azure asks for a sign-in (HTTP 407): see "Behind a proxy" in the README.`

The address of a proxy can hold a user and a password
(`http://<user>:<password>@<proxy>:<port>`), and .NET repeats the whole address in
its error text when the proxy refuses a request. The tool writes `***` in place of
the user and the password, on the screen and in each file it writes; the proxy's
name and port stay. It cannot reach a transcript that you started yourself in the
same session, nor what other programs write, nor an error that ends a run without
`-Obfuscate` and that PowerShell itself prints on the screen. A run that was stopped by force while
the sign-in failed can leave the text in its own transcript: look for the address of
the proxy in that file before you send it to anyone.

Once the network is marked down, the process sends no further up-front check,
switch to a subscription, usage page, Marketplace usage page, Foundry account
read, metric request, VM size lookup or AVD user count call, and it starts no new
sign-in. The data those calls would have read is recorded as not
collected.

### During the checks before collection

The sign-in's token checks, the tenant lookup, the subscription list and the
up-front role and usage checks all run before anything is collected. When the
wait gives up during any of them, the run prints:

```text
Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything (exit 1). Once Azure can be reached, run the same command again.
```

It gives no access or usage verdict for the check the network ended, counts no
failed run, and leaves the resume state as it was on disk. A `-PreflightOnly`
run stops the same way. A direct run names `the same ResourceInventory.ps1 command` instead.

A sign-in token check can also get no answer within its time limit while the
wait finds Azure Resource Manager answering, for example when a proxy or
firewall lets Azure Resource Manager through but not the Microsoft Entra sign-in
address. The wait then goes on for that address too, up to its 10 minutes. When
it stays silent, the run starts no sign-in, since a sign-in asks that same address
and has no time limit, and stops with exit 1:

```text
Az PowerShell: the token check for tenant <tenant> got no answer in time, so no sign-in is started (it would wait on the same sign-in address with no time limit); stopping. Check that this machine reaches the Microsoft Entra sign-in address (login.microsoftonline.com) through its proxy and firewall, then run the same command again.
```

The address is the one of the context's cloud: `login.microsoftonline.com` in
the public cloud, `login.microsoftonline.us` in Azure Government and
`login.chinacloudapi.cn` in Azure China (`ActiveDirectoryAuthority` of
[Get-AzEnvironment](https://learn.microsoft.com/en-us/powershell/module/az.accounts/get-azenvironment)).
When the check after the run's one sign-in gets no answer, the line says `after
the sign-in got no answer in time, so the sign-in cannot be checked and no second
sign-in is started`.
`Run-AllSubscriptions.ps1` prints the line after `ERROR: `.

A direct run in a session with a console does not stop at the check before a
user's sign-in: a person is there, so it warns and signs in, and the person can
stop a sign-in that waits too (Ctrl+C). Only the tenant the run collects is
checked: with `-TenantID`, a cached sign-in on another tenant is not.

Before the metrics or consumption phase of a direct run, such a token check
makes no reconnect: the phase goes on, and its own calls have their time limits
and the network wait. Under `Run-AllSubscriptions.ps1` (`-RunAllSubs`), which
signs in once before it collects, the phase is skipped for that subscription with
an error, as for any token check there that gives no token.

### While `Run-AllSubscriptions.ps1` collects

- The subscription being collected when the wait gave up:
  - if its report zip was written, the report is kept but is incomplete (its
    usage and metrics may be missing or partial), and it is named under
    `Stopped By Network`;
  - if no report zip was written, it is named under `Not Collected`.
- Every subscription after it is not started and is named under `Not Collected`.
  None of them waits another 10 minutes.
- No failed run is counted for any of them, so the stop does not bring a
  subscription closer to the retry limit (3 failed runs in a row).
- Every subscription completed before the stop stays completed.
- The run still builds the consolidated zip of the reports it has, and prints
  the command to go on. It is one command, with `-Resume`: it collects the
  subscriptions on the retry list too, and its zip holds the reports of the
  whole run:

```text
Not Collected:           2 (sub-c, sub-d) - Azure could not be reached for 10 minutes, so the run stopped before it collected them; no failed run is counted for them
Once Azure can be reached, continue the run to collect them:
  ./Run-AllSubscriptions.ps1 -TenantID 12345678-1234-1234-1234-123456789012 -Resume -Obfuscate
```

After a proxy asked for a sign-in, the line names no time.

The printed command carries the run's own settings (`-Obfuscate`,
`-SkipMetrics`, `-SkipConsumption`, `-IncludeDisabled`,
`-IncludeNetworkResources`, `-DeviceLogin`, and `-SubscriptionID` for a run of
one subscription), so it continues the same run.

### While a direct `ResourceInventory.ps1` run collects

A direct run keeps no resume state. When the wait gives up:

- during resource discovery (Resource Graph), it writes no report and exits `1`
  with `Resource discovery failed`;
- later (VM sizes, metrics, usage), it sends no further context switch, usage
  page or metric request, records the remaining usage and metrics as not
  collected, still writes its report, prints
  `Azure could not be reached for the whole network wait, so this report is incomplete. Once Azure can be reached, run the same ResourceInventory.ps1 command again.`
  and exits `3` (`5` when a collector also failed). This is so with
  `-SkipConsumption` too.

## What is kept, and what is collected again

Progress is saved per subscription, in the resume state file
`InventoryReports/.resume-state-<tenant key>.json` (see
[Resuming an interrupted run](../README.md#resuming-an-interrupted-run)).

| Subscription | Saved state | What `-Resume` does |
|---|---|---|
| Completed before the stop | Completed, with the path of its report zip | Skips it and carries its report zip into the new consolidated zip. |
| Stopped By Network (report kept, incomplete) | On the retry list, with its reason; its failed-run count as it was before this run | Collects it again; its metrics go on from the answers already read. |
| Not Collected, being collected at the stop | On the retry list; its failed-run count as it was before this run | Collects it again; its metrics go on from the answers already read. |
| Not Collected, not reached | No change: not completed | Collects it. |

Limits on progress inside one subscription:

- While the process runs, the current request is kept in memory: the same
  metric request, or the same usage page with Azure's continuation token for the
  next page. That is what lets the run send the same call again after a short outage.
- Metric answers are saved to disk as they come in: at the end of each batch of
  about 250 metrics, at least every 5 minutes while requests are answered, and at
  Ctrl+C. A later run that continues this one asks Azure Monitor only for the
  rest (see [Metrics of a subscription that was stopped](../README.md#metrics-of-a-subscription-that-was-stopped)).
- The rest of an unfinished subscription is collected again from the start: its
  inventory and all its usage pages. No last usage page is saved.
- A half-written report is never used: a subscription counts as completed only
  once its report zip is written and no part of it is incomplete.
- The consolidated zip of a run that stopped still holds the incomplete report
  of a `Stopped By Network` subscription. Share the consolidated zip of the run
  that finished the work, not the one of the run that stopped.

## Parallel streams

With `-ParallelStreams`, each stream is its own PowerShell process, and each
process waits for the network on its own:

- A network failure in one stream pauses only that stream. Its lines say
  `pausing this stream`. The other streams go on until they hit the loss themselves.
- There is no shared pause across streams. One outage can show one wait, with
  its own health checks, in each stream that hit it, each starting from that
  stream's own first failure. This costs no extra time, since the streams wait at
  the same time: each waits at most 10 minutes and asks Azure at most 7 times in
  one wait, 15, 45, 105, 225, 345, 465 and 585 seconds after its failure. A stream
  that failed later also waits longer, so it can still go on when Azure comes back
  after the first stream has stopped.
- When a stream's wait gives up, that stream starts no further subscription of
  its share. The other streams keep their own state: a stream whose own wait
  ended well, or that was not affected, goes on.
- At the end, the run lists the subscriptions each stopped stream left under
  `Not Collected` and `Stopped By Network`, as a sequential run does, and prints
  the same command to go on.

The checks before collection run up to 8 subscriptions at a time. Each check that
hits the loss waits on its own. Once one of those waits gives up, the checks after
it send nothing, and the run stops before collection as described above.

Within one subscription, metric requests run in parallel. The requests the
network did not carry are held back until the others of that pass are done.
Then the run waits for the network once for all of them, and sends them again.

## Exit codes and output

`Run-AllSubscriptions.ps1`:

| Code | After network loss |
|---|---|
| `0` | Azure answered within 10 minutes every time, and nothing else went wrong. |
| `1` | The wait gave up before collection (sign-in, tenant lookup, subscription list, or up-front checks). Nothing was collected. |
| `2` | The wait gave up while collecting, and at least one subscription is `Not Collected`. Code `2` wins over `3` to `5`. The consolidated zip is still made for the reports the run has. |
| `3` | The wait gave up while collecting, and every affected subscription kept its report (`Stopped By Network`), for example when it was the last subscription. |
| `5` | As `3`, and a collector also failed. |

`ResourceInventory.ps1` (direct run):

| Code | After network loss |
|---|---|
| `0` | Azure answered within 10 minutes every time, and nothing else went wrong. |
| `1` | The wait gave up before collection, or during resource discovery. No report was written. |
| `2` | No report zip was written for another reason (`No report was written`). |
| `3` | The report was written, but the wait gave up during the run, so it is incomplete. |
| `5` | As `3`, and a collector also failed. |

Other output:

- The end-of-run summary names the affected subscriptions under `Not Collected`
  and `Stopped By Network`, and the `Exit code` lines name the cause.
- The usage of a subscription the run could not read is named in the
  `FAILED (consumption)` lines, for example
  `Consumption not collected: Azure could not be reached for the whole network wait earlier in this run, so no usage page was asked for.`
- Metrics not sent are recorded as failed (`MetricError` set in the report) and
  named in the `FAILED (metrics)` lines.
- VM sizes that could not be read leave the CPU and memory of those virtual
  machines and scale sets blank. They are named in the `FAILED (VM sizes)` lines,
  and `Run-AllSubscriptions.ps1` also lists them under `VM Sizes Incomplete`.
- When the wait gives up during the Microsoft Fabric step, the capacity shows
  `ApiUnavailable` and the report counts as incomplete, so the next run collects
  that subscription again.
- `RunSummary.log` in the consolidated zip lists the same counts, with the
  `Which flag to use` guide.

## Commands to run after an outage

Run these once Azure can be reached again, from the tool's folder, as the same
user on the same machine (or Cloud Shell with the same storage). The resume state
is in the inventory folder: `$HOME/InventoryReports` on Linux, macOS and Cloud
Shell, `C:\InventoryReports` on Windows.

**A `Run-AllSubscriptions.ps1` run that stopped while collecting (exit `2`, `3` or `5`):**
run the command it printed. It is the original command with `-Resume` (or with
`-Fresh`, when the run says a run that continues it is not safe: the resume
state on disk may not hold this run's records, so a run that continues it can
skip a subscription and carry its earlier report; or when a report zip that
run would have to carry is gone and cannot be put into a new consolidated zip):

```powershell
./Run-AllSubscriptions.ps1 -TenantID "12345678-1234-1234-1234-123456789012" -Resume
```

Add the same settings the first run had (for example `-Obfuscate`). The printed
command already holds them. A run with different settings stops before it signs
in, and names each setting. `-Resume` continues the run at any age (with a
warning past `-ResumeMaxAgeDays`). The same command without `-Resume` continues
it too, unless the run started more than `-ResumeMaxAgeDays` days ago (7 by
default); then it starts a new run.

**A `Run-AllSubscriptions.ps1` run of one subscription:** the printed command
keeps `-SubscriptionID`:

```powershell
./Run-AllSubscriptions.ps1 -TenantID "12345678-1234-1234-1234-123456789012" -SubscriptionID "87654321-4321-4321-4321-210987654321" -Resume
```

**A run that stopped before collection (exit `1`, `the run stopped before it collected anything`):**
run the same command again. Nothing was collected, so there is nothing to continue.

**A direct `ResourceInventory.ps1` run:** run the same command again. It
collects the whole scope again, since a direct run keeps no resume state:

```powershell
./ResourceInventory.ps1 -TenantID "12345678-1234-1234-1234-123456789012" -SubscriptionID "87654321-4321-4321-4321-210987654321"
```

Do not use these after a network stop:

- `-ResumeFailedOnly`: it retries only the retry list, so the `Not Collected`
  subscriptions the run never reached are left out. Such a run names them
  under `Not Collected` again, keeps the resume state and ends with exit code
  `2`; the same command without `-ResumeFailedOnly`, with `-Resume`, then collects them, and names and does not collect one that still has no read role. On its console the stopped
  run does not name `-ResumeFailedOnly` as a way on while a subscription is
  on no retry list: its `Pending Retries` lines say to run the same command
  without `-Fresh` or `-ResumeFailedOnly`, with `-Resume`, and its
  `Subscriptions Failed` lines say to run the same command again (without
  `-Fresh`), or with `-Resume`, and not `-ResumeFailedOnly`. That includes a
  subscription listed under `Subscriptions Failed` that its stream could not
  save, so it is not on the retry list either. The `Which flag to use` guide
  in `RunSummary.log` of the consolidated zip still lists the
  `-ResumeFailedOnly` command for the retry list: after a network stop that
  run leaves out the subscriptions the stopped run never reached and ends
  with exit code `2`, as above.
- `-Fresh`: it starts a new run and collects every subscription again, the
  completed ones included. The one exception: the run printed the `-Fresh`
  command itself, because a run that continues it is not safe, or because a
  report zip that run would have to carry is gone.

## A process that stays open after a stop

A call given up on its time limit can still be waiting on the dead connection
inside the process. So that it cannot keep the process open, the run ends its
own process at once, after every result is saved, when it owns that process:
when it was started with `pwsh -File` (without `-NoExit`), or with a
`pwsh -Command` that runs only the tool's script. It keeps its exit code and prints:

```text
2 Azure call(s) were given up while still waiting; ending this process directly so they cannot keep it open.
```

A run started at a PowerShell prompt (for example in Cloud Shell) is not ended,
because the process is your session. It goes back to the prompt, and the line
says instead that the session closes within about 5 seconds when you leave it
(or that the process ends once its command is done). When you see that line,
start the next run in a new PowerShell window: metric requests still stuck in the
old session can hold its request slots. A later run in the same session whose
slots are all held sends no metric request, marks the metrics incomplete, and
says `Run the tool again in a new PowerShell window.` Its last lines list the
subscription under `no Azure Monitor request was sent`.

For unattended runs, start the tool with `pwsh -File`, for example:

```powershell
pwsh -NoProfile -File ./Run-AllSubscriptions.ps1 -TenantID "12345678-1234-1234-1234-123456789012"
```

## Limits

- The wait is per process. Parallel streams do not pause together (see
  [Parallel streams](#parallel-streams)).
- A person's sign-in (`Connect-AzAccount` in a browser, in the Windows sign-in
  window, or with a device code under `-DeviceLogin`) has no time limit and no
  network wait: the run waits until you finish it, or until you stop the run
  with Ctrl+C. `Connect-AzAccount` has no time limit to set
  ([Connect-AzAccount](https://learn.microsoft.com/en-us/powershell/module/az.accounts/connect-azaccount)).
  A device code can be used for 15 minutes by default, then Microsoft Entra
  ends that sign-in
  ([device authorization grant](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-device-code)).
  Once the network is marked down the run starts no sign-in, nor after a token
  check that got no answer in time, but for a direct run in a session with a
  console (see [During the checks before collection](#during-the-checks-before-collection)).
  A service principal or managed identity sign-in needs no person and has the
  time limit in the table above.
- Of the progress inside a subscription, only its metric answers are saved (see
  [What is kept, and what is collected again](#what-is-kept-and-what-is-collected-again)).
- The health check proves only that Azure Resource Manager answers over HTTPS.
  It says nothing about access. A call that still fails after Azure answers uses
  its own retries.
- Three kinds of call made while data is collected go to other hosts than Azure
  Resource Manager. When only that host stays silent for a whole wait (see
  [When only the other host stays silent](#when-only-the-other-host-stays-silent)),
  each later wait for it ends at the first check that Azure Resource Manager
  answers, and then:
  - the Logs query of the AVD user counts (`api.loganalytics.io`) waits once for
    that query, then uses its own retries (next point);
  - a Microsoft Fabric API call (`api.fabric.microsoft.com`) is made again after
    each wait until the cap of waits in
    [Time limits on Azure calls](#time-limits-on-azure-calls) is reached; then
    its capacity's row is `ApiUnavailable` at once (Fabric calls are tried again
    only after a `429`);
  - a batch metric request of `-UseBatchMetrics` (`metrics.monitor.azure.com`)
    is made again until that cap is reached; then it uses its own retries. A
    batch metric request of a region whose batch requests have had no answer in
    this run is the one exception: it is not retried, and the rest of the run
    collects the metrics of that region one resource at a time (see
    [Time limits on Azure calls](#time-limits-on-azure-calls)). A wait for such a
    region asks Azure Resource Manager only. Lost requests of several regions
    share one wait, which asks the endpoint of one of them, and once one batch
    endpoint stayed silent for a whole wait no other one is waited for.
- The check asks the root page of the other host, not the failed call. A host that
  answers there and still loses the call ends the wait.
- A token that a call renews by itself also asks another host, the sign-in
  address. The wait after such a failure asks Azure Resource Manager only.
- When a Logs query of the AVD user counts fails for the network again right
  after a wait that let it be sent again, that query
  does not wait again: it uses its own retries, and the run log says so. The
  next Logs query waits again while each of its subscriptions has a wait left, and a
  query that only ran out of its time limit is not read as such a failure.
- An outage that comes and goes can start more than one wait for the same call,
  up to the caps in [Time limits on Azure calls](#time-limits-on-azure-calls).
- Each Azure call except a person's sign-in (above), and each wait for the network, has
  a time limit, unless the calls' limits are turned off (below); the run as a
  whole has none, unless you set one with `-TimeLimitMinutes`. A run that is
  slow, and not stuck, takes as long as its work.
- The time limits can be turned off (below). A call on a dead connection can
  then wait without end.

The environment variable `RDA_BOUNDED_CALLS` set to `0` turns every time limit
off, metric requests included. Use it only when the time-limited calls misbehave
on your host. A run with it says once, in a warning, that its Azure calls have no
time limit:

```powershell
$env:RDA_BOUNDED_CALLS = '0'
```

To turn the time limits back on in that session:

```powershell
Remove-Item Env:RDA_BOUNDED_CALLS
```

---

Related: [Recovery & diagnostics features](recovery-and-diagnostics.md) · main [README](../README.md).
