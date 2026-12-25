#Requires -Version 7.2
<#
.SYNOPSIS
    Gather the logs of a Run-AllSubscriptions.ps1 run, finished or stopped
    (for example with Ctrl+C), into one support zip, without the report data.

.DESCRIPTION
    Reads the inventory folder and changes nothing in it. Into
    <OutputPath>/RdaSupportLogs_<UTC time>Z.zip it copies only:

      logs/         RunAllSubscriptions_transcript_*.txt, RunAllSubscriptions_failures_*.log,
                    RunAllSubscriptions_diagnostics_*.log, DebugLog_*.log and ErrorLog_*.log
                    at the top of the inventory folder; also the Transcript_Log_*.txt,
                    Diagnostics_*.log, DebugLog_*.log and ErrorLog_*.log of a direct
                    ResourceInventory.ps1 run whose -OutputDirectory is that folder
      logs/<folder> Transcript_Log_*.txt, Diagnostics_*.log, DebugLog_*.log and ErrorLog_*.log
                    in each report folder one level down (named <report name><stamp>,
                    as the tool makes it), whose names carry that stamp
      resume/       the resume state, run lock and stream summary files
                    (.resume-state-*, .run-lock-*, .rda-stream-*-summary.json),
                    the per-stream state files a run moved aside too
      run-summary/  RunSummary.log, read from each consolidated zip
                    (AllSubscriptions_ResourcesReport_<time>.zip, or -2 to -100), from
                    one still named rda-build-<32 hex>.partial, and from each
                    .rda-bundle-<run key>-<4 hex> folder a stopped run left behind; a
                    zip renamed to any other name is not read. A run stopped
                    with Ctrl+C ends before it writes RunSummary.log, so having
                    none is normal for such a run.
      manifest.csv  every file in the inventory folder and up to 3 folders down
                    (name, size, last write time UTC, SHA-256) and what was done
                    with it; a deeper folder is named, its files are not listed
      README.txt    what the zip holds and what it leaves out

    It needs only this one file, so it can be saved next to any copy of the
    tool and run there. Exit code 0: the zip was written. Exit code 1: no
    zip (the message says why). The zip is built as <name>.zip.partial and
    named .zip only once it is checked; a stopped bundle removes that file,
    but a killed process cannot, so a .zip.partial left in -OutputPath is no
    finished bundle and can be deleted.

    Every other file is listed in manifest.csv and not copied: Consumption,
    Inventory and Metrics files, report zips, HTML reports, the obfuscation
    dictionary. A .metrics-progress-<run key>-<run id> folder (the metric answers
    kept for a run that goes on: hashes and numbers, no names) is named, not
    entered. Files and folders whose name says they can hold a sign-in (the
    Az context copies a parallel run writes, token caches, keys, credential
    files) are listed by name (a file also by size and time) and never opened
    (in a report folder's name, and in the names of its logs and of a direct run's
    logs at the top, the report name, often a company's, may hold words such as
    pass, cert or auth);
    such folders are not entered (on Linux and macOS find(1) reads the types of
    their entries to find named pipes, and opens nothing; without a working
    find(1) the script stops). A file whose name is
    not one the tool writes is listed by name, size and time, not opened. A log whose
    text looks like a sign-in token, a key or secret, a private key, a signed storage URL, a
    cookie header or a GitHub, GitLab or AWS key is not copied. The user and password of a web address, such
    as a proxy, are replaced by *** in the copy, and manifest.csv says so. Links in the inventory
    folder are never followed, and named
    pipes, sockets and devices found when the folder is read are never opened
    (one another process puts there while the bundle is written can make it wait). -OutputPath may be a
    link, but not one that leads into the inventory folder. On Windows and macOS a link that another
    process puts in and takes out again in the instant a file is opened is not seen. A folder that
    another process swaps for a link in the instant between its check and its listing can have the
    names, sizes and times of the files the link leads to listed; those files are opened only to be
    checked, never read, and a named pipe among them can make it wait.

    A wrapper transcript can go on recording the PowerShell session after a Ctrl+C, so commands
    typed later are in it too. A log is copied only up to the first command typed at the prompt:
    a line that starts with "PS <folder>> " (also with [DBG]:, a remote host in brackets or an
    environment in brackets in front), with a folder and "> ", with <user>@<host> and "$ ", "# ",
    "% " or "> ", or that holds a prompt sign of a theme (U+276F, U+279C, U+03BB, U+E0B0 to U+E0B7).
    Any other prompt is not told apart, and such a log is then checked and copied whole, as any other.

    The logs of a run without -Obfuscate, or of an older version, hold real names
    and ids (account, subscription ids, resource names). Those of a run with
    -Obfuscate show tokens, but its resume state, run lock and stream summary files
    hold real names and ids. Send the zip over a private channel only.

.PARAMETER OutputPath
    The folder to write the zip to. It is made when missing. It may not be
    the inventory folder or a folder inside it, also not through a link.

.PARAMETER InventoryRoot
    The inventory folder of the run. Default: the folder Run-AllSubscriptions.ps1
    writes to ($HOME/InventoryReports, or C:\InventoryReports on Windows).
    For a direct ResourceInventory.ps1 run with -OutputDirectory, give that
    folder: its logs in any other folder are listed, not copied, and the script
    says how many it left out.

.PARAMETER SinceTime
    Only take files last written at or after this time (to keep to one run).
    Older files are neither copied nor listed; links, named pipes, sockets and
    devices, sign-in folders, folders that could not be read and folders too
    deep are still named.

.EXAMPLE
    pwsh -NoProfile -File ./New-RdaSupportBundle.ps1 -OutputPath ~/RdaSupport

.EXAMPLE
    pwsh -NoProfile -File .\New-RdaSupportBundle.ps1 -OutputPath C:\RdaSupport -InventoryRoot D:\InventoryReports

.EXAMPLE
    pwsh -NoProfile -File ./New-RdaSupportBundle.ps1 -OutputPath ~/RdaSupport -InventoryRoot /data/rda-out

    The logs of a direct run made with ResourceInventory.ps1 -OutputDirectory /data/rda-out.
#>
param(
    [Parameter(Mandatory = $true)][string]$OutputPath,
    [string]$InventoryRoot,
    [datetime]$SinceTime
)

$ErrorActionPreference = 'Stop'
# find(1) exits 1 for a folder it may not read; that must not stop the script in a session that set this.
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# CultureInvariant: under tr-TR and az-AZ an ignore-case 'i' does not match 'I'.
$IgnoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
# Never opened: names that can hold a sign-in, a token or a key. No name the tool writes holds any of these
# words outside its report name, so any other log named with one is never taken.
# A resume or lock file of the exact shape the tool writes is taken before this check, whatever its tenant part
# spells (an older version named them with the tenant domain).
# A report folder (<report name><stamp>, at the top) and the logs the tool writes in it carry the report name, which
# is often the company's (README.md tells users to pass -ReportName "YourCompanyName"), and so do the logs a direct
# run writes at the top: for them only these words count, not pass, cred, cert, auth, private, token or key(s), which
# ordinary names hold too (Test-RdaSignInName).
$StrongSecretPattern = 'azcontext|azureprofile|azurermcontext|msal|bearer|cookie|api.?key|keyvault|keytab|secret|^\.env|\.env\z|\.pfx\z|\.p12\z|\.pem\z|\.key\z|id_rsa|id_ed25519|id_ecdsa|\.netrc|\.gitconfig\z|kubeconfig|publishsettings|\.ssh|\.aws|\.azure|\.gnupg|\.docker|\.kube|^\.git\z|^\.config\z|identityservice'
$SecretPattern = $StrongSecretPattern + '|token|auth|keys?(?![a-z])|cred|pass|private|cert'
# Checked on the text of every file before it is copied, and again on every copied zip entry after: a sign-in
# token, a private key, a key or secret, a signed storage URL, or a GitHub, GitLab or AWS key.
$OtherTokenPattern = (@(
        # Not glued after a letter or digit, so a long run of eyJ is checked in linear time.
        '(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.'                 # a JWT (Azure sign-in tokens)
        # A JWT header on its own line, for a token that Format-List wraps: {"typ":"JWT" / {"alg": / {"kid":.
        '(?-i:\beyJ(0eXAiOiJKV1Qi|hbGciOi|raWQiOi)[A-Za-z0-9_-]{10,})'
        '-----BEGIN [A-Z ]*PRIVATE KEY-----'                                               # a private key
        '["'']?(?:\b|_)(access|refresh|id|session|security)[_-]?token["'']?\s*[:=]'            # a token as a field or name=value, any spelling (AWS_SESSION_TOKEN, SessionToken, X-Amz-Security-Token too)
        '(?:[?&]|\\u0026|%26|&amp;)sig(?:=|%3D)[A-Za-z0-9%+/=]{20,}'                        # a signed storage URL (SAS), also as JSON, a URL or HTML writes it
        '(?-i:(?<![A-Za-z0-9._-])[01]\.A[A-Za-z0-9_-]{40,})'                                 # a Microsoft Entra refresh token on its own (shape from memory)
        # A key in base64 on its own (a 32-byte service key is 44 characters): 40 or more with a capital, a small
        # letter and a digit, ended by '='. A hash in base64 is taken for one too; that is the safe side.
        '(?-i:(?<![A-Za-z0-9+/_=-])(?=[A-Za-z+/_-]*[0-9])(?=[a-z0-9+/_-]*[A-Z])(?=[A-Z0-9+/_-]*[a-z])[A-Za-z0-9+/_-]{40,}={1,2}(?![A-Za-z0-9+/_=-]))'
        '(?-i:(?<![A-Za-z0-9])[A-Za-z0-9]{52}JQQJ99[A-Za-z0-9]{26}(?![A-Za-z0-9]))'         # an Azure key with the common key mark (shape from memory)
        '(?-i:(?<![A-Za-z0-9+/])MII[A-Za-z0-9+/]{60,})'                                      # a certificate or a PFX in base64
        '\b(password|pwd)\s*=\s*[^\s;"''*]{1,7};'                                          # a short password in a connection string
        # A variable whose name ends in a secret word, given a quoted text ($sp_pass = '...').
        '\$(?:\w+:)?\w*(?:pass|passwd|passcode|passphrase|pw|pwd|secret|token|cred|key|pat)\s*=\s*(?:''[^''\r\n]{6,}''|"[^"\r\n]{6,}")'
        '\b(AccountKey|SharedAccessKey|SharedAccessSignature)\s*=\s*\S{8,}'                # a storage or bus connection string key
        '["'']?(?:\b|_|(?-i:(?<=[a-z])(?=[A-Z])))(client[_-]?secret|secret|access[_-]?key|secret[_-]?key|storage[_-]?key|account[_-]?key|api[_-]?key|password|pwd|pat)["'']?\s*[:=]\s*["'']?[^\s"'',;]{8,}' # a secret as a field or name=value
        # The same, with a quoted value that may hold spaces (a passphrase): 'red fox runs freely'.
        '["'']?(?:\b|_|(?-i:(?<=[a-z])(?=[A-Z])))(client[_-]?secret|secret|access[_-]?key|secret[_-]?key|storage[_-]?key|account[_-]?key|api[_-]?key|password|pwd|pat)["'']?\s*[:=]\s*(''[^''\r\n]{8,}''|"[^"\r\n]{8,}")'
        '\bAuthorization\s*:\s*(Bearer|Basic)\s+\S{8,}'                                    # an HTTP sign-in header
        '\bBearer\s+[A-Za-z0-9._~+/=-]{20,}'                                               # a bearer token
        '"(CacheData|TokenCache)"\s*:'                                                      # a saved Az context's token cache
        '\b(Set-)?Cookie\s*:\s*\S{1,256}?=\S'                                              # an HTTP cookie header (a sign-in session)
        # Vendor prefixes, in the case each vendor writes them: GitHub (docs.github.com, "GitHub's token formats"),
        # GitLab (docs.gitlab.com, "Token prefixes", with its session cookie), and AWS access key ids (IAM unique ID
        # prefixes AKIA, ASIA). (?-i:) keeps them case-exact, so a name such as asiaeastprodstorage1 is no match.
        # The 16 characters after an AWS prefix are A-Z and 2-7 (from memory, as secret scanners write the rule), so
        # an upper-case name holding 0, 1, 8 or 9 is no match either.
        '(?-i:\b(gh[pousr]_|github_pat_)[A-Za-z0-9_]{20,})'                                 # a GitHub token
        '(?-i:\bgl(pat|oas|dt|rtr?|cbt|jsrt|ptt|ft|imt|agent|wt|soat|ffct)-[A-Za-z0-9_-]{20,})' # a GitLab token
        '(?-i:\b_gitlab_session\s*=\s*[^;\s]{8,})'                                          # a GitLab session cookie
        '(?-i:\b(AKIA|ASIA)[A-Z2-7]{16}\b)'                                                 # an AWS access key id
        '(?-i:\bdapi[0-9a-f]{32}(-[0-9])?\b)'                                                # an Azure Databricks token (shape from memory)
        # A secret typed at the prompt: a wrapper transcript goes on recording the session after a Ctrl+C.
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\bConvertTo-SecureString\b).*-AsPlainText'                                   # a secret made a SecureString from text
        '(?:^|\s)-(Secret|ClientSecret|Password|CertificatePassword)\s+["'']'                # a secret given as a quoted argument
        # An option whose name ends in a secret word, with a text value of 8 or more (--admin-password x, -Password x);
        # a value in brackets or a variable ($x, (Read-Host ...)) is no text.
        '(?:^|\s)--?[A-Za-z-]*(password|passwd|secret|pwd)(\s+|=)(["'']?[^\s"''($<][^\s"'']{7,}|''[^''\r\n]{8,}''|"[^"\r\n]{8,}")'
        # The password option of the commands that take one as a short option, in its own case: -p after docker
        # login and az acr/sql/mysql/postgres, -P for sqlcmd (its -p prints statistics), and -p<password> glued for
        # mysql (its -P is the port, and -p alone asks; a password may start with -). ssh -p 22 is no match.
        # Each rule that looks for a command and then for its option is tried only from the line start, with the
        # command found once (an atomic group), so a line that names the command many times is checked in linear time.
        # A VERBOSE: line (a -Verbose run's module load lines name such commands) is no command typed at a prompt.
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\b(docker\s+login|az\s+(acr\s+login|sql|mysql|postgres|vm\s+user\s+update|webapp\s+config\s+container\s+set))\b).*\s(?-i:-p)(\s+|=)\S'
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\bsqlcmd\b).*\s(?-i:-P)(\s+|=)?\S'
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\bmysql\b).*\s(?-i:-p)\S'
        # Commands that print or set a secret with no secret word beside the value: the whole log is withheld.
        '"name"\s*:\s*"password[12]?"'                                                      # ACR's password JSON (az acr credential show itself is taken by the az shape)
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\baz\s+keyvault\s+secret\s+(set|show)\b)'                                     # sets or prints a Key Vault secret
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\bGet-AzKeyVaultSecret\b).*-AsPlainText'                                     # prints a Key Vault secret
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\baz\s+containerapp\b).*\s(--secrets|-s)(\s+|=)[^\s=]+=\S'                    # sets a container app secret
        # More commands that print keys or secrets as bare values (Microsoft's Azure CLI and Az PowerShell references;
        # the cmdlet names from memory): key lists, ACR tokens, app settings, container app secrets.
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\baz\s+((servicebus|eventhubs|relay)\s+(\S+\s+){0,4}?keys\s+list|cognitiveservices\s+account\s+keys\s+list|redis\s+list-keys|search\s+(admin|query)-key\s+(show|list)|functionapp\s+(function\s+)?keys\s+list|cosmosdb\s+keys\s+list|storage\s+account\s+keys\s+list|acr\s+token\s+(create|credential\s+generate)|(webapp|functionapp)\s+config\s+appsettings\s+list|containerapp\s+secret\s+(list|show)|(datafactory|synapse)\s+integration-runtime\s+list-auth-keys?)\b)'
        # Any other az command group's key, credential, password or policy list, show or reset (signalr key list,
        # batch account keys list, appconfig credential list, local-user regenerate-password, deployment
        # list-publishing-credentials, iot hub policy show, ad sp create-for-rbac, ...): a shape, not a list.
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\baz\s+([a-z][a-z0-9-]*\s+){1,4}?(keys?\s+(list|show|renew|regenerate)|(list|regenerate|renew)-keys?|credentials?\s+(list|show|regenerate|renew|reset)|(list|regenerate|reset)-(passwords?|credentials?|publishing-(credentials|profiles))|policy\s+(list|show)|create-for-rbac)\b)'
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\baz\s+aks\s+get-credentials\b[^|;]{0,300}?\s(--file|-f)\s+-(?=\s|$))'  # prints an AKS kubeconfig
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\bkubectl\s+config\s+view\b[^|;]{0,300}?--raw\b)'      # prints a kubeconfig with its keys
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\bkubectl\b(?>[^|;]{0,200}?\bget\b)[^|;]{0,300}?(?<![\w.-])secrets?(?![\w-]))'  # prints Kubernetes Secrets (options and other kinds may come first; --raw .../secrets/...)
        # An integration runtime auth key, a kubeconfig's private key or token.
        '\bIR@[0-9a-f-]{36}@'
        '\bclient-key-data:\s*LS0tLS1'
        '^\s+token:\s*[A-Za-z0-9._~+/=-]{20,}'
        # Az cmdlets that print keys or credentials: any Get-Az...Key(s) by shape but Get-AzSshKey and
        # Get-AzKeyVaultKey (public keys, no secret), and a list of others (names from memory).
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\b(Get-Az(?!(Ssh|KeyVault)Keys?\b)\w+Keys?|Get-AzSearchAdminKeyPair|Get-AzNotificationHub\w*ListKeys?|Get-AzContainerRegistryCredential|Get-AzWebAppPublishingProfile|Get-AzFunctionAppSetting)\b)'
        # More ways to print a SecureString as text.
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\b(SecureStringTo\w+|PtrToString(Ansi|Auto|BSTR|Uni|UTF8))\b)'
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\bNetworkCredential\b).*\)\.Password\b'
        # A secret environment variable read or listed at the prompt ($Env:X_SECRET, echo $X_SECRET, printenv,
        # Get-ChildItem env:, GetEnvironmentVariable('X_SECRET')).
        '\benv:[\\/]?[A-Za-z0-9_]*(SECRET|PASSWORD|PASSWD|_PWD|TOKEN|_PAT|KEY)(?![A-Za-z0-9_])'
        '(?-i:\$\{?[A-Z0-9_]*(SECRET|PASSWORD|PASSWD|_PWD|TOKEN|_PAT|KEY)\}?)(?![A-Za-z0-9_])'
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\b(printenv|(Get-ChildItem|gci|Get-Item|gi|Get-Content|gc)\b[^|;]{0,200}?\benv:|(dir|ls|cat|type)\s+(-\w+\s+)*["'']?env:|(cd|sl|Set-Location|Push-Location|pushd)\s+env:|GetEnvironmentVariables\(|cmd(\.exe)?\s+/c\s+set\s*$))'
        # (dir, ls, cat and type are English words too, so for them env: must follow straight after options.)
        # The env command alone after a prompt-like mark prints every variable.
        # (Also after a prompt glyph such as U+276F, U+03BB, U+00BB or U+2192, and as /usr/bin/env.)
        '(?:^|[>$#%\u276F\u03BB\u00BB\u2192]\s*)(/usr/bin/)?env\s*(\|.*)?$'
        # A cmd.exe %X_SECRET% reference (cmd /c echo %X_SECRET%); %PATH% and the like stay copyable.
        '%[A-Za-z0-9_]*(SECRET|PASSWORD|PASSWD|_PWD|TOKEN|_PAT|KEY)%'
        '\bGetEnvironmentVariable\(\s*["''][A-Za-z0-9_]*(SECRET|PASSWORD|PASSWD|_PWD|TOKEN|_PAT|KEY)["'']'
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\b(ConvertFrom-SecureString|Get-Secret)\b).*-AsPlainText'                       # prints a SecureString or a vault secret as text
        '\.(GetNetworkCredential\(\)\.Password|SecretValueText)\b'                                # prints a credential's or a Key Vault secret's text
        # Key fields as key lists print them: primaryKey, secondaryKey, masterKey, primaryMasterKey, key1, key2.
        '["'']?(?:\b|_|(?-i:(?<=[a-z])(?=[A-Z])))((primary|secondary)([_-]?(master|read[_-]?only[_-]?master|shared))?|master)[_-]?key["'']?\s*[:=]\s*["'']?[A-Za-z0-9+/=_-]{16,}'
        '["'']?\bkey[12]["'']?\s*[:=]\s*["'']?[A-Za-z0-9+/=]{32,}'
        # A secret word glued to an upper-case name, as environment variables are (PGPASSWORD, SQLCMDPASSWORD).
        '(?-i:\b[A-Z][A-Z0-9]*(PASSWORD|PASSWD|PWD|SECRET))\s*=\s*(["'']?[^\s"'',;]{8,}|''[^''\r\n]{8,}''|"[^"\r\n]{8,}")'
        # A printed environment's lines (env, printenv, cmd /c set: NAME=value; Get-ChildItem env:: NAME   value)
        # for a secret-suffixed name.
        '(?-i:^\s*[A-Z][A-Z0-9_]*(SECRET|PASSWORD|PASSWD|_PWD|TOKEN|_PAT|KEY)(=\S|\s{2,}\S))'
        '^(?!\s*VERBOSE: (Exporting|Importing|Loading|Removing) )(?>.*?\baz\s+login\b).*\s(-p|--password)(\s+|=)\S'                                  # an az login with a password or secret
        '\baws\s+configure\s+(get|set)\s+(\S+\.)?(aws_secret_access_key|aws_session_token)\b'  # a command that prints or sets an AWS secret
        '(?:^|\s)-(StorageAccountKey|-account-key)(\s+|=)["'']?[A-Za-z0-9+/]{20,}'            # a storage account key given as an argument
        # A storage account key as Get-AzStorageAccountKey or az storage account keys list print it: 64 bytes in base64.
        '(?-i:(?<![A-Za-z0-9+/])[A-Za-z0-9+/]{86}==(?![A-Za-z0-9+/=]))'
        # Azure DevOps PATs (learn.microsoft.com, "Use personal access tokens", PAT format): 84 characters with AZDO
        # at 77 to 80, and the older 52 lower-case base32 characters; piped into az devops login.
        '(?-i:\b[A-Za-z0-9]{76}AZDO[A-Za-z0-9]{4}\b)'
        '(?-i:(?<![A-Za-z0-9])[a-z2-7]{52}(?![A-Za-z0-9]))'
        '\|\s*az\s+devops\s+login\b'
        # An Entra ID client secret, case-exact (the shape secret scanners such as gitleaks match, from memory:
        # Microsoft does not publish it): 3 characters, a digit, Q~, then 31 to 34 more.
        '(?-i:(?:^|[\\''"\x60\s>=:(,)])[a-zA-Z0-9_~.]{3}\dQ~[a-zA-Z0-9_~.-]{31,34}(?:$|[\\''"\x60\s<),]))'
    ) -join '|')
# What is left of the sign-in of a web address when Hide-RdaUrlSignIn could not replace it whole. A password typed
# with an @ and then / ? # a quote, < or a space in it ends for a URL at the first of these, so only its start
# became ***.
$OpenSignInPattern = (@(
        # A password with a quote in it, also with no user name, and a long token alone.
        '://[^/\s:@]*:[^/\s@]+@'
        '://[^/\s:@]{52,}@'
        # One more @ after ***@ in the line, other than the one of the next replaced address.
        '://\*{3}@(?>[^@]*)(?<!://\*{3})@'
        # No whole host after ***@: a name with a dot, a name with a port, or an IPv6 address.
        '://\*{3}@(?!(?:(?:[\w-]+\.)+[\w-]+(?::[0-9]{1,5})?|[\w-]+:[0-9]{1,5}|\[[0-9a-f:.%]+\](?::[0-9]{1,5})?)[.:]?(?:$|[\s/?#\\''"<>,;)\]}&|%]))'
    ) -join '|')
# A line that ends inside such an address; the rest of the password can start the next line.
$CutSignInPattern = '://(?:\*{3}@[^\s@]*|[^/\s:@]*:(?![0-9]{1,5}(?:[/?#]|$))[^/\s@]*)$'
$TokenTextPattern = $OtherTokenPattern + '|' + $OpenSignInPattern
# Never copied, whatever else the name says: the report data and its keys.
$DataPattern = '^(Consumption|Inventory|Metrics|Full_|ObfuscationDictionary)|\.(zip|csv|html?|xlsx|parquet)\z'
# \z, not $: in .NET $ also matches before a last line break, which a file name can end in.
# The exact names the tool writes (Run-AllSubscriptions.ps1 and ResourceInventory.ps1): a file named only like
# them is not taken.
$GuidPart = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
$StampPart = '[0-9]{17}[0-9a-f]{4}'
$TimePart = '[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}'
# The next free name a run takes when one is in use: none, then -2 to -100 (New-RunOutputFile, Move-RunOutputFile,
# Move-LegacyTenantFileAside).
$NextNamePart = '(-([2-9]|[1-9][0-9]|100))?'
$RootLogPattern = '^(' + (@(
        'RunAllSubscriptions_transcript_' + $TimePart + $NextNamePart + '\.txt'
        # The stream form without a run key is the one awslabs main writes.
        'RunAllSubscriptions_failures_' + $TimePart + '(-[0-9]{3}_[0-9a-f]{4}|_[0-9a-f]{8}_stream-[0-9]+|_stream-[0-9]+)\.log'
        'RunAllSubscriptions_diagnostics_' + $TimePart + '-[0-9]{3}_[0-9a-f]{4}\.log'
        # A -RunAllSubs run writes these at the root, and the wrapper never changes the report name.
        '(DebugLog|ErrorLog)_ResourcesReport_' + $StampPart + '_(' + $GuidPart + '|' + $StampPart + ')\.log'
        # A direct ResourceInventory.ps1 run writes its own into its -OutputDirectory, which may be the root.
        '(Diagnostics|DebugLog|ErrorLog)_.+_' + $StampPart + '\.log'
        'Transcript_Log_.+_' + $StampPart + '\.txt'
    ) -join '|') + ')\z'
$FolderLogPattern = '^(Transcript_Log_(?<Name>.+)_(?<Stamp>' + $StampPart + ')\.txt|(Diagnostics|DebugLog|ErrorLog)_(?<Name>.+)_(?<Stamp>' + $StampPart + ')\.log)\z'
# A report folder is <report name><stamp> (ResourceInventory.ps1: yyyyMMddHHmmssfff and 4 hex digits of the
# process id), and its logs carry _<stamp> in their names; logs in any other folder are not taken.
$ReportFolderPattern = '^(?<Name>.+?)(?<Stamp>' + $StampPart + ')\z'
# Report data the tool writes, opened only for its SHA-256 in manifest.csv; any other data-like name is not opened.
# Exact forms anywhere: the run's MainSummary_<time>.html (or its next free name) and the tool's temporary files.
$ToolDataPattern = '^(MainSummary_' + $TimePart + $NextNamePart + '\.html|\.write-probe-[0-9a-f-]+\.tmp|\.rda-[0-9a-f]{32}\.partial|rda-write-[0-9a-f]{32}\.tmp)\z'
# The tenant key this version writes is exact; a tenant id or domain of an older version keeps the case it was typed in.
$TenantPart = '([0-9a-f]{12}|(?i:' + $GuidPart + '|[a-z0-9-]+(\.[a-z0-9-]+)+))'
$AsidePart = '(\.earlier-version' + $NextNamePart + ')?'
$ResumePattern = '^(' + (@(
        '\.resume-state-' + $TenantPart + '(-stream-[0-9]+|-stream-summary-(' + $GuidPart + ')?)?\.json(\.tmp|\.unreadable-([0-9]{8}-[0-9]{6}' + $NextNamePart + '|[0-9]{17}))?' + $AsidePart
        # Another run's per-stream state file, which a run that continues moves aside
        # (Move-OtherRunStreamStateFiles: <name>.other-run-<UTC yyyyMMdd-HHmmss>, or its next free name).
        '\.resume-state-' + $TenantPart + '(-stream-[0-9]+|-stream-summary-(' + $GuidPart + ')?)\.json\.other-run-[0-9]{8}-[0-9]{6}' + $NextNamePart
        '\.run-lock-' + $TenantPart + '\.json(\.[0-9a-f]{8}\.tmp)?' + $AsidePart
        '\.rda-stream-([0-9a-f]{8}-)?[0-9]+-summary\.json'
    ) -join '|') + ')\z'
# The consolidated zip, also under the name it has while it is built (Run-AllSubscriptions.ps1 rda-build-<guid>.partial).
# Exact: AllSubscriptions_ResourcesReport_<time>.zip, or the next free name -2 to -100 (Move-RunOutputFile).
$SummaryZipPattern = '^(AllSubscriptions_ResourcesReport_' + $TimePart + $NextNamePart + '\.zip|rda-build-[0-9a-f]{32}\.partial)\z'
# The folder a run stages its RunSummary.log in: .rda-bundle-<run key, 8 hex>-<4 hex> (Run-AllSubscriptions.ps1), or
# .rda-bundle-<8 hex> of an older version.
$BundleFolderPattern = '^\.rda-bundle-[0-9a-f]{8}(-[0-9a-f]{4})?\z'
# The folder that keeps metric answers while they are collected (Functions/MetricsProgress.Functions.ps1).
$MetricsProgressPattern = '^\.metrics-progress-[0-9a-f]{12}-' + $GuidPart + '\z'
$MetricsProgressAction = 'folder not listed (metric answers kept for a run that goes on: hashes and numbers, no names)'
# Names like those of the tool's own logs, resume files and report folders, in any version's form: used only to count
# what was left out, never to open a file.
$LogLikePattern = '^(RunAllSubscriptions_(transcript|failures|diagnostics)_[0-9]{4}-|(DebugLog|ErrorLog|Diagnostics|Transcript_Log)_.*[0-9]{12}|\.(resume-state|run-lock)-)'
$ReportFolderLikePattern = '[0-9]{12}([0-9]{2})?([0-9]{3}[0-9a-f]{0,4})?\z'
$MaxDepth = 3
$MaxSummaryBytes = 50MB
$ShowHashAbove = 200MB

function Stop-RdaSupportBundle
{
    param([string]$Message)
    Write-Host ("ERROR: {0}" -f $Message) -ForegroundColor Red
    exit 1
}

function Test-RdaLink
{
    param([System.IO.FileSystemInfo]$Info)
    # A link whose target is gone still has a LinkTarget; a path that does not exist has Attributes -1 (every bit set).
    try { if ($null -ne $Info.LinkTarget) { return $true } } catch { return $true }
    if (-not $Info.Exists) { return $false }
    return (($Info.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

# A name made safe as one zip path part on every system (no separator, no drive mark, never '.' or '..').
function ConvertTo-RdaEntryPart
{
    param([string]$Name)
    $Safe = [regex]::Replace($Name, '[\\/:*?"<>|\x00-\x1f]', '_')
    # Windows drops a last '.' or space of a name when it unzips, so two names could become one.
    $Safe = [regex]::Replace($Safe, '[. ]\z', '_')
    if ($Safe -eq '.' -or $Safe -eq '..' -or [string]::IsNullOrWhiteSpace($Safe)) { $Safe = '_' }
    return $Safe
}

# Reads a stream once: returns its SHA-256 and the bytes read, and copies it to $Destination when given.
function Copy-RdaSourceStream
{
    # The whole source is hashed and counted; only its first $Limit bytes are written when $Limit is 0 or more.
    param([System.IO.Stream]$Source, [System.IO.Stream]$Destination, [long]$Limit = -1)
    $Hasher = [System.Security.Cryptography.SHA256]::Create()
    try
    {
        $Buffer = [byte[]]::new(1MB)
        [long]$Total = 0
        while (($Read = $Source.Read($Buffer, 0, $Buffer.Length)) -gt 0)
        {
            $null = $Hasher.TransformBlock($Buffer, 0, $Read, $null, 0)
            if ($null -ne $Destination)
            {
                $Write = if ($Limit -lt 0) { $Read } else { [int][math]::Max(0, [math]::Min([long]$Read, $Limit - $Total)) }
                if ($Write -gt 0) { $Destination.Write($Buffer, 0, $Write) }
            }
            $Total += $Read
        }
        $null = $Hasher.TransformFinalBlock($Buffer, 0, 0)
        return [pscustomobject]@{ Sha256 = [System.Convert]::ToHexString($Hasher.Hash).ToLowerInvariant(); Bytes = $Total }
    }
    finally { $Hasher.Dispose() }
}

# Where the first command typed at a PowerShell prompt starts in a file, as a byte offset, or -1. A wrapper transcript
# goes on recording the session after a Ctrl+C, so from a prompt line on it holds the user's
# own typing and its output, not the run. The text is read as Latin-1, one character per byte, so the offset is in
# bytes; a line starts after \r or \n, as StreamReader.ReadLine splits lines.
# shortcut: a custom prompt of a form not in the list below ("work $ ") or a UTF-16 file is not seen; the whole file is
# then checked and copied as any other log. A transcript does not name its prompt, so only more forms can help here.
function Get-RdaPromptOffset
{
    param([System.IO.Stream]$Stream)
    $Latin1 = [System.Text.Encoding]::Latin1
    $PromptPattern = '(?<=[\r\n])(?:' + (@(
            # PowerShell's own prompt, alone or after a color code, [DBG]:, [host]: or (environment). The folder may
            # hold '>' on Linux and macOS, so the line only has to end its prompt with '> ' somewhere.
            '(?:\x1b\[[0-9;?]*[A-Za-z]|\[[^\]\r\n]{0,200}\]:? ?|\([^()\r\n]{0,200}\) ?)*PS [^\r\n]*> '
            # A folder and '> ' (cmd.exe, short prompts); '-> ' and '=> ' are arrows in a text.
            '(?:[A-Za-z]:\\|~|/)[^\r\n]{0,300}?(?<![-=])> '
            # user@host:folder$ (bash, zsh and themes that copy them).
            '[\w.-]{1,64}@[\w.-]{1,255}[: ][^\r\n]{0,300}?[$#%>] '
            # The prompt signs of themes (Starship, Oh My Posh, Oh My Zsh), as their UTF-8 bytes: U+276F, U+279C, the
            # Powerline arrows U+E0B0 to U+E0B7, and U+03BB as a word of its own. The tool writes none of them.
            '[^\r\n]{0,300}?(?:\xE2\x9D\xAF|\xE2\x9E\x9C|\xEE\x82[\xB0-\xB7]|(?<![^\s])\xCE\xBB(?=\s))'
        ) -join '|') + ')'
    $Buffer = [byte[]]::new(1MB)
    [long]$Base = 0
    $Carry = ''
    $AtLineStart = $true
    while (($Read = $Stream.Read($Buffer, 0, $Buffer.Length)) -gt 0)
    {
        # One character in front, a line break or not, so the first line is a line start only when it is one.
        $Lead = if ($AtLineStart) { "`n" } else { 'x' }
        $Text = $Lead + $Carry + $Latin1.GetString($Buffer, 0, $Read)
        $M = [regex]::Match($Text, $PromptPattern)
        if ($M.Success) { return ($Base - $Carry.Length + $M.Index - 1) }
        $Base += $Read
        # The text after the last line break is read again with the next block, so a prompt cut by a block end is
        # still seen. The lead counts as a break only when it is one. A line longer than 4096 characters is dropped:
        # no prompt is that long.
        $Last = $Text.LastIndexOfAny([char[]]@("`r", "`n"))
        $AtLineStart = $Last -ge 0
        $Carry = $Text.Substring([math]::Max($Last + 1, 1))
        if ($Carry.Length -gt 4096) { $Carry = ''; $AtLineStart = $false }
    }
    return -1
}

# A text as it is, and as it reads after the escapes of JSON, HTML and a URL are undone, in this order.
function Get-RdaPlainForm
{
    param([string]$Text)
    $Text
    if ($Text.IndexOfAny([char[]]@('\', '&', '%')) -lt 0) { return }
    $Json = [regex]::Replace($Text, '\\(?:u([0-9A-Fa-f]{4})|(["\\/]))', { param($M) if ($M.Groups[1].Success) { [string][char][System.Convert]::ToInt32($M.Groups[1].Value, 16) } else { $M.Groups[2].Value } })
    $Html = [System.Net.WebUtility]::HtmlDecode($Json)
    $Json
    $Html
    [uri]::UnescapeDataString($Html)
    [uri]::UnescapeDataString($Text)
}

# Copies $From to a new memory stream with the user and password of each web address (http://user:password@proxy)
# replaced by ***, and returns { Stream; Count; Passwords }: how many addresses were changed, and what the caller
# looks for in the rest of the text: each replaced password of 4 or more characters (a shorter one stands in any
# text), a token given as the user, and user:password in base64, as an HTTP header holds it. The text is read as
# Latin-1, one character per byte, so every other byte stays as it is. In an address the sign-in ends at the last @
# before a space, a quote, <, >, /, ? or #; an @ later in the path is no sign-in.
# https://datatracker.ietf.org/doc/html/rfc3986#section-3.2.1
function Hide-RdaUrlSignIn
{
    param([System.IO.Stream]$From)
    $Latin1 = [System.Text.Encoding]::Latin1
    $Pattern = [regex]::new('(?<=://)(?!\*{3}@)[^\x00-\x20/?#''"<>]+(?=@)', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $To = [System.IO.MemoryStream]::new()
    $Passwords = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $Count = 0
    $Buffer = [byte[]]::new(1MB)
    $Carry = [System.Text.StringBuilder]::new()
    do
    {
        $Read = $From.Read($Buffer, 0, $Buffer.Length)
        $Text = $Latin1.GetString($Buffer, 0, $Read)
        # Only whole words are worked on: a block can end inside an address, so what stands after its last space or
        # line break waits for the next block.
        if ($Read -gt 0)
        {
            $Last = $Text.LastIndexOfAny([char[]]@("`n", "`r", ' ', "`t"))
            if ($Last -lt 0) { $null = $Carry.Append($Text); continue }
            $Part = $Carry.ToString() + $Text.Substring(0, $Last + 1)
            $null = $Carry.Clear().Append($Text, $Last + 1, $Text.Length - $Last - 1)
        }
        else { $Part = $Carry.ToString() }
        $Found = $Pattern.Matches($Part)
        foreach ($M in $Found)
        {
            $Count++
            $SignIn = [System.Text.Encoding]::UTF8.GetString($Latin1.GetBytes($M.Value))
            $Colon = $SignIn.IndexOf([char]':')
            $Shortest = if ($Colon -lt 0) { 8 } else { 4 }
            foreach ($Form in (Get-RdaPlainForm $SignIn.Substring($Colon + 1))) { if ($Form.Length -ge $Shortest) { $null = $Passwords.Add($Form) } }
            if ($Colon -ge 20) { $null = $Passwords.Add($SignIn.Substring(0, $Colon)) }
            if ($Colon -ge 0) { $null = $Passwords.Add([System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([uri]::UnescapeDataString($SignIn))).TrimEnd('=')) }
        }
        if ($Found.Count -gt 0) { $Part = $Pattern.Replace($Part, '***') }
        $Bytes = $Latin1.GetBytes($Part)
        $To.Write($Bytes, 0, $Bytes.Length)
    } while ($Read -gt 0)
    $To.Position = 0
    return [pscustomobject]@{ Stream = $To; Count = $Count; Passwords = [string[]]@($Passwords) }
}

# The number of the first line of a stream's text that looks like a token or key ($TokenTextPattern) or holds one of
# $Also in any letter case or escape, or 0 (none); $Why gets the reason. $Original is the same text before an address
# was changed in it: a token or key found there counts too, since a *** can cut one in two.
function Test-RdaTokenText
{
    param([System.IO.Stream]$Stream, [string[]]$Also = @(), [System.IO.Stream]$Original, [ref]$Why)
    if ($null -ne $Why) { $Why.Value = 'its text looks like a token or key' }
    if ($null -ne $Original)
    {
        $Reader = [System.IO.StreamReader]::new($Original, [System.Text.Encoding]::UTF8, $true, 65536, $true)
        try
        {
            [long]$Number = 0
            while ($null -ne ($Line = $Reader.ReadLine())) { $Number++; if ([regex]::IsMatch($Line, $OtherTokenPattern, $IgnoreCase)) { return $Number } }
        }
        finally { $Reader.Dispose() }
    }
    $Reader = [System.IO.StreamReader]::new($Stream, [System.Text.Encoding]::UTF8, $true, 65536, $true)
    try
    {
        [long]$Number = 0
        $CutBefore = $false
        while ($null -ne ($Line = $Reader.ReadLine()))
        {
            $Number++
            if ([regex]::IsMatch($Line, $TokenTextPattern, $IgnoreCase) -or ($CutBefore -and [regex]::IsMatch($Line, '^\s*[^\s@]*(?<!://\*{3})@')))
            {
                if ($null -ne $Why -and -not [regex]::IsMatch($Line, $OtherTokenPattern, $IgnoreCase)) { $Why.Value = 'a web address in it holds a user or password that could not be replaced whole' }
                return $Number
            }
            $CutBefore = [regex]::IsMatch($Line, $CutSignInPattern, $IgnoreCase)
            if ($Also.Count -eq 0) { continue }
            foreach ($Form in (Get-RdaPlainForm $Line))
            {
                foreach ($Known in $Also) { if ($Form.Contains($Known, [System.StringComparison]::OrdinalIgnoreCase)) { return $Number } }
            }
        }
        return 0L
    }
    finally { $Reader.Dispose() }
}

# Why an entry of the written zip may not be there, or $null: the last check before the zip is kept.
function Get-RdaBundleEntryProblem
{
    param([System.IO.Compression.ZipArchiveEntry]$Entry)
    $Full = $Entry.FullName
    $Leaf = $Entry.Name -replace '~\d+(?=\.[^.]*\z|\z)', ''
    if ($Full -ceq 'README.txt' -or $Full -ceq 'manifest.csv') { return $null }
    $IsLog = ($Full -match '^logs/[^/]+\z') -and ($Leaf -match $RootLogPattern)
    $Folder = if ($Full -match '^logs/(?<Folder>[^/]+)/[^/]+\z') { $Matches['Folder'] } else { $null }
    if ($null -ne $Folder -and (Test-RdaReportLog -Folder $Folder -Name $Leaf)) { $IsLog = $true }
    $IsResume = ($Full -match '^resume/[^/]+\z') -and ($Leaf -cmatch $ResumePattern)
    $Source = if ($Leaf -like '*.RunSummary.log') { $Leaf.Substring(0, $Leaf.Length - '.RunSummary.log'.Length) } else { '' }
    $IsSummary = ($Full -match '^run-summary/[^/]+\z') -and ($Source -cmatch $SummaryZipPattern -or $Source -cmatch $BundleFolderPattern)
    if (-not ($IsLog -or $IsResume -or $IsSummary)) { return ("an entry this script may not copy: {0}" -f $Full) }
    # A resume or lock name of the exact shape the tool writes is taken whatever its tenant part spells.
    if (($IsLog -and (Test-RdaSignInName $Leaf -ReportNamed:($null -ne $Folder -or [regex]::IsMatch($Leaf, $FolderLogPattern, $IgnoreCase)))) -or (($IsLog -or $IsResume) -and [regex]::IsMatch($Leaf, $DataPattern, $IgnoreCase)))
    {
        return ("an entry whose name says it can hold a sign-in or report data: {0}" -f $Full)
    }
    $From = $Entry.Open()
    try { if (Test-RdaTokenText $From) { return ("text that looks like a token or key in: {0}" -f $Full) } } finally { $From.Dispose() }
    return $null
}

# Whether a file in a report folder is report data the tool writes there (ResourceInventory.ps1): Full_, Inventory_,
# Metrics_ (and its batch files Metrics_<report name>_<stamp>__<n>.json, Extension/Metrics.ps1), Consumption_ and ObfuscationDictionary_<report name>_<stamp>, and the
# report's own <report name>_<stamp>.zip and .html, with the folder's own report name and stamp.
function Test-RdaReportData
{
    param([string]$Folder, [string]$Name)
    $F = [regex]::Match($Folder, $ReportFolderPattern)
    if (-not $F.Success) { return $false }
    $Base = [regex]::Escape($F.Groups['Name'].Value + '_' + $F.Groups['Stamp'].Value)
    return [regex]::IsMatch($Name, ('^((Full|Inventory|ObfuscationDictionary)_' + $Base + '\.json|Metrics_' + $Base + '(__[0-9]+)?\.json|Consumption_' + $Base + '\.csv|' + $Base + '\.(zip|html))\z'))
}

# Whether a file is HTML a run stopped while zipping staged in its .rda-bundle-<key>-<4 hex> folder
# (AllSubHtmlSummary.Functions.ps1 Copy-RdaBundleSummary): MainSummary.html, and each report's HTML in a folder
# named as the report folder with ResourcesReport turned to HTML.
function Test-RdaStagedHtml
{
    param([string]$Rel)
    $P = $Rel.Split('/')
    if ($P.Count -lt 2 -or $P[0] -cnotmatch $BundleFolderPattern) { return $false }
    if ($P.Count -eq 2) { return ($P[1] -ceq 'MainSummary.html') }
    if ($P.Count -ne 3) { return $false }
    $Folder = if ($P[1] -cmatch ('^HTML(' + $StampPart + ')\z')) { 'ResourcesReport' + $Matches[1] } else { $P[1] }
    return (Test-RdaReportData -Folder $Folder -Name $P[2]) -and $P[2].EndsWith('.html')
}

# Whether a log in a report folder is one the tool writes there: <kind>_<report name>_<stamp> with the folder's
# own report name and stamp (the folder is <report name><stamp>).
function Test-RdaReportLog
{
    param([string]$Folder, [string]$Name)
    $L = [regex]::Match($Name, $FolderLogPattern, $IgnoreCase)
    $F = [regex]::Match($Folder, $ReportFolderPattern)
    return ($L.Success -and $F.Success -and $L.Groups['Name'].Value -ceq $F.Groups['Name'].Value -and $L.Groups['Stamp'].Value -ceq $F.Groups['Stamp'].Value)
}

# Whether a name says it can hold a sign-in, a token or a key. -ReportNamed: a report folder at the top, or a log
# the tool writes in one or a direct run writes at the top, whose report name part may be a company's name
# ($StrongSecretPattern).
function Test-RdaSignInName
{
    param([string]$Name, [switch]$ReportNamed)
    $Pattern = if ($ReportNamed) { $StrongSecretPattern } else { $SecretPattern }
    return [regex]::IsMatch($Name, $Pattern, $IgnoreCase)
}

function Open-RdaSourceFile
{
    param([string]$Path)
    return [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
}

# The path an open file really has, read from its handle (Linux /proc/self/fd), or $null where that is not known.
# Only on Linux: on Windows '/proc/self/fd' would name a folder on the current drive that anyone may make.
function Get-RdaHandlePath
{
    param([System.IO.FileStream]$Stream)
    $FdFolder = '/proc/self/fd'
    if (-not $IsLinux -or -not [System.IO.Directory]::Exists($FdFolder)) { return $null }
    $Target = [System.IO.File]::ResolveLinkTarget([System.IO.Path]::Combine($FdFolder, [string]$Stream.SafeFileHandle.DangerousGetHandle()), $false)
    if ($null -eq $Target) { return $null }
    return $Target.FullName
}

# The physical path of a file opened by $Path: read from its handle where that can be done, else $Path with a link
# at any level (the file or a parent folder) followed, read after the open.
# shortcut: on Windows and macOS a link put in and taken out again between the open and that read is not seen.
# Read the handle's path there (GetFinalPathNameByHandle, F_GETPATH) if that matters; it needs native calls that
# cannot be tested on Linux.
function Get-RdaOpenedPath
{
    param([System.IO.FileStream]$Stream, [string]$Path)
    $Real = Get-RdaHandlePath $Stream
    if ([string]::IsNullOrEmpty($Real)) { return (Resolve-RdaRealPath $Path) }
    return $Real
}

# Whether a file opened by $OpenedBy is still the file the walk found at $Expected (its physical path), not something
# a link put there since, also a link in the inventory folder's own path.
function Test-RdaSameFile
{
    param([System.IO.FileStream]$Stream, [string]$OpenedBy, [string]$Expected)
    return ((Get-RdaOpenedPath $Stream $OpenedBy) -ceq $Expected)
}

# Makes the bundle file under its .partial name and returns its stream and the path it really has. Every later step
# uses that path, never the -OutputPath text again, so a link changed meanwhile cannot move the zip; a path that
# leads into the inventory folder by then is refused, and the file just made is deleted.
function Open-RdaBundleFile
{
    param([string]$Path, [string[]]$Bases)
    $Stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $Real = $null
    try
    {
        $Real = Get-RdaOpenedPath $Stream $Path
        if (Test-RdaInside $Real $Bases) { throw '-OutputPath was made a link into the inventory folder while the bundle was written; nothing was left there' }
        return [pscustomobject]@{ Stream = $Stream; Path = $Real }
    }
    catch
    {
        $Stream.Dispose()
        # Only the file just made: by the path it really has, or, when that could not be read, the path it was made by.
        try { [System.IO.File]::Delete($(if ($null -ne $Real) { $Real } else { $Path })) } catch { $null = $_ }
        throw
    }
}

# The physical path: a link at any level (the folder itself or a parent) is followed; parts that do not exist yet
# are kept as written. Used only to tell whether -OutputPath lands in the inventory folder.
function Resolve-RdaRealPath
{
    param([string]$Path)
    # Only this system's separators: on Linux and macOS a '\' is part of a name.
    $Seps = [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $Full = [System.IO.Path]::GetFullPath($Path)
    $Current = [System.IO.Path]::GetPathRoot($Full)
    # The parts still to walk, the next one on top. A link's target is put in front of the rest as written, so a '..'
    # in it goes up from the folder the walk has really reached, as the system does, not from the text before it.
    $Left = [System.Collections.Generic.Stack[string]]::new()
    $Parts = $Full.Substring($Current.Length).Split($Seps, [System.StringSplitOptions]::RemoveEmptyEntries)
    for ($I = $Parts.Count - 1; $I -ge 0; $I--) { $Left.Push($Parts[$I]) }
    $Hops = 0
    while ($Left.Count -gt 0)
    {
        $Part = $Left.Pop()
        if ($Part -eq '.') { continue }
        # $Current holds no link, so its parent as text is its real parent.
        if ($Part -eq '..') { $Up = [System.IO.Path]::GetDirectoryName($Current); if ($null -ne $Up) { $Current = $Up }; continue }
        $Next = [System.IO.Path]::Combine($Current, $Part)
        $Target = [System.IO.DirectoryInfo]::new($Next).LinkTarget
        if ($null -eq $Target) { $Current = $Next; continue }
        $Hops++
        if ($Hops -gt 40) { throw ("too many links in {0}" -f $Path) }
        # A rooted target starts again from its root; a relative one from the folder the link is in. On Windows a
        # root-relative target (\x) is resolved on the link's own drive, as the system does.
        # shortcut: that Windows branch is not tested on Linux or macOS (the test for it runs only on Windows).
        $Skip = 0
        if ([System.IO.Path]::IsPathRooted($Target))
        {
            $TargetRoot = [System.IO.Path]::GetPathRoot($Target)
            $Current = if ([System.IO.Path]::IsPathFullyQualified($Target)) { $TargetRoot } else { [System.IO.Path]::GetPathRoot($Current) }
            $Skip = $TargetRoot.Length
        }
        $TargetParts = $Target.Substring($Skip).Split($Seps, [System.StringSplitOptions]::RemoveEmptyEntries)
        for ($I = $TargetParts.Count - 1; $I -ge 0; $I--) { $Left.Push($TargetParts[$I]) }
    }
    return [System.IO.Path]::TrimEndingDirectorySeparator($Current)
}

# Whether $Path is one of the $Bases or inside one, case aside (a refusal on a case-sensitive file system is safe).
function Test-RdaInside
{
    param([string]$Path, [string[]]$Bases)
    foreach ($Base in $Bases)
    {
        # A file-system root (/ or C:\) already ends with its separator.
        $Prefix = if ($Base.EndsWith([string][System.IO.Path]::DirectorySeparatorChar)) { $Base } else { $Base + [System.IO.Path]::DirectorySeparatorChar }
        if ($Path.Equals($Base, [System.StringComparison]::OrdinalIgnoreCase) -or $Path.StartsWith($Prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

$Resolve = { param([string]$P) $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($P) }
if ([string]::IsNullOrWhiteSpace($InventoryRoot))
{
    $InventoryRoot = if ($PSVersionTable.Platform -eq 'Unix') { "$HOME/InventoryReports" } else { 'C:\InventoryReports' }
}
$Root = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath((& $Resolve $InventoryRoot)))
if (-not [System.IO.Directory]::Exists($Root)) { Stop-RdaSupportBundle ("inventory folder not found: {0}" -f $Root) }
# find(1) output cannot carry a carriage return back, so named pipes could not be told apart below such a folder.
if ($Root -match '[\x00-\x1f\x7f]') { Stop-RdaSupportBundle ("the inventory folder's path holds a control character; give a path without one: {0}" -f ($Root -replace '[\x00-\x1f\x7f]', '?')) }
# The inventory folder itself may be a link (for example to a mounted share); links inside it are not followed.
$RootInfo = [System.IO.DirectoryInfo]::new($Root)
$Out = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath((& $Resolve $OutputPath)))
try { $RootReal = Resolve-RdaRealPath $Root; $OutReal = Resolve-RdaRealPath $Out }
catch { Stop-RdaSupportBundle ("the folders could not be resolved: {0}" -f $_.Exception.Message) }
# Written and physical form both: a link in -OutputPath or in any parent of either path can lead into the inventory folder.
# shortcut: paths are compared as text after links are resolved; another name for the same folder that is no link
# (a Windows 8.3 short name, an admin share, subst, a bind mount) is not caught. Compare file ids if that matters.
if ((Test-RdaInside $Out @($Root, $RootReal)) -or (Test-RdaInside $OutReal @($Root, $RootReal))) { Stop-RdaSupportBundle ("-OutputPath may not be the inventory folder or a folder inside it, also not through a link: {0}" -f $Out) }
if ([System.IO.File]::Exists($Out)) { Stop-RdaSupportBundle ("-OutputPath is a file, not a folder: {0}" -f $Out) }
$SinceUtc = if ($PSBoundParameters.ContainsKey('SinceTime')) { $SinceTime.ToUniversalTime() } else { $null }

# Walk the inventory folder, links not followed, folders that can hold a sign-in not entered.
Write-Host ("Reading {0} ..." -f $Root)
# A named pipe blocks an open until a writer comes, and sockets and devices are no log either. .NET and
# PowerShell report them as plain files on Linux and macOS, so find(1) names them first; they are never opened.
$Special = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
if ($PSVersionTable.Platform -eq 'Unix')
{
    $Find = Get-Command -Name 'find' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $Find) { Stop-RdaSupportBundle 'find(1) was not found; it is needed to tell named pipes apart, which would make this script wait. Install findutils and run again.' }
    # LC_ALL=C: its error texts are then the English ones read below, on any host language.
    $OldLang = $env:LC_ALL
    # Its output is read as UTF-8, the way .NET reads file names, whatever charset the host sets: else a name with
    # a non-ASCII letter comes back as other text and its named pipe would not be told apart.
    $OldEncoding = [Console]::OutputEncoding
    try
    {
        $env:LC_ALL = 'C'
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $Listed = @(& $Find.Source -H $Root -mindepth 1 -maxdepth ($MaxDepth + 1) '(' -type p -o -type s -o -type c -o -type b ')' -print0 2>&1)
        $FindCode = $LASTEXITCODE
    }
    finally { $env:LC_ALL = $OldLang; [Console]::OutputEncoding = $OldEncoding }
    $FindErrors = @($Listed | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ })
    # A folder find cannot read cannot be read here either (it is listed as could not be read), and a file or folder
    # a live run removes while find runs is gone from the walk below too; any other find error stops.
    $FindGone = 'Permission denied|No such file or directory'
    if ($FindCode -ne 0 -and (@($FindErrors | Where-Object { $_ -notmatch $FindGone }).Count -gt 0 -or $FindErrors.Count -eq 0))
    {
        $First = @($FindErrors | Where-Object { $_ -notmatch $FindGone }) + @('') | Select-Object -First 1
        Stop-RdaSupportBundle ("find(1) could not list the folder's file types (exit {0}: {1}), so named pipes cannot be told apart." -f $FindCode, $First)
    }
    $Text = [string]::Join("`n", @($Listed | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }))
    foreach ($P in ($Text -split "`0")) { if ($P.Length -gt 0) { $null = $Special.Add($P) } }
}
$Found = [System.Collections.Generic.List[object]]::new()
$Pending = [System.Collections.Generic.Stack[object]]::new()
$Pending.Push([pscustomobject]@{ Dir = $RootInfo; Rel = ''; Depth = 0 })
while ($Pending.Count -gt 0)
{
    $Current = $Pending.Pop()
    # A folder found earlier in the walk is listed only while it is still the folder that was found, not a link put
    # in its place (or in a parent's) since.
    # shortcut: a swap in the instant between this check and the listing is not seen; files listed then are still
    # each checked against the path they were opened by, so only their names, sizes and times can enter the manifest.
    # The inventory folder itself too: find(1) ran since it was first resolved. A link that loops counts as replaced.
    try { $Still = (Resolve-RdaRealPath $Current.Dir.FullName) -ceq [System.IO.Path]::Combine($RootReal, $Current.Rel.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)) }
    catch { $Still = $false }
    if (-not $Still)
    {
        if (-not $Current.Rel) { Stop-RdaSupportBundle ("the inventory folder was changed to lead elsewhere while it was read; nothing was written. Run again: {0}" -f $Root) }
        $Found.Add([pscustomobject]@{ Rel = $Current.Rel + '/'; Info = $null; Depth = $Current.Depth - 1; Action = 'folder not read (it was replaced after the folder was read)' })
        continue
    }
    try { $Children = @($Current.Dir.EnumerateFileSystemInfos() | Sort-Object -Property Name) }
    catch { $Found.Add([pscustomobject]@{ Rel = $(if ($Current.Rel) { $Current.Rel + '/' } else { './' }); Info = $null; Depth = $Current.Depth; Action = 'folder could not be read' }); continue }
    foreach ($Child in $Children)
    {
        $Rel = if ($Current.Rel) { $Current.Rel + '/' + $Child.Name } else { $Child.Name }
        $IsDir = $Child -is [System.IO.DirectoryInfo]
        if (Test-RdaLink $Child) { $Found.Add([pscustomobject]@{ Rel = $Rel; Info = $null; Depth = $Current.Depth; Action = 'link, not followed' }); continue }
        if ($IsDir)
        {
            if (Test-RdaSignInName $Child.Name -ReportNamed:($Current.Depth -eq 0 -and [regex]::IsMatch($Child.Name, $ReportFolderPattern))) { $Found.Add([pscustomobject]@{ Rel = $Rel + '/'; Info = $null; Depth = $Current.Depth; Action = 'folder not read (may hold a sign-in)' }) }
            elseif ($Current.Depth -eq 0 -and $Child.Name -cmatch $MetricsProgressPattern) { $Found.Add([pscustomobject]@{ Rel = $Rel + '/'; Info = $null; Depth = $Current.Depth; Action = $MetricsProgressAction }) }
            elseif ($Current.Depth + 1 -gt $MaxDepth) { $Found.Add([pscustomobject]@{ Rel = $Rel + '/'; Info = $null; Depth = $Current.Depth; Action = 'folder not listed (too deep)' }) }
            else { $Pending.Push([pscustomobject]@{ Dir = $Child; Rel = $Rel; Depth = $Current.Depth + 1 }) }
            continue
        }
        if ($Special.Contains($Child.FullName)) { $Found.Add([pscustomobject]@{ Rel = $Rel; Info = $null; Depth = $Current.Depth; Action = 'not a regular file, not read' }); continue }
        if ($null -ne $SinceUtc -and $Child.LastWriteTimeUtc -lt $SinceUtc) { continue }
        $Found.Add([pscustomobject]@{ Rel = $Rel; Info = $Child; Depth = $Current.Depth; Action = $null; Parent = $Current.Dir.Name })
    }
}
if (@($Found | Where-Object { $null -ne $_.Info }).Count -eq 0)
{
    Stop-RdaSupportBundle ("no files to collect in {0}{1}" -f $Root, $(if ($null -ne $SinceUtc) { ' written at or after -SinceTime' } else { '' }))
}
# Checked again just before anything is written: -OutputPath or a parent may have been made a link since.
try { $OutReal = Resolve-RdaRealPath $Out } catch { Stop-RdaSupportBundle ("the output folder could not be resolved: {0}" -f $_.Exception.Message) }
if (Test-RdaInside $OutReal @($Root, $RootReal)) { Stop-RdaSupportBundle ("-OutputPath leads into the inventory folder since it was first checked: {0}" -f $Out) }
$null = [System.IO.Directory]::CreateDirectory($Out)

# What happens to each file: copy (to which zip folder), list with hash, or list without opening it.
foreach ($Item in $Found)
{
    if ($null -eq $Item.Info) { continue }
    $Name = $Item.Info.Name
    $Item | Add-Member -NotePropertyName Target -NotePropertyValue $null
    # No path the tool writes holds a control character (and find(1) output cannot carry a carriage return back,
    # in a file's name or in a folder's).
    if ($Item.Rel -match '[\x00-\x1f\x7f]') { $Item.Action = 'listed, not opened (not a name the tool writes)' }
    # A resume or lock file of the exact shape the tool writes is taken whatever its tenant part spells.
    elseif ($Item.Depth -eq 0 -and $Name -cmatch $ResumePattern) { $Item.Target = 'resume/' + (ConvertTo-RdaEntryPart $Name) }
    elseif (Test-RdaSignInName $Name -ReportNamed:(($Item.Depth -eq 0 -and [regex]::IsMatch($Name, $FolderLogPattern, $IgnoreCase)) -or ($Item.Depth -eq 1 -and (Test-RdaReportLog -Folder $Item.Parent -Name $Name)))) { $Item.Action = 'not read (may hold a sign-in)' }
    elseif ($Item.Depth -eq 0 -and $Name -cmatch $SummaryZipPattern)
    {
        $Item.Action = 'listed, not copied'
        $Item.Target = 'run-summary/' + (ConvertTo-RdaEntryPart $Name) + '.RunSummary.log'
    }
    elseif ($Item.Depth -eq 0 -and $Name -match $RootLogPattern) { $Item.Target = 'logs/' + (ConvertTo-RdaEntryPart $Name) }
    elseif ($Item.Depth -eq 1 -and $Item.Parent -cmatch $BundleFolderPattern -and $Name -ceq 'RunSummary.log') { $Item.Target = 'run-summary/' + (ConvertTo-RdaEntryPart $Item.Parent) + '.RunSummary.log' }
    elseif ($Item.Depth -eq 1 -and (Test-RdaReportLog -Folder $Item.Parent -Name $Name)) { $Item.Target = 'logs/' + (ConvertTo-RdaEntryPart $Item.Parent) + '/' + (ConvertTo-RdaEntryPart $Name) }
    # Only names the tool writes are opened for their SHA-256; any other file is listed by name, size and time.
    elseif ($Name -match $RootLogPattern -or $Name -match $FolderLogPattern -or $Name -ceq 'RunSummary.log' -or $Name -cmatch $ToolDataPattern -or ($Item.Depth -eq 1 -and (Test-RdaReportData -Folder $Item.Parent -Name $Name)) -or (Test-RdaStagedHtml -Rel $Item.Rel)) { $Item.Action = 'listed, not copied' }
    else { $Item.Action = 'listed, not opened (not a name the tool writes)' }
}
# Logs with a name the tool writes, in a folder that is neither the inventory folder nor their report folder (a
# direct run's -OutputDirectory inside it, a backup): they stay where they are, and the end of the run says so.
$LogsLeftOut = @($Found | Where-Object { $null -ne $_.Info -and $_.Depth -gt 0 -and $null -eq $_.Target -and $_.Info.Name -match $RootLogPattern -and -not (Test-RdaSignInName $_.Info.Name -ReportNamed) }).Count
# Other files named like a log or a resume file, and folders named like a report folder, that were not opened: a
# strong word in the name (a report name with "secret" in it) or a form of another version.
$NotTaken = @($Found | Where-Object {
        if ($null -eq $_.Info) { $_.Depth -eq 0 -and $_.Action -eq 'folder not read (may hold a sign-in)' -and $_.Rel.TrimEnd('/') -match $ReportFolderLikePattern }
        else { $null -eq $_.Target -and $_.Action -match '^(not read|listed, not opened)' -and $_.Info.Name -match $LogLikePattern -and $_.Info.Name -notmatch $DataPattern -and -not ($_.Depth -gt 0 -and $_.Info.Name -match $RootLogPattern -and -not (Test-RdaSignInName $_.Info.Name -ReportNamed)) }
    }).Count
$Transcripts = @($Found | Where-Object { $null -ne $_.Info -and $_.Depth -eq 0 -and $_.Info.Name -like 'RunAllSubscriptions_transcript_*' }).Count
if ($Transcripts -gt 1 -and $null -eq $SinceUtc) { Write-Host ("  {0} runs' transcripts found; all runs are collected. To keep to one run, add -SinceTime '<its start time>'." -f $Transcripts) }

$Stamp = [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
$ZipPath = [System.IO.Path]::Combine($Out, ('RdaSupportLogs_{0}Z.zip' -f $Stamp))
$N = 1
while ([System.IO.File]::Exists($ZipPath) -or [System.IO.Directory]::Exists($ZipPath) -or [System.IO.File]::Exists($ZipPath + '.partial')) { $N++; $ZipPath = [System.IO.Path]::Combine($Out, ('RdaSupportLogs_{0}Z_{1}.zip' -f $Stamp, $N)) }
# Built under a .partial name and given its .zip name only after the last check, so a stopped bundle is never
# left under a name that looks finished.
$PartPath = $ZipPath + '.partial'

$Used = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$null = $Used.Add('README.txt'); $null = $Used.Add('manifest.csv')
# Two names that differ only in case would overwrite each other when unzipped on Windows or macOS.
$GetUniqueEntry = {
    param([string]$Entry)
    $Try = $Entry; $K = 1
    $Dot = $Entry.LastIndexOf([char]'.')
    if ($Dot -le $Entry.LastIndexOf([char]'/') + 1) { $Dot = $Entry.Length }
    while (-not $Used.Add($Try)) { $K++; $Try = '{0}~{1}{2}' -f $Entry.Substring(0, $Dot), $K, $Entry.Substring($Dot) }
    return $Try
}

$Counts = [ordered]@{ Logs = 0; Resume = 0; RunSummary = 0; Listed = 0; NotRead = 0; Failed = 0; Withheld = 0 }
$HiddenNote = ', the user and password of {0} web address(es) replaced by ***'
$SummaryUnread = 0
$SummaryNotCopied = 0
# Each withheld file by name, with the line to look at and the reason: one false hit keeps a whole log out.
$WithheldNames = [System.Collections.Generic.List[string]]::new()
$Rows = [System.Collections.Generic.List[object]]::new()
$ZipStream = $null; $Zip = $null; $Created = $false; $Done = $false
$RealPart = $PartPath; $RealZip = $ZipPath
try
{
    $Opened = Open-RdaBundleFile -Path $PartPath -Bases @($Root, $RootReal)
    $ZipStream = $Opened.Stream; $RealPart = $Opened.Path; $Created = $true
    $RealZip = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($RealPart), [System.IO.Path]::GetFileName($ZipPath))
    $Zip = [System.IO.Compression.ZipArchive]::new($ZipStream, [System.IO.Compression.ZipArchiveMode]::Create)
    foreach ($Item in $Found)
    {
        $Row = [ordered]@{ Path = $Item.Rel; Bytes = ''; LastWriteUtc = ''; Sha256 = ''; Action = $Item.Action; InBundleAs = '' }
        if ($null -eq $Item.Info)
        {
            if ($Item.Action -eq 'folder could not be read') { $Counts.Failed++ }
            elseif ($Item.Action -in 'folder not listed (too deep)', $MetricsProgressAction) { $Counts.Listed++ }
            else { $Counts.NotRead++ }
            $Rows.Add([pscustomobject]$Row)
            continue
        }
        try
        {
            $Row.Bytes = [string]$Item.Info.Length
            $Row.LastWriteUtc = $Item.Info.LastWriteTimeUtc.ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [cultureinfo]::InvariantCulture)
        }
        catch { $Row.Action = 'could not be read (gone since the folder was read)'; $Counts.Failed++; $Rows.Add([pscustomobject]$Row); continue }
        if ($Item.Action -like 'not read*') { $Counts.NotRead++; $Rows.Add([pscustomobject]$Row); continue }
        if ($Item.Action -like 'listed, not opened*') { $Counts.Listed++; $Rows.Add([pscustomobject]$Row); continue }
        if ($Item.Info.Length -gt $ShowHashAbove) { Write-Host ("  reading {0} ({1:N0} MB) for its SHA-256 ..." -f $Item.Rel, ($Item.Info.Length / 1MB)) }
        $IsSummaryFile = ($null -ne $Item.Target -and $Item.Target.StartsWith('run-summary/'))
        $Copy = ($null -ne $Item.Target -and $Item.Action -ne 'listed, not copied')
        # One open per file: it is checked to be the file the walk found, then read from that same open file (a
        # file to copy once, into memory, which is checked for token text, hashed and copied), so a link put in
        # its place meanwhile is not followed (on Windows and macOS see Get-RdaOpenedPath).
        $Source = $null
        try { $Source = Open-RdaSourceFile $Item.Info.FullName } catch { $Source = $null }
        if ($null -eq $Source)
        {
            $Row.Action = 'could not be read'
            $Counts.Failed++
            if ($IsSummaryFile) { $SummaryUnread++ }
            $Rows.Add([pscustomobject]$Row)
            continue
        }
        try
        {
            $Physical = [System.IO.Path]::Combine($RootReal, $Item.Rel.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
            # A read error here counts as could not be read, as every other read error does, and the bundle goes on.
            try
            {
                $Same = Test-RdaSameFile -Stream $Source -OpenedBy $Item.Info.FullName -Expected $Physical
                $Cut = -1
                if ($Same -and $Copy -and $Item.Target.StartsWith('logs/'))
                {
                    $Cut = Get-RdaPromptOffset $Source
                    $null = $Source.Seek(0, [System.IO.SeekOrigin]::Begin)
                }
                $Held = 0
                $Hidden = 0
                $Why = ''
                if ($Same -and $Copy)
                {
                    # The file is read once, into memory (a log only up to the first typed command when it has one): the
                    # token check, the hash and the zip entry all come from that one read, so a line a live run adds
                    # meanwhile is neither copied unchecked nor found by the last check of the zip. The sign-in of a
                    # web address is replaced first; the check reads the text that is copied, and the text before a
                    # replacement.
                    $RunPart = [System.IO.MemoryStream]::new()
                    $Whole = Copy-RdaSourceStream -Source $Source -Destination $RunPart -Limit $Cut
                    $RunPart.Position = 0
                    $Clean = Hide-RdaUrlSignIn $RunPart
                    $RunPart.Position = 0
                    $Original = if ($Clean.Count -gt 0) { $RunPart } else { $null }
                    $RunPart = $Clean.Stream; $Hidden = $Clean.Count
                    $Held = Test-RdaTokenText $RunPart -Also $Clean.Passwords -Original $Original -Why ([ref]$Why)
                    $RunPart.Position = 0
                }
            }
            catch
            {
                $Row.Action = 'could not be read'; $Counts.Failed++
                if ($IsSummaryFile) { $SummaryUnread++ }
                $Rows.Add([pscustomobject]$Row)
                continue
            }
            if (-not $Same)
            {
                $Row.Action = 'not read (it was replaced after the folder was read)'; $Counts.NotRead++
                $Rows.Add([pscustomobject]$Row)
                continue
            }
            if ($Copy)
            {
                if ($Held)
                {
                    $Row.Action = 'not copied ({0}, first in line {1})' -f $Why, $Held; $Counts.Withheld++
                    $WithheldNames.Add(('{0}, line {1}: {2}' -f $Item.Rel, $Held, $Why))
                    if ($IsSummaryFile) { $SummaryNotCopied++ }
                    $Rows.Add([pscustomobject]$Row)
                    continue
                }
                $Entry = & $GetUniqueEntry $Item.Target
                $Started = $false
                try
                {
                    $EntryStream = $Zip.CreateEntry($Entry, [System.IO.Compression.CompressionLevel]::Optimal).Open()
                    $Started = $true
                    try { $RunPart.CopyTo($EntryStream); $Read = $Whole }
                    finally { $EntryStream.Dispose() }
                    $Row.Sha256 = $Read.Sha256; $Row.Bytes = [string]$Read.Bytes
                    $Row.Action = if ($Cut -ge 0) { 'copied up to the first command typed at the prompt ({0} of {1} bytes)' -f $Cut, $Whole.Bytes } else { 'copied' }
                    if ($Hidden -gt 0) { $Row.Action += $HiddenNote -f $Hidden }
                    $Row.InBundleAs = $Entry
                    if ($Entry.StartsWith('logs/')) { $Counts.Logs++ } elseif ($Entry.StartsWith('resume/')) { $Counts.Resume++ } else { $Counts.RunSummary++ }
                }
                catch
                {
                    $Counts.Failed++
                    if ($IsSummaryFile) { $SummaryUnread++ }
                    if ($Started) { $Row.Action = 'could not be read whole (the zip entry holds only part of it)'; $Row.InBundleAs = $Entry }
                    else { $Row.Action = 'could not be read' }
                }
                $Rows.Add([pscustomobject]$Row)
                continue
            }
            try
            {
                $Read = Copy-RdaSourceStream -Source $Source -Destination $null
                $Row.Sha256 = $Read.Sha256; $Row.Bytes = [string]$Read.Bytes
            }
            catch
            {
                $Row.Action = 'could not be read'; $Counts.Failed++
                if ($null -ne $Item.Target) { $SummaryUnread++ }
            }
            # A finished run keeps RunSummary.log inside its consolidated zip: copy that one entry, nothing else of
            # the zip, read from the same open file.
            if ($null -ne $Item.Target -and $Row.Action -eq 'listed, not copied')
            {
                try
                {
                    $null = $Source.Seek(0, [System.IO.SeekOrigin]::Begin)
                    $Inner = [System.IO.Compression.ZipArchive]::new($Source, [System.IO.Compression.ZipArchiveMode]::Read, $true)
                    try
                    {
                        $SummaryEntry = @($Inner.Entries | Where-Object { $_.FullName -ceq 'RunSummary.log' }) | Select-Object -First 1
                        if ($null -ne $SummaryEntry -and $SummaryEntry.Length -gt $MaxSummaryBytes) { $Row.Action = ('listed, not copied; its RunSummary.log is over {0} MB, not copied' -f ($MaxSummaryBytes / 1MB)); $SummaryNotCopied++ }
                        elseif ($null -ne $SummaryEntry)
                        {
                            $Original = [System.IO.MemoryStream]::new()
                            $From = $SummaryEntry.Open()
                            try { $From.CopyTo($Original) } finally { $From.Dispose() }
                            $Original.Position = 0
                            $Clean = Hide-RdaUrlSignIn $Original
                            $Original.Position = 0
                            if ($Clean.Count -eq 0) { $Original = $null }
                            $RunPart = $Clean.Stream
                            $Why = ''
                            $SummaryHeld = Test-RdaTokenText $RunPart -Also $Clean.Passwords -Original $Original -Why ([ref]$Why)
                            $RunPart.Position = 0
                            if ($SummaryHeld)
                            {
                                $Row.Action = 'listed, not copied; its RunSummary.log not copied ({0}, first in line {1})' -f $Why, $SummaryHeld; $Counts.Withheld++; $SummaryNotCopied++
                                $WithheldNames.Add(('RunSummary.log in {0}, line {1}: {2}' -f $Item.Rel, $SummaryHeld, $Why))
                            }
                            else
                            {
                                $Entry = & $GetUniqueEntry $Item.Target
                                $SummaryStarted = $false
                                $SummaryCopied = $false
                                try
                                {
                                    $EntryStream = $Zip.CreateEntry($Entry, [System.IO.Compression.CompressionLevel]::Optimal).Open()
                                    $SummaryStarted = $true
                                    try { $RunPart.CopyTo($EntryStream) } finally { $EntryStream.Dispose() }
                                    $SummaryCopied = $true
                                }
                                catch
                                {
                                    $Counts.Failed++; $SummaryUnread++
                                    if ($SummaryStarted) { $Row.Action = 'listed, not copied; its RunSummary.log could not be read whole (the zip entry holds only part of it)'; $Row.InBundleAs = $Entry }
                                    else { $Row.Action = 'listed, not copied; its RunSummary.log could not be read' }
                                }
                                if ($SummaryCopied)
                                {
                                    $Row.Action = 'listed, not copied; its RunSummary.log copied'; $Row.InBundleAs = $Entry
                                    if ($Clean.Count -gt 0) { $Row.Action += $HiddenNote -f $Clean.Count }
                                    $Counts.RunSummary++
                                }
                            }
                        }
                    }
                    finally { $Inner.Dispose() }
                }
                catch { $Row.Action = 'listed, not copied; zip could not be read for RunSummary.log'; $Counts.Failed++; $SummaryUnread++ }
            }
            # One count per file: a zip that could not be read counts as could not be read, not also as listed; a zip
            # that was read counts as listed, also when its RunSummary.log entry could not be (that entry is counted apart).
            if ($Row.Action -like 'listed, not copied*' -and $Row.Action -notlike '*zip could not be read*') { $Counts.Listed++ }
        }
        finally { $Source.Dispose(); if ($null -ne $RunPart) { $RunPart.Dispose(); $RunPart = $null } }
        $Rows.Add([pscustomobject]$Row)
    }

    $Readme = @(
        'Resource Discovery for Azure - support bundle'
        ('Made (UTC):       {0}' -f [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture))
        ('Inventory folder: {0}' -f $Root)
        $(if ($null -ne $SinceUtc) { 'Files written at or after (UTC): {0}' -f $SinceUtc.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture) } else { 'Files: every run in the inventory folder' })
        ('PowerShell:       {0} on {1}' -f $PSVersionTable.PSVersion, [System.Runtime.InteropServices.RuntimeInformation]::OSDescription)
        ''
        'PRIVATE: the logs of a run without -Obfuscate or of an older version, and the resume files of'
        'every run, hold real names and ids (account, subscription ids, resource names).'
        'Send this zip over a private channel only. Do not post it in a public issue.'
        ''
        'In this zip:'
        '  logs/          wrapper transcripts, failure and diagnostics logs, DebugLog and ErrorLog files, the'
        '                 Transcript_Log and Diagnostics files of a direct run into the inventory folder itself,'
        '                 and each report folder''s (<report name><stamp>) Transcript_Log, Diagnostics, DebugLog'
        '                 and ErrorLog files that carry its stamp'
        '  resume/        resume state, run lock and stream summary files, the per-stream state files a run moved aside too'
        '  run-summary/   RunSummary.log of each finished run, and of a run stopped while zipping'
        '                 (a run stopped with Ctrl+C before that writes none)'
        ('  manifest.csv   every file in the inventory folder and up to {0} folders down, with its' -f $MaxDepth)
        '                 size, last write time (UTC), SHA-256, what was done; a deeper folder is named,'
        '                 its files are not listed (a name that starts with = + - @, a tab or a carriage'
        '                 return is shown with a leading '' so a spreadsheet keeps it as text)'
        ''
        'Not in this zip: Consumption, Inventory and Metrics files, report zips, HTML reports, the'
        'obfuscation dictionary, PrivateNames_*.csv (the real names of the tokens of a masked run),'
        'the .metrics-progress-* folders (metric answers kept for a run that goes on: hashes and numbers, no names),'
        'environment variables (this script reads none; a transcript can hold what was'
        'printed after a stop, see below), any file or folder whose name says it can hold'
        'a sign-in or a key (listed by name, a file also by size and time; never opened), and any log, resume file or RunSummary.log whose text'
        'looks like a token or key (known forms only; manifest.csv names the first such line, so a file kept out by'
        'mistake can be looked at and sent by hand). The user and password of a web address, such as a proxy, are'
        'replaced by *** in the copy (manifest.csv says so); a file where that cannot be done whole is kept out. Links were not followed; named pipes, sockets and devices found when the folder was read were not opened.'
        'A file whose name is not one the tool writes is listed by name, size and time, not opened.'
        'A wrapper transcript can go on recording the PowerShell session after a Ctrl+C, so commands typed'
        'later are in it too: a log is copied only up to the first command typed at the prompt (a line that'
        'starts with "PS <folder>> ", or with another common prompt), and manifest.csv says so. A prompt of'
        'another form is not told apart; the whole log is then checked and copied.'
        ''
        ('Copied: {0} logs, {1} resume files, {2} RunSummary.log. Listed only: {3}. Not read: {4}. Could not be read: {5}. Withheld (text looks like a token or key): {6}.' -f $Counts.Logs, $Counts.Resume, $Counts.RunSummary, $Counts.Listed, $Counts.NotRead, $Counts.Failed, $Counts.Withheld)
    ) -join "`n"
    # A name that starts with = + - @, a tab or a carriage return gets a leading ' in manifest.csv, so a spreadsheet
    # shows it as text and does not run it as a formula.
    foreach ($R in $Rows) { if ($R.Path -match '^[=+\-@\t\r]') { $R.Path = "'" + $R.Path } }
    foreach ($Pair in @(@('README.txt', $Readme), @('manifest.csv', (@($Rows | ConvertTo-Csv -NoTypeInformation) -join "`n"))))
    {
        $Writer = [System.IO.StreamWriter]::new($Zip.CreateEntry($Pair[0]).Open(), [System.Text.UTF8Encoding]::new($false))
        try { $Writer.Write($Pair[1] + "`n") } finally { $Writer.Dispose() }
    }
    $Zip.Dispose(); $Zip = $null
    $ZipStream.Dispose(); $ZipStream = $null

    # Check the written zip holds only what this script may copy, by name and by text.
    $Check = [System.IO.Compression.ZipFile]::OpenRead($RealPart)
    try
    {
        foreach ($E in $Check.Entries)
        {
            $Problem = Get-RdaBundleEntryProblem $E
            if ($null -ne $Problem) { throw ("the bundle check found {0}" -f $Problem) }
        }
    }
    finally { $Check.Dispose() }
    [System.IO.File]::Move($RealPart, $RealZip)
    $Done = $true
}
catch
{
    $Message = $_.Exception.Message
}
finally
{
    if ($null -ne $Zip) { $Zip.Dispose() }
    if ($null -ne $ZipStream) { $ZipStream.Dispose() }
    # Only a zip this run made is removed, never one another run made under the same name meanwhile.
    if ($Created -and -not $Done -and [System.IO.File]::Exists($RealPart)) { [System.IO.File]::Delete($RealPart) }
}
if (-not $Done) { Stop-RdaSupportBundle ("the support bundle was not written: {0}" -f $Message) }

Write-Host ''
Write-Host ("Support bundle written: {0}" -f $RealZip) -ForegroundColor Green
Write-Host ("  Logs copied:            {0}" -f $Counts.Logs)
if ($LogsLeftOut -gt 0) { Write-Host ("  Logs left out:          {0} (in a folder that is neither the inventory folder nor their own report folder, such as the -OutputDirectory of a direct run; to copy them, run this script again with that folder as -InventoryRoot; manifest.csv names them)" -f $LogsLeftOut) -ForegroundColor Yellow }
if ($NotTaken -gt 0) { Write-Host ("  Not taken by name:      {0} (files or folders named like a log, a resume file or a report folder of this tool, but with a word such as secret or cookie in the name, or in a form this script does not know; manifest.csv names them; look at them, and send by hand those that hold no key)" -f $NotTaken) -ForegroundColor Yellow }
Write-Host ("  Resume files copied:    {0}" -f $Counts.Resume)
if ($Counts.RunSummary -gt 0) { Write-Host ("  RunSummary.log copied:  {0}" -f $Counts.RunSummary) }
elseif ($SummaryNotCopied -gt 0) { Write-Host ("  RunSummary.log:         {0} found, none copied (see manifest.csv)" -f $SummaryNotCopied) -ForegroundColor Yellow }
elseif ($SummaryUnread -gt 0) { Write-Host ("  RunSummary.log:         none copied: {0} summary source(s) could not be read (see manifest.csv)" -f $SummaryUnread) -ForegroundColor Yellow }
else { Write-Host '  RunSummary.log:         none found (normal for a run stopped with Ctrl+C before its last step)' }
Write-Host ("  Listed only, not copied: {0} (report data, zips, kept metric answers, deeper folders and other files: see manifest.csv)" -f $Counts.Listed)
Write-Host ("  Not read:               {0} (links, named pipes, sockets and devices, files and folders replaced after the folder was read, and files or folders whose name says they can hold a sign-in)" -f $Counts.NotRead)
if ($Counts.Failed -gt 0) { Write-Host ("  Could not be read:      {0} (files or folders; see manifest.csv)" -f $Counts.Failed) -ForegroundColor Yellow }
if ($Counts.Withheld -gt 0)
{
    Write-Host ("  Withheld:               {0} (each for the reason below; see manifest.csv)" -f $Counts.Withheld) -ForegroundColor Yellow
    foreach ($WithheldName in ($WithheldNames | Select-Object -First 10)) { Write-Host ("    {0}" -f $WithheldName) -ForegroundColor Yellow }
    if ($WithheldNames.Count -gt 10) { Write-Host ("    and {0} more: manifest.csv names each with its line and reason" -f ($WithheldNames.Count - 10)) -ForegroundColor Yellow }
    Write-Host '    Look at that line: if it holds no key and no password, send that file by hand. A file can hold more such lines.' -ForegroundColor Yellow
}
Write-Host 'PRIVATE: the zip holds real names and ids (the resume files do, also for an -Obfuscate run). Send it over a private channel only.' -ForegroundColor Yellow
Write-Output $RealZip
exit 0
