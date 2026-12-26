#Requires -Version 7.2

# =============================================================================
# MaskedScreen.Functions.ps1
#
# What a -Obfuscate run prints and logs: tokens in place of real names and ids.
# Every line passes one filter (RdaMaskedScreen.ScreenV1, in C# below, called
# through Protect-RdaText) on its way to the screen, the transcripts and the
# local log files. The run's own print commands (Write-Host and the others that
# Enable-RdaMaskedCommand replaces) send it there, so a line of any part of the
# tool is masked without a change at the place that prints it.
#
# The state of the run is one object, $RdaMaskedScreen, in the scope of the script
# the person started: the scripts it runs find it there, and it ends with that
# script, as the replaced commands do. It is $null in a run without -Obfuscate,
# and every function here then changes nothing.
#
# The filter is compiled because it must also work where no PowerShell command
# can run (a line printed after Ctrl+C), and because a run prints many lines.
#
# Definitions only - no top-level code except the source text of the type.
# =============================================================================

# Load the type only through Initialize-RdaMaskedScreenType. A changed type needs
# a new name (V2): a session keeps the type an earlier run loaded.
$script:MaskedScreenTypeSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace RdaMaskedScreen
{
    public sealed class ScreenV1
    {
        // Printed in place of a line the filter fails on. The line itself is never printed.
        public const string LeftOut = "a line could not be masked and is left out";

        private sealed class Known
        {
            public string Token;
            public string Kind;
            public string Name;
            public string Id;
            // Masked only where a name stands: a word of the tool, a region, one or two signs, digits.
            public bool Plain;
            // The other subscriptions or resources that have this name too.
            public List<Known> Others;
            public Known Next;
        }

        // Known names. Each is found at any place of a line, whatever stands around it: from a
        // place on, the line's signs are added to a hash one by one, and where a name of that
        // length exists the hash is looked up.
        private sealed class NameTable
        {
            public readonly Dictionary<string, Known> ByName = new Dictionary<string, Known>(StringComparer.OrdinalIgnoreCase);
            private readonly Dictionary<ulong, Known> byHash = new Dictionary<ulong, Known>();
            private readonly bool[] starts = new bool[65536];
            private bool[] lengths = new bool[64];

            public int Longest { get; private set; }

            public static ulong Hash(ulong hash, char sign) { return (hash ^ char.ToUpperInvariant(sign)) * 1099511628211UL; }

            private static int Start(string text, int at) { return (char.ToUpperInvariant(text[at]) * 31 + char.ToUpperInvariant(text[at + 1])) & 65535; }

            // Whether a name can start here.
            public bool Starts(string text, int at) { return at + 1 < text.Length && starts[Start(text, at)]; }

            public void Add(string name, string token, string kind, string id, bool plain)
            {
                if (string.IsNullOrWhiteSpace(name)) { return; }
                Known known = new Known { Token = token, Kind = kind, Name = name, Id = id, Plain = plain };
                Known same;
                if (ByName.TryGetValue(name, out same)) { Join(same, known); return; }
                ByName[name] = known;
                if (plain || name.Length < 2) { return; }
                ulong hash = 0;
                foreach (char sign in name) { hash = Hash(hash, sign); }
                if (byHash.TryGetValue(hash, out same)) { known.Next = same; }
                byHash[hash] = known;
                starts[Start(name, 0)] = true;
                if (name.Length >= lengths.Length) { Array.Resize(ref lengths, name.Length * 2); }
                lengths[name.Length] = true;
                if (name.Length > Longest) { Longest = name.Length; }
            }

            // The name of this length that stands here, or null.
            public Known At(string text, int at, int length, ulong hash)
            {
                Known known;
                if (length > Longest || !lengths[length] || !byHash.TryGetValue(hash, out known)) { return null; }
                while (known != null && (known.Name.Length != length || string.Compare(text, at, known.Name, 0, length, StringComparison.OrdinalIgnoreCase) != 0)) { known = known.Next; }
                return known;
            }

            private static void Join(Known first, Known known)
            {
                if (first.Token == known.Token) { return; }
                // A new token for one that is there takes the place of the old one.
                if (!string.IsNullOrEmpty(known.Id) && string.Equals(first.Id, known.Id, StringComparison.OrdinalIgnoreCase)) { first.Token = known.Token; return; }
                if (first.Others == null) { first.Others = new List<Known>(); }
                foreach (Known other in first.Others)
                {
                    if (other.Token == known.Token) { return; }
                    if (!string.IsNullOrEmpty(known.Id) && string.Equals(other.Id, known.Id, StringComparison.OrdinalIgnoreCase)) { other.Token = known.Token; return; }
                }
                first.Others.Add(known);
            }
        }

        private sealed class Span
        {
            public int Start;
            public int End;
            // What is printed in its place. Null: the name's token (Name), or the text as it is.
            public string Token;
            public Known Name;
            // The real id, when the span is a whole one.
            public string Id;
        }

        // One text on its way through the filter. Text is what the line says: '%2F' and '\/' are
        // '/', '\u00e9' is its letter. Spans are the parts of it that are done. View is Text with
        // a sign that no pattern takes for a letter in each place of a span, so a later step sees
        // where one stands and cannot cut it. What is printed is the line as it came, with the
        // token of each span in its place.
        private sealed class Work
        {
            private const char First = '\uE000', Rest = '\uE001', Odd = '\uE002', Soft = '\uE003';
            private readonly string raw;
            private readonly List<Span> spans = new List<Span>();
            private readonly char[] shown;
            private readonly int[] owner;
            // Where each sign of Text starts in the line as it came. Null when the two are the same.
            private int[] places;
            private string view;

            public readonly string Text;

            public Work(string line)
            {
                raw = line;
                string text = line;
                bool[] soft = null;
                // An answer in an answer is escaped twice.
                for (int level = 0; level < 3 && Decode(ref text, ref places, ref soft); level++) { }
                Text = text;
                shown = text.ToCharArray();
                owner = new int[shown.Length];
                for (int i = 0; i < shown.Length; i++)
                {
                    if (soft != null && soft[i]) { shown[i] = Soft; }
                    else if (shown[i] >= First && shown[i] <= '\uF8FF') { shown[i] = Odd; }
                }
            }

            public string View { get { if (view == null) { view = new string(shown); } return view; } }

            public bool Free(int at) { return owner[at] == 0; }

            // The span that is exactly this part of the text, or null.
            public Span Exact(int start, int end)
            {
                if (start >= end || owner[start] == 0) { return null; }
                Span span = spans[owner[start] - 1];
                return span.Start == start && span.End == end ? span : null;
            }

            public bool AllFree(int start, int end)
            {
                for (int i = start; i < end; i++) { if (owner[i] != 0) { return false; } }
                return true;
            }

            // Whether a whole word of this part is done.
            public bool HasWord(int start, int end)
            {
                for (int i = start; i < end; i++)
                {
                    if (owner[i] == 0) { continue; }
                    Span span = spans[owner[i] - 1];
                    if ((span.Start <= start || Text[span.Start - 1] == ' ') && (span.End >= end || Text[span.End] == ' ')) { return true; }
                    i = span.End - 1;
                }
                return false;
            }

            // This part is done. Spans in it are given up for the new one.
            public Span Cover(int start, int end, string token)
            {
                if (owner[start] != 0) { start = Math.Min(start, spans[owner[start] - 1].Start); }
                if (owner[end - 1] != 0) { end = Math.Max(end, spans[owner[end - 1] - 1].End); }
                Span span = new Span { Start = start, End = end, Token = token };
                spans.Add(span);
                for (int i = start; i < end; i++) { owner[i] = spans.Count; shown[i] = i == start ? First : Rest; }
                view = null;
                return span;
            }

            // This part stays as it is.
            public void Keep(int start, int end) { if (start < end) { Cover(start, end, null); } }

            // A fixed word of a path (letters and dots) stays as it is, but for a name of the run
            // that stands there. Anything else is left to the later steps.
            public void KeepWord(int start, int end)
            {
                if (start >= end || Exact(start, end) != null) { return; }
                for (int i = start; i < end; i++) { if (!(char.IsLetter(Text[i]) || Text[i] == '.')) { return; } }
                Keep(start, end);
            }

            private int Place(int at) { return places == null ? at : places[at]; }

            public string Write(ScreenV1 screen)
            {
                if (spans.Count == 0) { return raw; }
                StringBuilder done = null;
                int from = 0;
                for (int i = 0; i < owner.Length; i++)
                {
                    if (owner[i] == 0) { continue; }
                    Span span = spans[owner[i] - 1];
                    i = span.End - 1;
                    string token = span.Token ?? (span.Name == null ? null : screen.Named(span.Name, Text, span.End));
                    if (token == null) { continue; }
                    if (done == null) { done = new StringBuilder(raw.Length + 64); }
                    done.Append(raw, from, Place(span.Start) - from).Append(token);
                    from = Place(span.End);
                }
                return done == null ? raw : done.Append(raw, from, raw.Length - from).ToString();
            }

            private static int Hex(char c)
            {
                if (c >= '0' && c <= '9') { return c - '0'; }
                c = (char)(c | 32);
                return c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
            }

            private static int Byte(string text, int at)
            {
                if (at + 2 >= text.Length || text[at] != '%') { return -1; }
                int high = Hex(text[at + 1]), low = Hex(text[at + 2]);
                return high < 0 || low < 0 ? -1 : high * 16 + low;
            }

            // One round of percent signs and JSON escapes. '\n' and its like stay: in a Windows path
            // they are the start of a name.
            private static bool Decode(ref string text, ref int[] places, ref bool[] soft)
            {
                if (text.IndexOf('%') < 0 && text.IndexOf('\\') < 0) { return false; }
                StringBuilder done = new StringBuilder(text.Length);
                int[] now = new int[text.Length + 1];
                bool[] softNow = new bool[text.Length + 1];
                bool changed = false;
                int i = 0;
                while (i < text.Length)
                {
                    int size = 1, first = done.Length;
                    char c = text[i];
                    if (c == '%')
                    {
                        int value = Byte(text, i);
                        if (value >= 0 && value < 128) { done.Append((char)value); size = 3; }
                        else if (value >= 194 && value < 245)
                        {
                            int more = value < 224 ? 1 : value < 240 ? 2 : 3, sign = value & (more == 1 ? 31 : more == 2 ? 15 : 7);
                            for (int n = 1; n <= more; n++)
                            {
                                int next = Byte(text, i + 3 * n);
                                if (next < 128 || next > 191) { sign = -1; break; }
                                sign = sign * 64 + (next & 63);
                            }
                            if (sign >= 128 && sign <= 0x10FFFF && (sign < 0xD800 || sign > 0xDFFF)) { done.Append(char.ConvertFromUtf32(sign)); size = 3 * (more + 1); }
                        }
                    }
                    else if (c == '\\' && i + 1 < text.Length)
                    {
                        char next = text[i + 1];
                        if (next == '/' || next == '"' || next == '\\') { done.Append(next); size = 2; }
                        else if (next == 'u' && i + 5 < text.Length)
                        {
                            int value = 0;
                            for (int n = 2; n < 6 && value >= 0; n++) { int digit = Hex(text[i + n]); value = digit < 0 ? -1 : value * 16 + digit; }
                            if (value >= 0) { done.Append((char)value); size = 6; }
                        }
                    }
                    if (done.Length == first) { done.Append(c); softNow[first] = soft != null && soft[i]; }
                    else { changed = true; softNow[first] = c == '%' && char.IsWhiteSpace(done[first]); }
                    for (int n = first; n < done.Length; n++) { now[n] = places == null ? i : places[i]; }
                    i += size;
                }
                if (!changed) { return false; }
                now[done.Length] = places == null ? text.Length : places[text.Length];
                text = done.ToString();
                places = now;
                soft = softNow;
                return true;
            }
        }

        private const string Guid36 = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}";
        private const string TokenStart = "(?:prod|nonprod|tenant|id|name|user|host)_(?:mc_|databricks_|aks_|vmss_)?";

        private static Regex Make(string pattern) { return new Regex(pattern, RegexOptions.CultureInvariant, TimeSpan.FromSeconds(10)); }

        // A sign of a part that is done (Work.View).
        private const string Done = @"\uE000\uE001";

        private static readonly Regex Word = Make(@"\w[\w.\-]*");
        private static readonly Regex OneWord = Make(@"^\w(?:[\w.\-]*\w)?$");
        private static readonly Regex Token = Make("^" + TokenStart + Guid36 + "$");
        private static readonly Regex TokenBefore = Make("(?<![0-9a-zA-Z])" + TokenStart + "$");
        private static readonly Regex BareId = Make("^" + Guid36 + "$");
        // Not 'Microsoft.Resources/subscriptions/read', which is an action.
        private static readonly Regex AzureId = Make(@"(?i)(?<!\bmicrosoft\.resources)/subscriptions/[^\s'""<>|,;?&#\\]+");
        // Not in a help link of the tool (https://learn.microsoft.com/...), where no name stands.
        private static readonly Regex TypePath = Make(@"(?i)\bmicrosoft\.(?<!\bhttps://learn\.(?:microsoft\.com/[^\s'""<>|]{0,300})?microsoft\.)[\w.]{1,100}(?:/[^\s'""<>|,;()?&#\\/]+)+");
        private static readonly Regex Verb = Make(@"(?i)/(?:read|write|delete|action)$");
        private static readonly Regex RequestId = Make(@"(?i)(?:request|correlation|trace|tracking|activity|operation)[ _-]?ids?['"":= ]*$");
        private static readonly Regex AzTenant = Make(@"(?i)\b[a-z]{1,40}-Az[a-z]+\b[^'""\r\n|;]{0,200}?\s-Tenant(?:Id)?\s+(?!['""]?[<$])('[^'\r\n]+'|""[^""\r\n]+""|[^\s'"",;)]+)");
        private static readonly Regex AzSubscription = Make(@"(?i)\b[a-z]{1,40}-Az[a-z]+\b[^'""\r\n|;]{0,200}?\s-Subscription(?:Id)?\s+(?!['""]?[<$])('[^'\r\n]+'|""[^""\r\n]+""|[^\s'"",;)]+)");
        private static readonly Regex Mail = Make(@"(?<![\w.+%#\-" + Done + @"])[\w.+%#\-" + Done + @"]+@(?:[\w\-" + Done + @"]+(?:\.[\w\-" + Done + @"]+)*\.[A-Za-z]{2,}(?![\w\-" + Done + @"])|[\w\-.]*[" + Done + @"]+)");
        private static readonly Regex Host = Make(@"(?<![\w.@\-/\\" + Done + @"])(?!(?i:system|microsoft|az)\.)[\w" + Done + @"][\w\-" + Done + @"]*(?:\.[\w\-" + Done + @"]+)*\.(?:com|net|org|io|cn|us|de|eu|uk|fr|nl|ch|biz|info|cloud|local|internal|corp|lan|example)(?![\w\-" + Done + @"]|\.[\w" + Done + @"])");
        private static readonly Regex UrlHost = Make(@"(?i)(?<=\b(?:https?|sb|amqps)://)[\w\-" + Done + @"]+(?:\.[\w\-" + Done + @"]+)+");
        private static readonly Regex Quoted = Make(@"(?i)\b(?:group|resource|account|server|vault|database|workspace|disk|pool|cluster|machine|registry|namespace|plan|site|policy|assignment|user|named|name)(?: |""\s{0,20}:\s{0,20})(['""])([^'""\r\n]{1,260})\1");
        // Entra puts the display name of a tenant in quotes after one of these two words. The name can hold a quote mark (O'Neil).
        // https://learn.microsoft.com/en-us/entra/identity-platform/reference-error-codes
        private static readonly Regex TenantName = Make(@"(?i)\b(?:tenant|directory)(?: |""\s{0,20}:\s{0,20})(['""])((?:(?!\1)[^\r\n]|\1(?=[\p{L}\p{N}])){1,260})\1");
        private static readonly Regex NoTenantName = Make(@"(?i)^(?:[/\\~.$<{*]|[a-z]:[/\\]|(?:common|organizations|consumers|\((?:none given|managed identity)\))$)");
        private static readonly Regex OwnFile = Make(@"(?i)\.(?:ps1|psd1|psm1|json|csv|log|txt|zip|html|md)$");
        private static readonly Regex IdAfter = Make(@"\G \((?:" + TokenStart + ")?(" + Guid36 + ")");
        private static readonly Regex SubscriptionBefore = Make(@"(?i)\bsubscriptions?:? $");
        private static readonly Regex SubscriptionAfter = Make(@"^(?: \(| - |[.,:;)]|\s*$)");
        private static readonly Regex ForBefore = Make(@"\bfor $");
        private static readonly Regex ForAfter = Make("^:");
        private static readonly Regex ListBefore = Make(@"(?:^\s+(?:- )?|^- |: |\] |, | - |\()$");
        private static readonly Regex ListAfter = Make(@"^(?: - | \(|,|\)|\s*$)");

        // Azure's regions, as they are written in an id, and its wider places. They say where
        // something runs and name nothing of the customer's, so they stay readable.
        // https://learn.microsoft.com/azure/reliability/regions-list
        private static readonly HashSet<string> Regions = new HashSet<string>((
            "australiacentral australiacentral2 australiaeast australiasoutheast austriaeast belgiumcentral brazilsouth brazilsoutheast brazilus canadacentral canadaeast "
            + "centralindia centralus centraluseuap centralusstage chilecentral denmarkeast eastasia eastasiastage eastus eastus2 eastus2euap eastus2stage eastusstage eastusstg "
            + "francecentral francesouth germanycentral germanynorth germanynortheast germanywestcentral indiasouthcentral indonesiacentral israelcentral israelnorthwest italynorth "
            + "japaneast japanwest jioindiacentral jioindiawest koreacentral koreasouth malaysiasouth malaysiawest mexicocentral newzealandnorth northcentralus northcentralusstage "
            + "northeurope norwayeast norwaywest polandcentral qatarcentral saudiarabiaeast southafricanorth southafricawest southcentralus southcentralusstage southcentralusstg "
            + "southeastasia southeastasia3 southeastasiastage southindia spaincentral swedencentral swedensouth switzerlandnorth switzerlandwest taiwannorth taiwannorthwest "
            + "uaecentral uaenorth uksouth ukwest westcentralus westeurope westindia westus westus2 westus2stage westus3 westusstage "
            + "chinaeast chinaeast2 chinaeast3 chinanorth chinanorth2 chinanorth3 usgovarizona usgovtexas usgovvirginia usgoviowa usdodcentral usdodeast "
            + "global asia asiapacific australia brazil canada europe france germany india indonesia israel italy japan korea malaysia mexico newzealand norway poland qatar singapore "
            + "southafrica spain sweden switzerland taiwan uae uk unitedstates unitedstateseuap").Split(' '), StringComparer.OrdinalIgnoreCase);

        // What stands after one of these in an Azure path is one of Azure's own words: a region, a size, a counter.
        private static readonly HashSet<string> FixedAfter = new HashSet<string>(new string[] { "locations", "vmSizes", "virtualMachineSizes", "skus", "usages", "quotas", "metricDefinitions", "eventtypes", "eventcategories", "publishers", "artifactTypes" }, StringComparer.OrdinalIgnoreCase);

        private readonly object gate = new object();
        private readonly HashSet<string> toolWords = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private readonly HashSet<string> toolHosts = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private readonly HashSet<string> toolTypes = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private readonly HashSet<string> typeWords = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private readonly List<string> keepPaths = new List<string>();
        private readonly string homePath;
        private readonly bool ignoreCase;

        // Real id -> its token: the tenant, the subscriptions, and each other id once it was seen.
        private readonly Dictionary<string, string> ids = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, string> subscriptions = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        // The same tenant and subscription ids by their first 8 signs, as a number.
        private readonly Dictionary<uint, List<string>> idStarts = new Dictionary<uint, List<string>>();
        // Any other real value -> the token it got when it was first seen.
        private readonly Dictionary<string, string> others = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        // The id parts of tokens already given, and Azure's own numbers of a request: they stay.
        private readonly HashSet<string> stay = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private readonly NameTable names = new NameTable();
        private NameTable resources = new NameTable();
        private Dictionary<string, string> groupTokens = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        private IDictionary<string, string> resourceTokens;
        // What the names file says of the subscriptions collected before, by each stream too: Azure id
        // of a resource or group -> its token, and name -> that id ("" when more than one has the name).
        // The end of the run speaks of them when their own list is gone.
        private readonly Dictionary<string, string> earlierIds = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, string> earlierNames = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        // The same names, to be found at any place of a line.
        private readonly NameTable earlier = new NameTable();

        // The names file: one row for each token, on disk before the line that shows the token.
        private string namesPath;
        private long namesRead;
        // The rows no file holds yet, each with its key in 'written'.
        private readonly List<KeyValuePair<string, string>> waiting = new List<KeyValuePair<string, string>>();
        private readonly HashSet<string> written = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        private readonly List<StreamWriter> transcripts = new List<StreamWriter>();
        private readonly List<string> transcriptPaths = new List<string>();

        public ScreenV1(string homeFolder, string[] pathsToKeep, string[] words, string[] hosts, string[] types)
        {
            ignoreCase = Path.DirectorySeparatorChar == '\\';
            homePath = (homeFolder ?? "").TrimEnd('/', '\\');
            foreach (string path in pathsToKeep ?? new string[0])
            {
                // A path given from the current folder ('out') is also a plain word.
                if (!Path.IsPathRooted(path ?? "")) { continue; }
                string kept = WithoutHome((path ?? "").TrimEnd('/', '\\'));
                if (kept.Length > 1) { keepPaths.Add(kept.StartsWith("\\\\", StringComparison.Ordinal) ? kept.Substring(1) : kept); }
            }
            // The longest first: a folder inside another one.
            keepPaths.Sort(delegate(string a, string b) { return b.Length.CompareTo(a.Length); });
            foreach (string word in words) { toolWords.Add(word); }
            foreach (string host in hosts) { toolHosts.Add(host); }
            foreach (string type in types)
            {
                toolTypes.Add(type);
                foreach (string part in type.Split('/')) { typeWords.Add(part); }
            }
        }

        // How many lines were left out because the filter failed on them.
        public int Failed { get; private set; }

        // How many of them the run has told the person about (Write-RdaMaskFaultCount).
        public int FailedTold { get; set; }

        // Whether another process tells them: the run that started this stream.
        public bool HandsOver { get; set; }

        // Whether a row of the names file could not be written, here or in a stream.
        public bool Unsaved { get { lock (gate) { return unsavedElsewhere || (namesPath != null && waiting.Count > 0); } } }

        public bool UnsavedTold { get; set; }

        private bool unsavedElsewhere;

        // What a stream hands over at its end.
        public void Take(int failed, bool unsaved)
        {
            lock (gate)
            {
                if (failed > 0) { Failed += failed; }
                if (unsaved) { unsavedElsewhere = true; }
            }
        }

        public string NamesPath { get { return namesPath; } }

        // Why the names file could not be written at the last try, in the words of the system. Null when it could.
        public string NamesProblem { get; private set; }

        // Whether a token was given that no names file holds yet.
        public bool RowsWaiting { get { lock (gate) { return waiting.Count > 0; } } }

        // ---- The names a run knows ------------------------------------------------

        public void AddTenant(string id, string token)
        {
            lock (gate)
            {
                ids[id] = token;
                KnowId(id);
                stay.Add(IdPart(token));
                // A tenant can be typed as a domain name.
                if (!BareId.IsMatch(id)) { names.Add(id, token, "Tenant", id, false); }
                Row(token, "Tenant", "", id);
            }
        }

        // A subscription's id before its name is known. Its lines start with the first signs of the id.
        public void AddId(string id)
        {
            lock (gate) { if (!ids.ContainsKey(id)) { KnowId(id); Other(id, "id", "Other id"); } }
        }

        // The same with the token an earlier run gave it.
        public void AddId(string id, string token)
        {
            lock (gate)
            {
                if (ids.ContainsKey(id) || others.ContainsKey(id)) { return; }
                others[id] = token;
                stay.Add(IdPart(token));
                KnowId(id);
                Row(token, "Other id", "", id);
            }
        }

        // The resource group a person typed, before the run has read its resources.
        public void AddGroup(string subscription, string name, string token)
        {
            lock (gate)
            {
                string id = "/subscriptions/" + subscription + "/resourcegroups/" + name;
                typedGroups[name] = token;
                groupTokens[name] = token;
                stay.Add(IdPart(token));
                names.Add(name, token, "Resource group", id, IsPlain(name));
                Row(token, "Resource group", name, id);
            }
        }

        // Its name and its token.
        public KeyValuePair<string, string>[] TypedGroups() { lock (gate) { return new List<KeyValuePair<string, string>>(typedGroups).ToArray(); } }

        private readonly Dictionary<string, string> typedGroups = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        private void KnowId(string id)
        {
            if (!BareId.IsMatch(id)) { return; }
            // Also when a line showed it before as the number of a request.
            stay.Remove(id);
            uint start = Convert.ToUInt32(id.Substring(0, 8), 16);
            List<string> list;
            if (!idStarts.TryGetValue(start, out list)) { list = new List<string>(); idStarts[start] = list; }
            foreach (string have in list) { if (have.Equals(id, StringComparison.OrdinalIgnoreCase)) { return; } }
            list.Add(id);
        }

        public void AddSubscription(string id, string name, string token)
        {
            lock (gate)
            {
                ids[id] = token;
                KnowId(id);
                stay.Add(IdPart(token));
                subscriptions[id] = token;
                names.Add(name, token, "Subscription", id, IsPlain(name));
                if (!BareId.IsMatch(id)) { names.Add(id, token, "Subscription", id, IsPlain(id)); }
                Row(token, "Subscription", name, id);
            }
        }

        // Each subscription's id and token.
        public KeyValuePair<string, string>[] Subscriptions()
        {
            lock (gate) { return new List<KeyValuePair<string, string>>(subscriptions).ToArray(); }
        }

        // The token of a real id, or null.
        public string TokenOf(string id)
        {
            lock (gate) { string token; return id != null && (ids.TryGetValue(id, out token) || others.TryGetValue(id, out token)) ? token : null; }
        }

        // The tokens of the subscription being collected: resource id -> name token (read, not
        // copied) and resource group -> token. They take the place of the previous subscription's.
        public void SetResources(IDictionary<string, string> byId, System.Collections.IDictionary groups)
        {
            lock (gate)
            {
                NameTable table = new NameTable();
                Dictionary<string, string> groupsNow = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                Dictionary<string, string> groupIds = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                foreach (string key in byId.Keys)
                {
                    string[] parts = key.Split(new char[] { '/' }, 6);
                    if (parts.Length >= 5 && parts[3].Equals("resourcegroups", StringComparison.OrdinalIgnoreCase)) { groupIds[parts[4]] = string.Join("/", parts, 0, 5); }
                }
                foreach (System.Collections.DictionaryEntry entry in groups)
                {
                    string name = Convert.ToString(entry.Key), groupId;
                    if (name != "__none__") { groupsNow[name] = Convert.ToString(entry.Value); table.Add(name, groupsNow[name], "Resource group", groupIds.TryGetValue(name, out groupId) ? groupId : "", IsPlain(name)); }
                }
                foreach (KeyValuePair<string, string> entry in byId)
                {
                    int cut = entry.Key.TrimEnd('/').LastIndexOf('/');
                    string name = entry.Key.Substring(cut + 1);
                    if (!string.IsNullOrEmpty(entry.Value) && !typeWords.Contains(name)) { table.Add(name, entry.Value, "Resource", entry.Key, IsPlain(name)); }
                }
                resources = table;
                groupTokens = groupsNow;
                resourceTokens = byId;
            }
        }

        // ---- The names file -------------------------------------------------------

        // Use this file from now on: its rows are read, so a run that goes on after a stop, and
        // each stream, keeps the tokens; the rows made so far are written to it. A file that
        // cannot be written (read-only, or open in another program) is still read.
        public void OpenNames(string path)
        {
            lock (gate)
            {
                namesPath = path;
                namesRead = 0;
                NamesProblem = null;
                Save();
                if (NamesProblem == null) { return; }
                try { using (FileStream file = new FileStream(namesPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) { ReadRows(file); } }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }

        // The rows that still wait, once more: for the end of a run and of a stream.
        public void SaveNames()
        {
            lock (gate)
            {
                if (waiting.Count == 0) { return; }
                NamesProblem = null;
                Save();
            }
        }

        // A write can fail with more than an IOException: over the file size limit of the
        // process .NET gives an ArgumentOutOfRangeException. The rows wait then too.
        private void Save()
        {
            try
            {
                using (FileStream file = OpenNamesFile())
                {
                    if (file == null) { return; }
                    ReadRows(file);
                    WriteRows(file);
                }
            }
            catch (Exception problem) { NamesProblem = problem.Message; }
        }

        private FileStream OpenNamesFile()
        {
            if (namesPath == null) { return null; }
            // Another stream may hold the file for the moment it takes to read it and write a row.
            // After a second in vain the next tries are short: each new token comes here.
            for (int left = NamesProblem == null ? 200 : 4; ; left--)
            {
                string problem;
                try
                {
                    FileStream file = new FileStream(namesPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
                    NamesProblem = null;
                    return file;
                }
                catch (FileNotFoundException error) { problem = error.Message; left = 0; }
                catch (UnauthorizedAccessException error) { problem = error.Message; left = 0; }
                catch (IOException error) { problem = error.Message; }
                if (left <= 1) { NamesProblem = problem; return null; }
                System.Threading.Thread.Sleep(5);
            }
        }

        private void ReadRows(FileStream file)
        {
            if (file.Length <= namesRead) { return; }
            file.Seek(namesRead, SeekOrigin.Begin);
            byte[] bytes = new byte[file.Length - namesRead];
            int have = 0;
            while (have < bytes.Length)
            {
                int got = file.Read(bytes, have, bytes.Length - have);
                if (got <= 0) { break; }
                have += got;
            }
            // Only whole rows: a run that was killed can leave part of one.
            int end = Array.LastIndexOf(bytes, (byte)'\n', have - 1) + 1;
            HashSet<string> there = waiting.Count > 0 ? new HashSet<string>(StringComparer.OrdinalIgnoreCase) : null;
            foreach (string line in Encoding.UTF8.GetString(bytes, 0, end).Split('\n'))
            {
                List<string> cells = Cells(line.TrimEnd('\r'));
                if (cells.Count != 4 || !Token.IsMatch(cells[0])) { continue; }
                string token = cells[0], kind = cells[1], name = cells[2], id = cells[3];
                string key = token + "|" + (id.Length > 0 ? id : name);
                written.Add(key);
                if (there != null) { there.Add(key); }
                stay.Add(IdPart(token));
                if (kind == "Tenant" || kind == "Subscription")
                {
                    if (!ids.ContainsKey(id)) { ids[id] = token; }
                    KnowId(id);
                    if (kind == "Subscription" && ids[id] == token)
                    {
                        subscriptions[id] = token;
                        names.Add(name, token, kind, id, IsPlain(name));
                    }
                }
                else if (kind == "Other id") { if (!others.ContainsKey(id)) { others[id] = token; } }
                else if (kind == "Resource" || kind == "Resource group") { Earlier(token, name, id); }
                else { if (!others.ContainsKey(name)) { others[name] = token; } }
            }
            if (there != null) { waiting.RemoveAll(delegate(KeyValuePair<string, string> row) { return there.Contains(row.Key); }); }
            namesRead += end;
        }

        private static List<string> Cells(string line)
        {
            List<string> cells = new List<string>();
            int at = 0;
            while (at < line.Length && line[at] == '"')
            {
                StringBuilder cell = new StringBuilder();
                at++;
                while (at < line.Length)
                {
                    if (line[at] != '"') { cell.Append(line[at++]); continue; }
                    if (at + 1 < line.Length && line[at + 1] == '"') { cell.Append('"'); at += 2; continue; }
                    break;
                }
                cells.Add(cell.ToString());
                at += 2;
            }
            return cells;
        }

        private static string Cell(string value) { return "\"" + (value ?? "").Replace("\r", " ").Replace("\n", " ").Replace("\"", "\"\"") + "\""; }

        private void Earlier(string token, string name, string id)
        {
            if (id.Length == 0) { return; }
            string have;
            earlierIds[id] = token;
            if (!typeWords.Contains(name)) { earlier.Add(name, token, "Resource", id, IsPlain(name)); }
            earlierNames[name] = earlierNames.TryGetValue(name, out have) && !have.Equals(id, StringComparison.OrdinalIgnoreCase) ? "" : id;
        }

        private bool AddRow(string token, string kind, string name, string id)
        {
            if (kind == "Resource" || kind == "Resource group") { Earlier(token, name, id ?? ""); }
            string key = token + "|" + (string.IsNullOrEmpty(id) ? name : id);
            if (!written.Add(key)) { return false; }
            waiting.Add(new KeyValuePair<string, string>(key, Cell(token) + "," + Cell(kind) + "," + Cell(name) + "," + Cell(id)));
            return true;
        }

        private void WriteRows(FileStream file)
        {
            if (waiting.Count == 0) { return; }
            StringBuilder text = new StringBuilder();
            if (file.Length == 0) { text.Append("\"Token\",\"Kind\",\"Name\",\"Id\"\n"); }
            foreach (KeyValuePair<string, string> row in waiting) { text.Append(row.Value).Append('\n'); }
            byte[] bytes = new UTF8Encoding(false).GetBytes(text.ToString());
            // Over the part of a row that a killed run left, if there is one.
            file.SetLength(namesRead);
            file.Seek(namesRead, SeekOrigin.Begin);
            file.Write(bytes, 0, bytes.Length);
            file.Flush();
            namesRead += bytes.Length;
            waiting.Clear();
        }

        private void Row(string token, string kind, string name, string id)
        {
            if (AddRow(token, kind, name, id)) { Save(); }
        }

        private string Use(Known known)
        {
            if (known.Kind != "Subscription") { Row(known.Token, known.Kind, known.Name, known.Id); }
            return known.Token;
        }

        // The token of a name in a line. Two that share the name are told apart by the id
        // that follows it; without one the line does not say which is meant, so the name gets
        // a token of its own.
        private string Named(Known known, string text, int end)
        {
            if (known.Others == null) { return Use(known); }
            Match id = IdAfter.Match(text, end);
            if (id.Success)
            {
                string value = id.Groups[1].Value, token;
                if (ids.TryGetValue(value, out token)) { value = IdPart(token); }
                if (value == IdPart(known.Token)) { return Use(known); }
                foreach (Known other in known.Others) { if (value == IdPart(other.Token)) { return Use(other); } }
            }
            return Other(known.Name, "name", "Name", "");
        }

        private bool WasNamed(string value, string kind, string path, out string token)
        {
            token = null;
            if (kind != "Name") { return false; }
            if (path == null) { return earlierNames.TryGetValue(value, out path) && path.Length > 0 && earlierIds.TryGetValue(path, out token); }
            return earlierIds.TryGetValue(path, out token);
        }

        // The token of a value that no list holds: the one it has, or a new one. In an Azure id
        // the path up to the value says which one of that name it is.
        private string Other(string value, string start, string kind, string path = null)
        {
            string token;
            if (WasNamed(value, kind, path, out token) || ids.TryGetValue(value, out token) || others.TryGetValue(value, out token)) { return token; }
            bool isId = kind == "Other id";
            try
            {
                using (FileStream file = OpenNamesFile())
                {
                    if (file != null)
                    {
                        // Another stream may have named it since.
                        ReadRows(file);
                        if (stay.Contains(value)) { return value; }
                        if (WasNamed(value, kind, path, out token) || others.TryGetValue(value, out token)) { return token; }
                    }
                    token = start + "_" + Guid.NewGuid().ToString();
                    others[value] = token;
                    stay.Add(IdPart(token));
                    AddRow(token, kind, isId ? "" : value, isId ? value : "");
                    if (file != null) { WriteRows(file); }
                }
            }
            catch (Exception problem) { NamesProblem = problem.Message; if (!others.TryGetValue(value, out token)) { throw; } }
            return token;
        }

        private static string IdPart(string token) { return token.Substring(token.LastIndexOf('_') + 1); }

        // ---- The filter -----------------------------------------------------------

        // The text with a token for every real name and id. Never throws and never gives the
        // text back unmasked: when it fails, the answer is LeftOut and Failed goes up by one.
        public string Protect(string text)
        {
            if (string.IsNullOrEmpty(text)) { return text; }
            lock (gate)
            {
                try { return Mask(text); }
                catch (Exception) { Failed++; return LeftOut; }
            }
        }

        // The token of another run's computer, for the lines that name it. The name is known in no
        // other line: a computer can be called 'web' or 'data'.
        public string Machine(string name)
        {
            lock (gate)
            {
                try { return Other(name, "host", "Host"); }
                catch (Exception) { Failed++; return LeftOut; }
            }
        }

        // For a line the caller could not even turn into text.
        public string Fault() { lock (gate) { Failed++; return LeftOut; } }

        private string WithoutHome(string text)
        {
            if (homePath.Length < 2) { return text; }
            StringComparison how = ignoreCase ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
            StringBuilder done = null;
            int at = 0, from = 0;
            while ((at = text.IndexOf(homePath, at, how)) >= 0)
            {
                int end = at + homePath.Length;
                bool whole = (end == text.Length || !(char.IsLetterOrDigit(text[end]) || text[end] == '-' || text[end] == '_')) && (at == 0 || !(char.IsLetterOrDigit(text[at - 1]) || text[at - 1] == '~'));
                if (whole)
                {
                    if (done == null) { done = new StringBuilder(text.Length); }
                    done.Append(text, from, at - from).Append('~');
                    from = end;
                }
                at = end;
            }
            return done == null ? text : done.Append(text, from, text.Length - from).ToString();
        }

        // First what the run knows, whatever stands around it; then the patterns, which find what
        // no list holds and end where a known value stands.
        private string Mask(string text)
        {
            Work work = new Work(WithoutHome(text));
            KeepOwnPaths(work);
            int[] idEnds = Ids(work);
            KnownNames(work, idEnds);
            KnownIds(work, idEnds);
            text = work.Text;
            if (text.IndexOf("-Az", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                // A command of the Az module knows no token.
                if (text.IndexOf(" -Tenant", StringComparison.OrdinalIgnoreCase) >= 0) { foreach (Match m in AzTenant.Matches(work.View)) { work.Cover(m.Groups[1].Index, m.Groups[1].Index + m.Groups[1].Length, "<your tenant id>"); } }
                if (text.IndexOf(" -Subscription", StringComparison.OrdinalIgnoreCase) >= 0) { foreach (Match m in AzSubscription.Matches(work.View)) { work.Cover(m.Groups[1].Index, m.Groups[1].Index + m.Groups[1].Length, "<your subscription id>"); } }
            }
            if (text.IndexOf('/') >= 0)
            {
                foreach (Match m in AzureId.Matches(work.View)) { MaskAzureId(work, m.Index, m.Index + m.Length); }
                foreach (Match m in TypePath.Matches(work.View)) { MaskTypePath(work, m.Index, m.Index + m.Length); }
            }
            if (idEnds != null) { OtherIds(work, idEnds); }
            if (text.IndexOf('@') >= 0)
            {
                foreach (Match m in Mail.Matches(work.View))
                {
                    if (work.Exact(m.Index, m.Index + m.Length) == null) { work.Cover(m.Index, m.Index + m.Length, Other(text.Substring(m.Index, m.Length), "user", "User")); }
                }
            }
            if (text.IndexOf('.') >= 0)
            {
                foreach (Match m in UrlHost.Matches(work.View)) { MaskHost(work, m.Index, m.Index + m.Length); }
                foreach (Match m in Host.Matches(work.View)) { MaskHost(work, m.Index, m.Index + m.Length); }
            }
            PlainNames(work);
            if (text.IndexOf('\'') >= 0 || text.IndexOf('"') >= 0)
            {
                foreach (Match m in TenantName.Matches(work.View))
                {
                    int start = m.Groups[2].Index, end = start + m.Groups[2].Length;
                    string value = text.Substring(start, end - start);
                    // An id and a domain name are done already.
                    if (work.Exact(start, end) != null || BareId.IsMatch(value) || Token.IsMatch(value) || NoTenantName.IsMatch(value) || value == LeftOut) { continue; }
                    work.Cover(start, end, Other(value, "name", "Name"));
                }
                // A name in quotes right after what it is, which no list holds.
                foreach (Match m in Quoted.Matches(work.View))
                {
                    int start = m.Groups[2].Index, end = start + m.Groups[2].Length;
                    string value = text.Substring(start, end - start);
                    if (value.IndexOf('/') >= 0 || Leave(value) || OnlyToolWords(value) || IsRegion(value) || OwnFile.IsMatch(value) || work.HasWord(start, end)) { continue; }
                    work.Cover(start, end, Other(value, "name", "Name"));
                }
            }
            return work.Write(this);
        }

        private static bool Leave(string value)
        {
            return Token.IsMatch(value) || value.StartsWith("$", StringComparison.Ordinal) || value.StartsWith("{", StringComparison.Ordinal) || value.StartsWith("Microsoft.", StringComparison.OrdinalIgnoreCase)
                || value.StartsWith("Az.", StringComparison.Ordinal) || value.Equals("default", StringComparison.OrdinalIgnoreCase) || value == LeftOut || value == "obfuscated";
        }

        private bool OnlyToolWords(string value)
        {
            foreach (Match m in Word.Matches(value)) { if (!toolWords.Contains(m.Value)) { return false; } }
            return true;
        }

        private static bool IsRegion(string value) { return Regions.Contains(value.Replace(" ", "")); }

        // The tool's own folders stay as they are: a printed command must find them. A folder is
        // meant only where a path starts and its name ends: '/data' is not the start of '/databases'.
        private void KeepOwnPaths(Work work)
        {
            string text = work.Text;
            foreach (string path in keepPaths)
            {
                int at = 0;
                while ((at = text.IndexOf(path, at, ignoreCase ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal)) >= 0)
                {
                    int end = at + path.Length;
                    char before = at > 0 ? text[at - 1] : ' ', after = end < text.Length ? text[end] : ' ';
                    bool starts = !(char.IsLetterOrDigit(before) || before == '_' || before == '-' || before == '.' || before == ')' || before == '~');
                    bool ends = !(char.IsLetterOrDigit(after) || after == '_' || after == '-' || (after == '.' && end + 1 < text.Length && char.IsLetterOrDigit(text[end + 1])));
                    if (starts && ends && work.AllFree(at, end)) { work.Keep(at, end); }
                    at = end;
                }
            }
        }

        // For each place of the text: the end of the id that covers it, below zero but for the
        // first sign of the id. Null when the text holds none.
        private static int[] Ids(Work work)
        {
            string text = work.Text;
            int[] ends = null;
            for (int dash = text.IndexOf('-', 0); dash >= 0; dash = text.IndexOf('-', dash + 1))
            {
                int start = dash - 8;
                if (start < 0 || start + 36 > text.Length || text[dash + 5] != '-' || text[dash + 10] != '-' || text[dash + 15] != '-' || !BareId.IsMatch(text.Substring(start, 36))) { continue; }
                if (ends == null) { ends = new int[text.Length]; }
                ends[start] = start + 36;
                for (int i = start + 1; i < start + 36; i++) { ends[i] = -start - 36; }
                dash = start + 35;
                if (dash >= text.Length) { break; }
            }
            return ends;
        }

        // Every name a list holds, at any place; the longest one that starts there.
        private void KnownNames(Work work, int[] idEnds)
        {
            string text = work.Text;
            NameTable[] tables = new NameTable[] { names, resources, earlier };
            List<Known> found = new List<Known>();
            for (int at = 0; at < text.Length; at++)
            {
                if (!work.Free(at)) { continue; }
                int most = 0;
                foreach (NameTable table in tables) { if (table.Starts(text, at)) { most = Math.Max(most, table.Longest); } }
                if (most == 0) { continue; }
                found.Clear();
                ulong hash = 0;
                for (int length = 1; length <= most && at + length <= text.Length && work.Free(at + length - 1); length++)
                {
                    hash = NameTable.Hash(hash, text[at + length - 1]);
                    foreach (NameTable table in tables)
                    {
                        Known known = table.At(text, at, length, hash);
                        if (known != null) { found.Add(known); break; }
                    }
                }
                for (int i = found.Count - 1; i >= 0; i--)
                {
                    int end = at + found[i].Name.Length;
                    if (InId(idEnds, at, end) || !Stands(text, at, ref end) || InType(text, at, end) || InRegion(text, at, end)) { continue; }
                    // A word that only starts with the name is the name of something else.
                    if (end > at + found[i].Name.Length) { work.Cover(at, end, Other(text.Substring(at, end - at), "name", "Name")); }
                    else { work.Cover(at, end, null).Name = found[i]; }
                    at = end - 1;
                    break;
                }
            }
        }

        // Whether this part cuts an id, or lies in one: 'cafe' is no name there.
        private static bool InId(int[] idEnds, int start, int end)
        {
            if (idEnds == null) { return false; }
            return idEnds[start] < 0 || (idEnds[start] > 0 && idEnds[start] > end) || (idEnds[end - 1] != 0 && Math.Abs(idEnds[end - 1]) > end);
        }

        // Whether a known name that is found here is the name. Next to a space, a dash, a dot or
        // another such sign it is ('dc1' in 'dc1-nic'). Glued to letters or digits it is when it is
        // long enough to be no part of another word: five signs or more, with a digit or a sign in
        // it ('shop01' in 'xshop01y', not 'retail' in 'Retailer'). When letters or digits follow it
        // at once, the end moves behind them.
        private bool Stands(string text, int start, ref int end)
        {
            bool left = start > 0 && Joined(text[start - 1], text[start]) && !(start > 1 && text[start - 2] == '\\' && "nrtbf".IndexOf(text[start - 1]) >= 0);
            bool right = end < text.Length && Joined(text[end - 1], text[end]);
            if (!left && !right) { return true; }
            bool oneWord = true, digit = false;
            for (int i = start; i < end && oneWord; i++) { oneWord = char.IsLetterOrDigit(text[i]); digit |= char.IsDigit(text[i]); }
            if (end - start < 5 || (oneWord && !digit)) { return false; }
            int first = start, last = end;
            if (left) { while (first > 0 && start - first < 64 && char.IsLetterOrDigit(text[first - 1])) { first--; } }
            if (right) { while (last < text.Length && char.IsLetterOrDigit(text[last])) { last++; } }
            if (oneWord && last - first < 64)
            {
                string word = text.Substring(first, last - first);
                if (toolWords.Contains(word) || typeWords.Contains(word) || Regions.Contains(word)) { return false; }
            }
            end = last;
            return true;
        }

        // Whether this word is part of the name of a provider or a type of Azure: 'cdn' in
        // 'Microsoft.Cdn/profiles', 'profiles' too.
        private static bool InType(string text, int start, int end)
        {
            for (int i = start; i < end; i++) { if (!char.IsLetter(text[i]) && text[i] != '.') { return false; } }
            int from = start;
            while (from > 0 && start - from < 256 && (char.IsLetterOrDigit(text[from - 1]) || "./-_".IndexOf(text[from - 1]) >= 0)) { from--; }
            int type = text.LastIndexOf("microsoft.", start, start - from + 1, StringComparison.OrdinalIgnoreCase);
            if (type < 0 || type + 10 > start) { return false; }
            // <provider>/<type>/<name>/<type>/<name>
            int parts = 0;
            for (int i = type; i < start; i++) { if (text[i] == '/') { parts++; } }
            return parts == 0 || (parts % 2 == 1 && text[start - 1] == '/' && (end == text.Length || !(char.IsLetterOrDigit(text[end]) || text[end] == '-' || text[end] == '_')));
        }

        // Whether this word is part of the name of a region: 'Europe' in 'West Europe'.
        private static bool InRegion(string text, int start, int end)
        {
            for (int i = start; i < end; i++) { if (!char.IsLetterOrDigit(text[i])) { return false; } }
            for (int before = 0, from = start; before < 4; before++)
            {
                for (int after = 0, to = end; before + after < 4; after++)
                {
                    if (before + after > 0 && Regions.Contains(text.Substring(from, to - from).Replace(" ", ""))) { return true; }
                    if (to + 1 >= text.Length || text[to] != ' ' || !char.IsLetterOrDigit(text[to + 1])) { break; }
                    for (to++; to < text.Length && to - end < 40 && char.IsLetterOrDigit(text[to]); to++) { }
                }
                if (from < 2 || text[from - 1] != ' ' || !char.IsLetterOrDigit(text[from - 2])) { return false; }
                for (from--; from > 0 && start - from < 40 && char.IsLetterOrDigit(text[from - 1]); from--) { }
            }
            return false;
        }

        // Whether two signs are of one word. Chinese and its like are written without spaces.
        private static bool Joined(char left, char right) { return left < '\u2E80' && right < '\u2E80' && char.IsLetterOrDigit(left) && char.IsLetterOrDigit(right); }

        // Every tenant and subscription id: in any letter case, with and without dashes, next to any
        // sign, and also when only its first signs are there: more than 8, or the 8 in brackets at
        // the start of a log line. Its token is written the same way. An id that is part of a token
        // stays.
        private void KnownIds(Work work, int[] idEnds)
        {
            string text = work.Text;
            uint window = 0;
            int run = 0;
            for (int i = 0; i < text.Length; i++)
            {
                if (idEnds != null && idEnds[i] > 0 && work.AllFree(i, idEnds[i]))
                {
                    string id = text.Substring(i, 36), token = IsListed(id) ? TokenOf(id) : null;
                    if (token != null) { work.Cover(i, i + 36, IdPart(token)).Id = id; }
                    else if (stay.Contains(id)) { work.Keep(TokenStarts(text, i), i + 36); }
                    else if (TokenStarts(text, i) < i) { work.Keep(TokenStarts(text, i), i + 36); }
                    i = idEnds[i] - 1;
                    run = 0;
                    continue;
                }
                int digit = work.Free(i) ? Digit(text[i]) : -1;
                if (digit < 0) { run = 0; continue; }
                window = (window << 4) | (uint)digit;
                if (++run < 8) { continue; }
                List<string> list;
                if (!idStarts.TryGetValue(window, out list)) { continue; }
                int start = i - 7, end = i + 1;
                string best = null;
                // The one that has most of its signs here; of two, the one that came last.
                foreach (string id in list) { int to = Same(text, start, id, work); if (to >= end) { end = to; best = id; } }
                string known = best == null ? null : TokenOf(best);
                if (known == null || OnlyDigits(text, start, end) || (end - start == 8 && !(start > 0 && text[start - 1] == '[' && end < text.Length && text[end] == ']'))) { continue; }
                Span span = work.Cover(start, end, Shaped(text, start, end, IdPart(known)));
                if (end - start == 36) { span.Id = best; }
                i = end - 1;
                run = 0;
            }
        }

        private bool IsListed(string id)
        {
            List<string> list;
            if (!idStarts.TryGetValue(Convert.ToUInt32(id.Substring(0, 8), 16), out list)) { return false; }
            foreach (string have in list) { if (have.Equals(id, StringComparison.OrdinalIgnoreCase)) { return true; } }
            return false;
        }

        // Where the token starts whose id part starts here, or here when it is no token.
        private static int TokenStarts(string text, int id)
        {
            if (id == 0 || text[id - 1] != '_') { return id; }
            int from = Math.Max(0, id - 24);
            Match start = TokenBefore.Match(text.Substring(from, id - from));
            return start.Success ? from + start.Index : id;
        }

        private static int Digit(char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1; }

        // How far the text says this id from here on.
        private static int Same(string text, int at, string id, Work work)
        {
            int from = 0;
            while (from < id.Length && at < text.Length && work.Free(at))
            {
                if (char.ToLowerInvariant(text[at]) == char.ToLowerInvariant(id[from])) { at++; from++; }
                else if (id[from] == '-' && Digit(text[at]) >= 0 && char.ToLowerInvariant(text[at]) == char.ToLowerInvariant(id[from + 1])) { from++; }
                else { break; }
            }
            return at > 0 && text[at - 1] == '-' ? at - 1 : at;
        }

        // A number, such as a date: not the start of an id when more digits stand next to it.
        private static bool OnlyDigits(string text, int start, int end)
        {
            for (int i = start; i < end; i++) { if (!char.IsDigit(text[i])) { return false; } }
            return (start > 0 && char.IsDigit(text[start - 1])) || (end < text.Length && char.IsDigit(text[end]));
        }

        // The id part of a token, with as many signs and with dashes where the text has them.
        private static string Shaped(string text, int start, int end, string id)
        {
            StringBuilder shaped = new StringBuilder(end - start);
            int from = 0;
            for (int i = start; i < end; i++)
            {
                if (text[i] == '-') { shaped.Append('-'); if (from < id.Length && id[from] == '-') { from++; } continue; }
                while (from < id.Length && id[from] == '-') { from++; }
                if (from < id.Length) { shaped.Append(id[from++]); }
            }
            return shaped.ToString();
        }

        // An id that no list holds, where one can stand alone.
        private void OtherIds(Work work, int[] idEnds)
        {
            string text = work.Text;
            for (int i = 0; i < text.Length; i++)
            {
                if (idEnds[i] <= 0) { continue; }
                int end = idEnds[i];
                if (work.AllFree(i, end) && !(i > 0 && (text[i - 1] == '-' || IsPlainSign(text[i - 1]))) && !(end < text.Length && (text[end] == '-' || IsPlainSign(text[end]))))
                {
                    string id = text.Substring(i, 36);
                    int from = Math.Max(0, i - 48);
                    // Azure's number of a request names nothing of the customer's, and support asks for it.
                    if (stay.Contains(id) || RequestId.IsMatch(text.Substring(from, i - from))) { stay.Add(id); work.Keep(i, end); }
                    else { string token = Other(id, "id", "Other id"); work.Cover(i, end, IdPart(token)); }
                }
                i = end - 1;
            }
        }

        private static bool IsPlainSign(char c) { return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }

        // The end of a path without the signs of the sentence around it.
        private static int BodyEnd(string view, int start, int end)
        {
            int open = 0, close = 0;
            for (int i = start; i < end; i++) { if (view[i] == '(') { open++; } else if (view[i] == ')') { close++; } }
            while (end > start)
            {
                char last = view[end - 1];
                if (last == '.' || last == ':') { end--; }
                else if (last == ')' && close > open) { end--; close--; }
                else { break; }
            }
            return end;
        }

        private void MaskAzureId(Work work, int start, int end)
        {
            string text = work.Text, view = work.View;
            end = BodyEnd(view, start, end);
            string before = "";
            for (int number = 0, from = start; from <= end; number++)
            {
                int to = from < end ? view.IndexOf('/', from, end - from) : -1;
                if (to < 0) { to = end; }
                string value = text.Substring(from, to - from);
                // Azure's longest id has far fewer parts.
                if (number == 40) { if (from < end) { work.Cover(from, end, Other(text.Substring(from, end - from), "name", "Name")); } return; }
                if (number > 0 && (number % 2 == 1 || before.Equals("providers", StringComparison.OrdinalIgnoreCase))) { work.KeepWord(from, to); }
                else if (number > 0 && value.Length > 0 && !Leave(value)) { MaskIdPart(work, start, number, from, to, value, before); }
                before = value;
                from = to + 1;
            }
        }

        private void MaskIdPart(Work work, int idStart, int number, int from, int to, string value, string before)
        {
            Span exact = work.Exact(from, to);
            string token;
            if (number == 2)
            {
                if (exact != null) { if (exact.Id != null) { exact.Token = TokenOf(exact.Id); } }
                else if (BareId.IsMatch(value)) { if (stay.Contains(value)) { work.Keep(from, to); } else { work.Cover(from, to, Other(value, "id", "Other id")); } }
                else { work.Cover(from, to, Other(value, "name", "Name")); }
                return;
            }
            if (FixedAfter.Contains(before) && (IsRegion(value) || work.AllFree(from, to))) { work.Keep(from, to); return; }
            string path = work.Text.Substring(idStart, to - idStart);
            if (before.Equals("resourcegroups", StringComparison.OrdinalIgnoreCase) && groupTokens.TryGetValue(value, out token)) { Row(token, "Resource group", value, path); }
            else if (resourceTokens != null && resourceTokens.TryGetValue(path, out token) && !string.IsNullOrEmpty(token)) { Row(token, "Resource", value, path); }
            else { token = Other(value, "name", "Name", path); }
            work.Cover(from, to, token);
        }

        // 'Microsoft.Compute/disks/<name>'. The tool's own type paths and an action
        // ('Microsoft.Compute/disks/read') hold no name.
        private void MaskTypePath(Work work, int start, int end)
        {
            string text = work.Text, view = work.View;
            while (end > start && (view[end - 1] == '.' || view[end - 1] == ':')) { end--; }
            string body = text.Substring(start, end - start);
            bool noName = toolTypes.Contains(body) || Verb.IsMatch(body);
            string before = "";
            for (int number = 0, from = start; from <= end; number++)
            {
                int to = from < end ? view.IndexOf('/', from, end - from) : -1;
                if (to < 0) { to = end; }
                string value = text.Substring(from, to - from);
                if (number == 40) { if (from < end) { work.Cover(from, end, Other(text.Substring(from, end - from), "name", "Name")); } return; }
                Known known;
                Span exact = work.Exact(from, to);
                if (value.Length == 0) { }
                else if (noName || number < 2 || number % 2 == 1 || Leave(value) || typeWords.Contains(value) || stay.Contains(value)) { work.KeepWord(from, to); }
                else if (FixedAfter.Contains(before) && (IsRegion(value) || work.AllFree(from, to))) { work.Keep(from, to); }
                else if (exact != null && exact.Id != null) { exact.Token = TokenOf(exact.Id); }
                else if (resources.ByName.TryGetValue(value, out known)) { work.Cover(from, to, null).Name = known; }
                else if (exact == null) { work.Cover(from, to, Other(value, BareId.IsMatch(value) ? "id" : "name", BareId.IsMatch(value) ? "Other id" : "Name")); }
                before = value;
                from = to + 1;
            }
        }

        private void MaskHost(Work work, int start, int end)
        {
            if (work.Exact(start, end) != null) { return; }
            string host = work.Text.Substring(start, end - start);
            if (toolHosts.Contains(host) || host.EndsWith(".metrics.monitor.azure.com", StringComparison.OrdinalIgnoreCase)) { work.Keep(start, end); return; }
            work.Cover(start, end, Other(host, "host", "Host"));
        }

        // A known name that is also a plain word, where a name stands.
        private void PlainNames(Work work)
        {
            string text = work.Text;
            foreach (Match m in Word.Matches(work.View))
            {
                string word = m.Value.TrimEnd('.', '-');
                Known known;
                if (word.Length == 0 || !((names.ByName.TryGetValue(word, out known) && known.Plain) || (resources.ByName.TryGetValue(word, out known) && known.Plain) || (earlier.ByName.TryGetValue(word, out known) && known.Plain))) { continue; }
                if (NamePlace(text, m.Index, m.Index + word.Length, word)) { work.Cover(m.Index, m.Index + word.Length, null).Name = known; }
            }
        }

        // A name that is also a word of the tool's own lines or a region, or too short to stand
        // out, or a number.
        private bool IsPlain(string name)
        {
            if (string.IsNullOrEmpty(name) || name.Length < 2 || toolWords.Contains(name) || typeWords.Contains(name) || IsRegion(name)) { return true; }
            foreach (char c in name) { if (c > '\u007F') { return false; } }
            return name.Length == 2 || (!HasLetter(name) && OneWord.IsMatch(name));
        }

        private static bool HasLetter(string name)
        {
            foreach (char c in name) { if (char.IsLetter(c)) { return true; } }
            return false;
        }

        // Whether a name that is a plain word stands where a name stands. Elsewhere the word is
        // the tool's, and the line would say something else with a token in its place.
        private static bool NamePlace(string text, int start, int end, string name)
        {
            if (IdAfter.IsMatch(text, end)) { return true; }
            bool region = IsRegion(name);
            char before = start > 0 ? text[start - 1] : '\0', after = end < text.Length ? text[end] : '\0';
            if (!region && (before == '\'' || before == '"') && before == after) { return true; }
            if (before == '/' || before == '\\')
            {
                // Inside a path, not a word pair such as 'start/stop'.
                int slashes = 1;
                for (int i = start - 2; i >= 0 && start - i < 2048 && slashes < 2 && !char.IsWhiteSpace(text[i]); i--) { if (text[i] == '/' || text[i] == '\\') { slashes++; } }
                for (int i = end; i < text.Length && i - end < 2048 && slashes < 2 && !char.IsWhiteSpace(text[i]); i++) { if (text[i] == '/' || text[i] == '\\') { slashes++; } }
                return !region && slashes > 1;
            }
            string next = text.Substring(end, Math.Min(64, text.Length - end));
            if (!HasLetter(name)) { return false; }
            int back = Math.Max(0, start - 48);
            string behind = text.Substring(back, start - back);
            if (back > 0) { behind = "." + behind; }
            return (SubscriptionBefore.IsMatch(behind) && SubscriptionAfter.IsMatch(next)) || (!region && ((ForBefore.IsMatch(behind) && ForAfter.IsMatch(next)) || (ListBefore.IsMatch(behind) && ListAfter.IsMatch(next))));
        }

        // ---- The transcripts ------------------------------------------------------

        // A line for the screen: gives the text to print, and adds it to every open transcript.
        // It can be called from any thread, also when no PowerShell command can run.
        public string Line(string text) { return Part(text, true); }

        public string Part(string text, bool newLine)
        {
            string masked = Protect(text);
            Record(masked, newLine);
            return masked;
        }

        // Each line is on disk before the next one is taken.
        private void Record(string text, bool newLine)
        {
            lock (gate)
            {
                foreach (StreamWriter transcript in transcripts)
                {
                    try
                    {
                        transcript.Write(text);
                        if (newLine) { transcript.Write(Environment.NewLine); }
                        transcript.Flush();
                    }
                    catch (IOException) { }
                    catch (ObjectDisposedException) { }
                }
            }
        }

        // The first and last lines are those of Start-Transcript -UseMinimalHeader.
        public void OpenTranscript(string path)
        {
            lock (gate)
            {
                FileStream file = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
                StreamWriter transcript = new StreamWriter(file, new UTF8Encoding(false));
                Frame(transcript, "PowerShell transcript start", "Start time: ");
                transcripts.Add(transcript);
                transcriptPaths.Add(path);
            }
        }

        // How many transcripts are open.
        public int Transcripts { get { lock (gate) { return transcripts.Count; } } }

        // The path of the transcript opened first, the run's own. Null when none is open.
        public string TranscriptPath { get { lock (gate) { return transcriptPaths.Count > 0 ? transcriptPaths[0] : null; } } }

        // Closes the transcript opened last and gives its path. Null when none is open.
        public string CloseTranscript()
        {
            lock (gate)
            {
                int last = transcripts.Count - 1;
                if (last < 0) { return null; }
                StreamWriter transcript = transcripts[last];
                string path = transcriptPaths[last];
                transcripts.RemoveAt(last);
                transcriptPaths.RemoveAt(last);
                try { Frame(transcript, "PowerShell transcript end", "End time: "); transcript.Dispose(); }
                catch (IOException) { }
                return path;
            }
        }

        private static void Frame(StreamWriter transcript, string title, string time)
        {
            string stars = new string('*', 22);
            foreach (string line in new string[] { stars, title, time + DateTime.Now.ToString("yyyyMMddHHmmss", System.Globalization.CultureInfo.InvariantCulture), stars }) { transcript.Write(line + Environment.NewLine); }
            transcript.Flush();
        }
    }
}
'@

# Loads the filter's type once in this process. Throws when it cannot be loaded.
function Initialize-RdaMaskedScreenType
{
    if (-not ('RdaMaskedScreen.ScreenV1' -as [type])) { Add-Type -TypeDefinition $script:MaskedScreenTypeSource -ErrorAction Stop }
}

# The words, web hosts and Azure resource types that the tool's own texts hold,
# read from the string literals of its scripts: { Words; Hosts; Types }. A name
# that is one of these words is masked only where a name stands, and these hosts
# and types are not a customer's.
function Get-RdaToolText
{
    param([Parameter(Mandatory = $true)][string]$ToolFolder)
    $Comparer = [System.StringComparer]::OrdinalIgnoreCase
    $Words = [System.Collections.Generic.HashSet[string]]::new($Comparer)
    $Hosts = [System.Collections.Generic.HashSet[string]]::new($Comparer)
    $Types = [System.Collections.Generic.HashSet[string]]::new($Comparer)
    $Files = @(Get-ChildItem -LiteralPath $ToolFolder -Filter '*.ps1' -File)
    foreach ($Folder in 'Functions', 'Extension', 'Services')
    {
        $Files += @(Get-ChildItem -LiteralPath (Join-Path $ToolFolder $Folder) -Filter '*.ps1' -File -Recurse -ErrorAction SilentlyContinue)
    }
    foreach ($File in $Files)
    {
        $Tokens = $null; $Problems = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($File.FullName, [ref]$Tokens, [ref]$Problems)
        foreach ($Token in $Tokens)
        {
            if ($Token -isnot [System.Management.Automation.Language.StringToken]) { continue }
            $Text = $Token.Value
            foreach ($Match in [regex]::Matches($Text, '(?i)\bmicrosoft\.[\w.]+(?:/\w+)+')) { [void]$Types.Add($Match.Value) }
            foreach ($Match in [regex]::Matches($Text, 'https?://([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)')) { [void]$Hosts.Add($Match.Groups[1].Value) }
            foreach ($Match in [regex]::Matches($Text, '[A-Za-z][A-Za-z]+')) { [void]$Words.Add($Match.Value) }
        }
    }
    return [pscustomobject]@{ Words = [string[]]@($Words); Hosts = [string[]]@($Hosts); Types = [string[]]@($Types) }
}

# Starts the masked screen of this run and returns nothing. From here on every
# line the run prints holds tokens. A run that a masked run starts in the same
# process (ResourceInventory.ps1 under the wrapper) uses the one that is there.
# Throws when the filter cannot be loaded.
#
# $ErrorView: PowerShell shows an error record that no command prints (one the
# script did not catch) with its own view, past every print command. The view
# 'DetailedView' takes its text from Get-Error, which is replaced below.
function Start-RdaMaskedScreen
{
    param([Parameter(Mandatory = $true)][string]$ToolFolder, [string[]]$KeepPath = @())
    Initialize-RdaMaskedScreenType
    $Text = Get-RdaToolText -ToolFolder $ToolFolder
    $script:RdaMaskedScreen = [RdaMaskedScreen.ScreenV1]::new([string]$HOME, [string[]]@(@($ToolFolder) + $KeepPath), $Text.Words, $Text.Hosts, $Text.Types)
    $script:ErrorView = 'DetailedView'
    Enable-RdaMaskedCommand
}

# Whether a -Obfuscate run with this run id has written its names file: its records
# hold their reasons with tokens then. Asked before the run opens the file itself.
function Test-RdaPrivateName
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot, [AllowNull()][AllowEmptyString()][string]$RunId)
    $Key = ([string]$RunId -replace '[^0-9a-fA-F]', '').ToLowerInvariant()
    return ($Key.Length -ge 8 -and (Test-Path -LiteralPath (Join-Path $InventoryRoot ('PrivateNames_{0}.csv' -f $Key.Substring(0, 8))) -PathType Leaf))
}

# The retry-list entries ({ Reason }) that a -Obfuscate run without a names file
# left behind: an earlier version of the tool kept each reason as Azure gave it,
# and no list of this run holds the names in it. So a -Obfuscate run that goes on
# with them says where the reason is instead.
function Clear-RdaStoredReason
{
    param([AllowNull()][object[]]$Entries = @())
    foreach ($Entry in @($Entries | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Reason'] -and -not [string]::IsNullOrEmpty([string]$_.Reason) })) { $Entry.Reason = 'the reason is in the logs of the run that failed' }
}

# The lines of a log file on their way to it, with tokens for their real names and
# ids; in a run without -Obfuscate they pass as they are.
function ConvertTo-RdaMaskedLine
{
    param([Parameter(ValueFromPipeline = $true)][AllowNull()][object]$InputObject)
    process
    {
        $Screen = Get-RdaMaskedScreen
        if ($null -eq $Screen -or $null -eq $InputObject) { return $InputObject }
        return $Screen.Protect([string]$InputObject)
    }
}

# A line that a part of the tool prints without Write-Host, such as the lines
# after Ctrl+C: gives the text to print. In a -Obfuscate run the text holds
# tokens and is added to the run's transcript; in any other run it is the text
# as it is. The same without a PowerShell command: the Line method of what
# Get-RdaMaskedScreen gives, which any thread can call.
function Global:Get-RdaScreenLine
{
    param([AllowNull()][AllowEmptyString()][string]$Text)
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return $Text }
    return $Screen.Line($Text)
}

# Says how many lines the filter failed on, once for each, and once when real names
# could not be saved, after a last try: at the end of the run, before its transcript closes. Nothing
# when there are none. A stream says nothing: the run that started it counts them.
function Global:Write-RdaMaskFaultCount
{
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen -or $Screen.HandsOver) { return }
    if ($Screen.Failed -gt $Screen.FailedTold)
    {
        $Count = $Screen.Failed - $Screen.FailedTold
        $Screen.FailedTold = $Screen.Failed
        Write-Host ('WARNING: {0} line(s) of this run could not be masked and are left out of the screen and the logs.' -f $Count) -ForegroundColor Yellow
    }
    $Screen.SaveNames()
    if ($Screen.Unsaved -and -not $Screen.UnsavedTold)
    {
        $Screen.UnsavedTold = $true
        Write-Host ('WARNING: some tokens of this run lead back to no name: their real names could not be written to {0}.' -f $Screen.NamesPath) -ForegroundColor Yellow
    }
}

# What a stream's summary says of its own masked screen, for the count above: how
# many lines it left out, and whether real names could not be saved, after a last
# try. $null in a run without -Obfuscate.
function Get-RdaMaskTotal
{
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return }
    $Screen.SaveNames()
    return [pscustomobject]@{ LeftOut = $Screen.Failed; Unsaved = $Screen.Unsaved }
}

# Adds what a stream's summary says there to this run's count.
function Add-RdaStreamMaskTotal
{
    param([AllowNull()][object]$Summary)
    $Screen = Get-RdaMaskedScreen
    $Total = if ($null -ne $Screen -and $null -ne $Summary -and $null -ne $Summary.PSObject.Properties['Masked']) { $Summary.Masked } else { $null }
    if ($null -eq $Total -or $null -eq $Total.PSObject.Properties['LeftOut'] -or $null -eq $Total.PSObject.Properties['Unsaved']) { return }
    $Screen.Take($(if ($Total.LeftOut -is [long] -or $Total.LeftOut -is [int]) { [int][math]::Min(1000000, $Total.LeftOut) } else { 0 }), ($Total.Unsaved -eq $true))
}

# Puts the run's print commands in the scope of the running script, where they
# are found before PowerShell's own; they end with the script. Each masks its
# text, adds it to the transcripts and calls PowerShell's own command, so
# colours, streams and preferences work as before.
function Enable-RdaMaskedCommand
{
    $Blocks = @{
        'Write-Host'       = {
            [CmdletBinding()]
            param(
                [Parameter(Position = 0, ValueFromPipeline = $true, ValueFromRemainingArguments = $true)][Alias('Msg', 'Message')][object]$Object,
                [switch]$NoNewline,
                [object]$Separator = ' ',
                [System.ConsoleColor]$ForegroundColor,
                [System.ConsoleColor]$BackgroundColor
            )
            process
            {
                $Screen = Get-RdaMaskedScreen
                if ($null -ne $Screen)
                {
                    $Text = try { if ($Object -is [string]) { $Object } else { @($Object | ForEach-Object { [string]$_ }) -join [string]$Separator } } catch { $Screen.Fault() }
                    $PSBoundParameters['Object'] = $Screen.Part($Text, -not $NoNewline)
                }
                Microsoft.PowerShell.Utility\Write-Host @PSBoundParameters
            }
        }
        'Write-Warning'    = {
            [CmdletBinding()]
            param([Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true)][Alias('Msg')][AllowEmptyString()][string]$Message)
            process
            {
                $Screen = Get-RdaMaskedScreen
                if ($null -ne $Screen)
                {
                    $PSBoundParameters['Message'] = $Screen.Protect($Message)
                    if ([string]$WarningPreference -in 'Continue', 'Inquire', 'Stop') { $null = $Screen.Line('WARNING: ' + $PSBoundParameters['Message']) }
                }
                Microsoft.PowerShell.Utility\Write-Warning @PSBoundParameters
            }
        }
        'Write-Verbose'    = {
            [CmdletBinding()]
            param([Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true)][Alias('Msg')][AllowEmptyString()][string]$Message)
            process
            {
                $Screen = Get-RdaMaskedScreen
                if ($null -ne $Screen)
                {
                    $PSBoundParameters['Message'] = $Screen.Protect($Message)
                    if ([string]$VerbosePreference -in 'Continue', 'Inquire', 'Stop') { $null = $Screen.Line('VERBOSE: ' + $PSBoundParameters['Message']) }
                }
                Microsoft.PowerShell.Utility\Write-Verbose @PSBoundParameters
            }
        }
        'Write-Debug'      = {
            [CmdletBinding()]
            param([Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true)][Alias('Msg')][AllowEmptyString()][string]$Message)
            process
            {
                $Screen = Get-RdaMaskedScreen
                if ($null -ne $Screen)
                {
                    $PSBoundParameters['Message'] = $Screen.Protect($Message)
                    if ([string]$DebugPreference -in 'Continue', 'Inquire', 'Stop') { $null = $Screen.Line('DEBUG: ' + $PSBoundParameters['Message']) }
                }
                Microsoft.PowerShell.Utility\Write-Debug @PSBoundParameters
            }
        }
        'Write-Error'      = {
            [CmdletBinding()]
            param(
                [Parameter(Position = 0, ValueFromPipeline = $true)][Alias('Msg')][AllowNull()][AllowEmptyString()][string]$Message,
                [System.Exception]$Exception,
                [System.Management.Automation.ErrorRecord]$ErrorRecord,
                [System.Management.Automation.ErrorCategory]$Category,
                [string]$ErrorId,
                [object]$TargetObject,
                [string]$RecommendedAction
            )
            process
            {
                $Screen = Get-RdaMaskedScreen
                if ($null -ne $Screen)
                {
                    # The record itself holds the real text, so a new one with the masked text is written.
                    $Text = if ($null -ne $ErrorRecord) { [string]$ErrorRecord } elseif ($PSBoundParameters.ContainsKey('Message')) { $Message } elseif ($null -ne $Exception) { $Exception.Message } else { '' }
                    if ($null -ne $ErrorRecord -and -not $PSBoundParameters.ContainsKey('Category')) { $PSBoundParameters['Category'] = $ErrorRecord.CategoryInfo.Category }
                    foreach ($Name in 'Exception', 'ErrorRecord', 'TargetObject') { [void]$PSBoundParameters.Remove($Name) }
                    # Shown, and added to the transcripts, through Get-Error below. .NET puts the
                    # address of a proxy, with its user and password, in the text of an error.
                    $PSBoundParameters['Message'] = $Screen.Protect((Hide-RdaProxySignIn -Text $Text))
                }
                Microsoft.PowerShell.Utility\Write-Error @PSBoundParameters
            }
        }
        'Write-Progress'   = {
            [CmdletBinding()]
            param(
                [Parameter(Position = 0)][string]$Activity,
                [Parameter(Position = 1)][string]$Status,
                [Parameter(Position = 2)][int]$Id,
                [int]$PercentComplete,
                [int]$SecondsRemaining,
                [string]$CurrentOperation,
                [int]$ParentId,
                [switch]$Completed,
                [int]$SourceId
            )
            $Screen = Get-RdaMaskedScreen
            if ($null -ne $Screen)
            {
                foreach ($Name in 'Activity', 'Status', 'CurrentOperation') { if ($PSBoundParameters.ContainsKey($Name)) { $PSBoundParameters[$Name] = $Screen.Protect($PSBoundParameters[$Name]) } }
            }
            Microsoft.PowerShell.Utility\Write-Progress @PSBoundParameters
        }
        'Read-Host'        = {
            [CmdletBinding()]
            param([Parameter(Position = 0, ValueFromRemainingArguments = $true)][object]$Prompt, [switch]$AsSecureString, [switch]$MaskInput)
            $Screen = Get-RdaMaskedScreen
            $Shown = ''
            if ($null -ne $Screen -and $PSBoundParameters.ContainsKey('Prompt'))
            {
                $Shown = $Screen.Protect((@($Prompt | ForEach-Object { [string]$_ }) -join ' '))
                $PSBoundParameters['Prompt'] = $Shown
            }
            $Answer = Microsoft.PowerShell.Utility\Read-Host @PSBoundParameters
            if ($null -ne $Screen) { $null = $Screen.Line(('{0}: {1}' -f $Shown, $(if ($AsSecureString -or $MaskInput) { '****' } else { [string]$Answer }))) }
            return $Answer
        }
        # PowerShell's error view calls it with no argument for the error it shows ($_).
        'Get-Error'        = {
            $Screen = Get-RdaMaskedScreen
            if ($null -eq $Screen) { return (Microsoft.PowerShell.Utility\Get-Error @args) }
            $Record = if ($null -ne $_) { $_ } elseif ($Global:Error.Count -gt 0) { $Global:Error[0] } else { return }
            $Text = try
            {
                $Call = $Record.InvocationInfo
                $Name = if ($null -ne $Call -and $null -ne $Call.MyCommand -and $Call.MyCommand.Name) { [string]$Call.MyCommand.Name } else { [string]$Record.CategoryInfo.Reason }
                $Place = if ($null -ne $Call -and $Call.ScriptName -and $Call.ScriptName -notlike '*MaskedScreen.Functions.ps1') { ' ({0}, line {1})' -f (Split-Path -Path $Call.ScriptName -Leaf), $Call.ScriptLineNumber } else { '' }
                '{0}: {1}{2}' -f $Name, [string]$Record, $Place
            }
            catch { $Screen.Fault() }
            return $Screen.Line((Hide-RdaProxySignIn -Text $Text))
        }
        # PowerShell's own transcript also holds each error a script caught, with its real
        # text, so a masked run writes the file itself: the same first and last lines, and
        # between them what the screen shows.
        'Start-Transcript' = {
            [CmdletBinding()]
            param(
                [Parameter(Position = 0)][string]$Path,
                [Alias('PSPath')][string]$LiteralPath,
                [switch]$Append, [switch]$Force, [switch]$NoClobber, [switch]$IncludeInvocationHeader, [switch]$UseMinimalHeader
            )
            $Screen = Get-RdaMaskedScreen
            if ($null -eq $Screen) { return (Microsoft.PowerShell.Host\Start-Transcript @PSBoundParameters) }
            $File = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($(if ($LiteralPath) { $LiteralPath } else { $Path }))
            $Screen.OpenTranscript($File)
            return ('Transcript started, output file is {0}' -f $Screen.Protect($File))
        }
        'Stop-Transcript'  = {
            $Screen = Get-RdaMaskedScreen
            if ($null -eq $Screen -or $Screen.Transcripts -eq 0) { return (Microsoft.PowerShell.Host\Stop-Transcript) }
            # The end of the run's own transcript is the end of the run.
            if ($Screen.Transcripts -eq 1)
            {
                # A run that stopped before it knew its run id has shown tokens no file holds yet.
                if ($Screen.RowsWaiting -and [string]::IsNullOrEmpty($Screen.NamesPath))
                {
                    try { $null = Open-RdaPrivateName -InventoryRoot (Split-Path -Path $Screen.TranscriptPath -Parent) }
                    catch { Write-Verbose ('The names file could not be made: {0}' -f $_.Exception.Message) }
                }
                Write-RdaMaskFaultCount
            }
            return ('Transcript stopped, output file is {0}' -f $Screen.Protect($Screen.CloseTranscript()))
        }
    }
    foreach ($Name in $Blocks.Keys) { Set-Item -LiteralPath ('Function:script:' + $Name) -Value $Blocks[$Name] }
}

# Prints what comes down the pipeline from a part of the run that prints past the
# commands above: the output of a stream (Receive-Job) with its streams merged
# (*>&1), or a cmdlet with its warnings merged (3>&1). -PassThru hands on what is
# not a line for the screen, the cmdlet's own answer. -FromJob: Receive-Job has
# printed a Write-Host line of the stream itself, which masked it, so that line
# only goes to the transcript here. It prints a warning too, but never hands it
# on, so Add-RdaJobWarning adds those.
function Write-RdaRelayed
{
    param([Parameter(ValueFromPipeline = $true)][AllowNull()][object]$InputObject, [switch]$PassThru, [switch]$FromJob)
    process
    {
        if ($null -eq $InputObject) { return }
        if ($InputObject -is [System.Management.Automation.InformationRecord] -or $InputObject.PSObject.TypeNames -contains 'Deserialized.System.Management.Automation.InformationRecord')
        {
            $Data = $InputObject.MessageData
            if ($null -eq $Data) { return }
            if ($null -eq $Data.PSObject.Properties['NoNewLine']) { Write-Host ([string]$Data); return }
            if ($FromJob)
            {
                $Screen = Get-RdaMaskedScreen
                if ($null -ne $Screen) { $null = $Screen.Part([string]$Data.Message, -not $Data.NoNewLine) }
                return
            }
            $Colours = @{ NoNewline = [bool]$Data.NoNewLine }
            foreach ($Name in 'ForegroundColor', 'BackgroundColor')
            {
                $Colour = [string]$Data.$Name -as [System.ConsoleColor]
                if ($null -ne $Colour) { $Colours[$Name] = $Colour }
            }
            Write-Host ([string]$Data.Message) @Colours
        }
        elseif ($InputObject -is [System.Management.Automation.WarningRecord]) { Write-Warning $InputObject.Message }
        elseif ($InputObject -is [System.Management.Automation.VerboseRecord]) { Write-Verbose $InputObject.Message }
        elseif ($InputObject -is [System.Management.Automation.DebugRecord]) { Write-Debug $InputObject.Message }
        elseif ($InputObject -is [System.Management.Automation.ErrorRecord]) { Write-Error -Message ([string]$InputObject) -ErrorAction Continue }
        elseif ($PassThru) { $InputObject }
        else { Write-Host ((($InputObject | Out-String) -replace '\r?\n\z', '')) }
    }
}

# Adds the warnings of these background jobs to the transcript, each one once.
# Called before each Receive-Job, so none is missed.
function Add-RdaJobWarning
{
    param([AllowNull()][object[]]$Jobs = @())
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return }
    foreach ($Child in @($Jobs | Where-Object { $null -ne $_ } | ForEach-Object { $_.ChildJobs }))
    {
        foreach ($Record in $Child.Warning.ReadAll()) { $null = $Screen.Line('WARNING: ' + $Record.Message) }
    }
}

# =============================================================================
# The names file: InventoryReports/PrivateNames_<run>.csv
#
# One row for each token this run has printed or logged (Token, Kind, Name, Id),
# written before the line that shows the token. It holds the real names, so it
# stays on this machine, as the ObfuscationDictionary_*.json files do, and is
# kept after the run: it is the only way back from a token in a log.
# =============================================================================

# The functions that make a file only its owner can read, for a direct run of
# ResourceInventory.ps1, which does not load the file that defines them.
function Get-RdaOwnerOnlyFileFunction
{
    $Tokens = $null; $Problems = $null
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'RunAllSubscriptions.Functions.ps1'), [ref]$Tokens, [ref]$Problems)
    $Names = 'New-OwnerOnlyFileSecurity', 'New-OwnerOnlyFile', 'Test-OwnerOnlyAccessList', 'Test-OwnerOnlyFile'
    $Found = @($Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Names -contains $Node.Name }, $false))
    return [scriptblock]::Create(@($Found | ForEach-Object { $_.Extent.Text }) -join "`n")
}

# The token of each of these subscriptions ({ Id }), by subscription id, for the
# summaries a masked run puts into its zip. Empty in a run without -Obfuscate.
function Get-RdaSubscriptionTokenMap
{
    param([AllowNull()][object[]]$Subscriptions = @())
    $Map = @{}
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return $Map }
    foreach ($Sub in $Subscriptions)
    {
        $Id = if ($null -ne $Sub) { [string]$Sub.Id } else { '' }
        $Token = if ($Id -ne '') { $Screen.TokenOf($Id) } else { $null }
        if (-not [string]::IsNullOrEmpty($Token)) { $Map[$Id] = $Token }
    }
    return $Map
}

# Opens this run's names file and says what the person must know: when it cannot
# be made (the run goes on, and nothing leads back from its tokens), when the file
# of a run that goes on cannot be written, and when other users of the machine may
# read it. Nothing in a run without -Obfuscate.
function Start-RdaPrivateName
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot, [AllowNull()][AllowEmptyString()][string]$RunId)
    if ($null -eq (Get-RdaMaskedScreen)) { return }
    if (-not (Get-Command -Name 'New-OwnerOnlyFile' -CommandType Function -ErrorAction Ignore)) { . (Get-RdaOwnerOnlyFileFunction) }
    try
    {
        $Names = Open-RdaPrivateName -InventoryRoot $InventoryRoot -RunId $RunId
        Write-Host ('Real names of the tokens: {0} (stays on this machine; do not share it)' -f $Names.Path) -ForegroundColor DarkGray
        $Problem = (Get-RdaMaskedScreen).NamesProblem
        if ($Problem) { Write-Host ('WARNING: the file with the real names cannot be written: {0}. The run goes on and shows tokens. It tries again until its end: close the file in other programs, and make it writable, or the tokens that are new in this run lead back to no name.' -f $Problem.TrimEnd('.')) -ForegroundColor Yellow }
        if (-not $Names.OwnerOnly) { Write-Host ('WARNING: other users of this machine may be able to read {0}. It holds the real names of this run.' -f $Names.Path) -ForegroundColor Yellow }
    }
    catch { Write-Host ('WARNING: the file with the real names of this run could not be made in {0}: {1}. The run goes on, but its tokens lead back to no name.' -f $InventoryRoot, $_.Exception.Message) -ForegroundColor Yellow }
}

# Makes a names file when it is not there, before a name is in it, and returns
# whether only its owner can read it (on Windows: the owner, the system and the
# administrators).
function New-RdaPrivateNameFile
{
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { New-OwnerOnlyFile -Path $Path }
    if (Test-OwnerOnlyFile -Path $Path) { return $true }
    if ($IsWindows) { return $false }
    # PowerShell 7.2 cannot make a file with its rights, so they are set here.
    try { & chmod 600 $Path 2>$null } catch { Write-Verbose ('chmod did not run: {0}' -f $_.Exception.Message) }
    return ([string](Get-Item -LiteralPath $Path -Force).UnixMode -ceq '-rw-------')
}

# Opens this run's names file. The name holds the start of the run id, which a run
# that goes on after a stop keeps, so that run goes on in the same file with the
# same tokens, and a new run never writes into the file of an unfinished one.
# Returns { Path; OwnerOnly }: OwnerOnly is $false when other users may read it.
function Open-RdaPrivateName
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot, [AllowNull()][AllowEmptyString()][string]$RunId)
    $Key = ([string]$RunId -replace '[^0-9a-fA-F]', '').ToLowerInvariant()
    if ($Key.Length -lt 8) { $Key = [guid]::NewGuid().ToString('N') }
    $Path = Join-Path $InventoryRoot ('PrivateNames_{0}.csv' -f $Key.Substring(0, 8))
    $OwnerOnly = New-RdaPrivateNameFile -Path $Path
    (Get-RdaMaskedScreen).OpenNames($Path)
    return [pscustomobject]@{ Path = $Path; OwnerOnly = $OwnerOnly }
}

# The start of the token of a subscription, 'nonprod_' or 'prod_', by its name: the
# rule of Get-ObfuscationPrefix in ResourceInventory.ps1, which the wrapper does
# not load. That script takes over the wrapper's tokens, so both write the same.
function Get-RdaTokenPrefix
{
    param([string]$Name)
    if ($Name -match '(?<![^\W_])(dev|test|qa|tst|development|non-prod|uat|nonprod|np|stg|staging|sandbox|sbx|demo|perf)(?![^\W_])' -or $Name -match '(^|[-_])([dts])[-_]') { return 'nonprod_' }
    return 'prod_'
}

# Gives the run's tenant its token: the one an earlier masked run on this machine
# gave it, so a run that goes on after a stop shows the same one, else a new one.
# Nothing in a run without -Obfuscate.
function Add-RdaMaskedTenant
{
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$TenantID, [Parameter(Mandatory = $true)][string]$InventoryRoot)
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen -or [string]::IsNullOrEmpty($TenantID)) { return }
    $Token = $Screen.TokenOf($TenantID)
    if ([string]::IsNullOrEmpty($Token)) { $Token = (Resolve-RdaTypedToken -Value $TenantID -InventoryRoot $InventoryRoot -Kind 'Tenant').Token }
    if ([string]::IsNullOrEmpty($Token)) { $Token = 'tenant_' + [guid]::NewGuid().ToString() }
    $Screen.AddTenant($TenantID, $Token)
}

# Gives each subscription its token before a line names it: the one the run's
# names file has, the one the person typed for it ($Typed, of
# Resolve-RdaTypedToken), or a new one. A name is needed: the start of the token
# comes from it. Nothing in a run without -Obfuscate.
function Add-RdaMaskedSubscription
{
    param([object[]]$Subscriptions = @(), [AllowNull()][object]$Typed)
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return }
    foreach ($Sub in @($Subscriptions | Where-Object { $null -ne $_ -and -not [string]::IsNullOrEmpty([string]$_.Id) }))
    {
        $Token = $Screen.TokenOf([string]$Sub.Id)
        if ([string]::IsNullOrEmpty($Token) -and $null -ne $Typed -and $Typed.IsToken -and [string]$Typed.Value -eq [string]$Sub.Id) { $Token = $Typed.Token }
        # One that was seen before its name was known has the token of a plain id: the id part stays.
        if ([string]::IsNullOrEmpty($Token) -or $Token -notmatch '^(?:prod|nonprod)_') { $Token = (Get-RdaTokenPrefix -Name ([string]$Sub.Name)) + $(if ([string]::IsNullOrEmpty($Token)) { [guid]::NewGuid().ToString() } else { $Token -replace '^.*_', '' }) }
        $Screen.AddSubscription([string]$Sub.Id, [string]$Sub.Name, $Token)
    }
}

# Makes the report and the screen use the same subscription tokens. $Lookup is the
# report's table (subscription id -> token) before its rows are masked: a token it
# holds came from -ObfuscationDictionary and wins, and it gets the screen's token
# for every other subscription. Nothing in a run without a masked screen.
function Sync-RdaMaskedSubscription
{
    param([Parameter(Mandatory = $true)][hashtable]$Lookup, [object[]]$Subscriptions = @())
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return }
    foreach ($Pair in $Screen.Subscriptions())
    {
        if (-not $Lookup.ContainsKey($Pair.Key)) { $Lookup[$Pair.Key] = $Pair.Value }
        elseif ([string]$Lookup[$Pair.Key] -cne $Pair.Value)
        {
            $Name = [string](@($Subscriptions | Where-Object { $null -ne $_ -and [string]$_.Id -eq $Pair.Key }) | Select-Object -First 1).Name
            $Screen.AddSubscription($Pair.Key, $Name, [string]$Lookup[$Pair.Key])
        }
    }
}

# Gives what a person typed as -ResourceGroup and -Appid its token before a line
# names it: the token that was typed for it, or a new one. Nothing in a run without
# -Obfuscate.
function Add-RdaMaskedTyped
{
    param([AllowNull()][AllowEmptyString()][string]$SubscriptionID, [AllowNull()][AllowEmptyString()][string]$ResourceGroup, [AllowNull()][AllowEmptyString()][string]$Appid, [AllowNull()][object]$TypedGroup, [AllowNull()][object]$TypedApp)
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return }
    if (-not [string]::IsNullOrEmpty($ResourceGroup))
    {
        # The report writes this token too, so it starts as a token of the report does.
        $Token = if ($null -ne $TypedGroup -and $TypedGroup.IsToken -and $TypedGroup.Token -match '^(?:prod|nonprod)_') { [string]$TypedGroup.Token } else { (Get-RdaTokenPrefix -Name $ResourceGroup) + [guid]::NewGuid().ToString() }
        $Screen.AddGroup([string]$SubscriptionID, $ResourceGroup, $Token)
    }
    if ([string]::IsNullOrEmpty($Appid)) { return }
    if ($null -ne $TypedApp -and $TypedApp.IsToken) { $Screen.AddId($Appid, [string]$TypedApp.Token) } else { $Screen.AddId($Appid) }
}

# The same as Sync-RdaMaskedSubscription for the group a person typed. $Lookup is
# the report's table (group name -> token).
function Sync-RdaMaskedGroup
{
    param([Parameter(Mandatory = $true)][hashtable]$Lookup, [AllowNull()][AllowEmptyString()][string]$SubscriptionID)
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return }
    foreach ($Pair in $Screen.TypedGroups())
    {
        if (-not $Lookup.ContainsKey($Pair.Key)) { $Lookup[$Pair.Key] = $Pair.Value }
        elseif ([string]$Lookup[$Pair.Key] -cne $Pair.Value) { $Screen.AddGroup([string]$SubscriptionID, $Pair.Key, [string]$Lookup[$Pair.Key]) }
    }
}

# The rows of a names file, also while another program has it open. When it cannot be
# read: none, and its name goes into $Unread.
function Read-RdaPrivateNameRow
{
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Unread)
    try
    {
        $File = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try { [System.IO.StreamReader]::new($File).ReadToEnd() | ConvertFrom-Csv -ErrorAction Stop } finally { $File.Dispose() }
    }
    catch { $Unread.Add((Split-Path -Path $Path -Leaf)) }
}

# Why a typed token cannot be used that no names file of the folder holds.
function Get-RdaUnknownTokenProblem
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot, [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Unread)
    $Text = 'it is a token of a masked run, and no PrivateNames_*.csv file in {0} holds it' -f $InventoryRoot
    if ($Unread.Count -gt 0) { $Text += ' ({0} could not be read)' -f ($Unread -join ', ') }
    return $Text
}

# The real name of a resource group a person typed as a token of a masked run: the
# answer of Resolve-RdaTypedToken. Only a text of the exact form of a token is
# looked up, and the row of the subscription of the run ($SubscriptionID) comes
# first. Such a text that no file holds is a problem: Azure would find no group
# with that name, and the report would be empty.
function Resolve-RdaTypedGroup
{
    param([AllowNull()][AllowEmptyString()][string]$Value, [AllowNull()][AllowEmptyString()][string]$SubscriptionID, [Parameter(Mandatory = $true)][string]$InventoryRoot)
    $Typed = ([string]$Value).Trim()
    $Answer = [pscustomobject]@{ Value = $Value; Token = $null; Name = ''; Known = $false; IsToken = $false; Problem = $null }
    if ($Typed -notmatch '^(?:prod|nonprod|name)_[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$') { return $Answer }
    $Unread = [System.Collections.Generic.List[string]]::new()
    $Found = @(foreach ($File in @(Get-ChildItem -LiteralPath $InventoryRoot -Filter 'PrivateNames_*.csv' -File -ErrorAction SilentlyContinue | Sort-Object -Property LastWriteTimeUtc -Descending))
        {
            $Rows = @(Read-RdaPrivateNameRow -Path $File.FullName -Unread $Unread)
            $Rows | Where-Object { $null -ne $_.PSObject.Properties['Token'] -and [string]$_.Token -eq $Typed -and [string]$_.Kind -in 'Resource group', 'Name' -and -not [string]::IsNullOrEmpty([string]$_.Name) }
        })
    $Own = @($Found | Where-Object { -not [string]::IsNullOrEmpty($SubscriptionID) -and ([string]$_.Id).StartsWith(('/subscriptions/{0}/' -f $SubscriptionID), [System.StringComparison]::OrdinalIgnoreCase) })
    $Row = @($Own + $Found)[0]
    if ($null -eq $Row) { $Answer.Problem = Get-RdaUnknownTokenProblem -InventoryRoot $InventoryRoot -Unread $Unread; return $Answer }
    # The rule of the -ResourceGroup parameter.
    if ([string]$Row.Name -notmatch '^[\p{L}\p{Nd}_.()-]{1,90}(?<!\.)\z') { $Answer.Problem = 'the name behind this token has signs that -ResourceGroup does not take'; return $Answer }
    $Answer.Value = [string]$Row.Name
    $Answer.Name = [string]$Row.Name
    $Answer.Token = [string]$Row.Token
    $Answer.Known = $true
    $Answer.IsToken = $true
    return $Answer
}

# The real value of a tenant or subscription a person typed as a token of a masked
# run, looked up in the PrivateNames_*.csv files of $InventoryRoot. Returns
# { Value; Token; Name; Known; IsToken; Problem }: Value is the text to use (the typed
# text when it is no token of these files), Token and Name the token and the name of
# that value, Known whether it was found (a real id that a file holds is found too),
# IsToken whether the typed text was the token, Problem why it cannot be used.
# A text such as 'prod_<id>' is never an Azure id, so one that no file holds is a
# problem; a plain id that no file holds has the form of a real one and is used.
function Resolve-RdaTypedToken
{
    param([AllowNull()][AllowEmptyString()][string]$Value, [Parameter(Mandatory = $true)][string]$InventoryRoot, [string[]]$Kind = @('Subscription', 'Other id'))
    $Guid = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    $Typed = ([string]$Value).Trim()
    $Answer = [pscustomobject]@{ Value = $Value; Token = $null; Name = ''; Known = $false; IsToken = $false; Problem = $null }
    if ($Typed -notmatch ('^(?:[a-z]+_)*' + $Guid + '$')) { return $Answer }
    $Unread = [System.Collections.Generic.List[string]]::new()
    foreach ($File in @(Get-ChildItem -LiteralPath $InventoryRoot -Filter 'PrivateNames_*.csv' -File -ErrorAction SilentlyContinue | Sort-Object -Property LastWriteTimeUtc -Descending))
    {
        $Rows = @(Read-RdaPrivateNameRow -Path $File.FullName -Unread $Unread)
        foreach ($Row in $Rows)
        {
            if ($null -eq $Row.PSObject.Properties['Token'] -or $Kind -notcontains [string]$Row.Kind) { continue }
            if ([string]$Row.Token -ne $Typed -and ([string]$Row.Token -replace '^.*_', '') -ne $Typed -and [string]$Row.Id -ne $Typed) { continue }
            $Answer.Token = [string]$Row.Token
            $Answer.Name = [string]$Row.Name
            $Answer.Value = if ([string]::IsNullOrEmpty([string]$Row.Id)) { [string]$Row.Name } else { [string]$Row.Id }
            $Answer.Known = $true
            $Answer.IsToken = [string]$Row.Id -ne $Typed
            # A run that named an id before it knew its name has a row for each.
            if ($Answer.Name -ne '') { return $Answer }
        }
        if ($Answer.Known) { return $Answer }
    }
    if ($Typed -match '_') { $Answer.Problem = Get-RdaUnknownTokenProblem -InventoryRoot $InventoryRoot -Unread $Unread }
    return $Answer
}

# Prints, for a typed id that no names file holds and that Azure refused, that it
# may be a token of a run on another machine. Nothing when that cannot be so.
function Write-RdaTypedTokenLine
{
    param([Parameter(Mandatory = $true)][string]$Parameter, [Parameter(Mandatory = $true)][object]$Typed, [bool]$Obfuscate, [Parameter(Mandatory = $true)][string]$InventoryRoot)
    if ($Typed.Known -or [string]$Typed.Value -notmatch '^\s*[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\s*$') { return $null }
    if (-not $Obfuscate -and @(Get-ChildItem -LiteralPath $InventoryRoot -Filter 'PrivateNames_*.csv' -File -ErrorAction SilentlyContinue).Count -eq 0) { return $null }
    Write-Host ('  The id given to {0} is in no PrivateNames_*.csv file in {1}. If you took it from the screen or a log of a run with -Obfuscate, it is a token of that run, not an Azure id: look it up on the machine of that run, or pass the real id.' -f $Parameter, $InventoryRoot) -ForegroundColor Yellow
}

# The command that finds the real name of a token, for the end of a run. It works
# as printed in PowerShell on Windows, Linux and macOS. $null when no names file
# was made.
function Get-RdaFindNameLine
{
    param([Parameter(Mandatory = $true)][string]$Token)
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen -or [string]::IsNullOrEmpty($Screen.NamesPath)) { return $null }
    $Path = $Screen.Protect([string]$Screen.NamesPath)
    # '~' is the home folder only outside quotes, so the rest of the path is quoted after it.
    if ($Path -match '^~[/\\]') { $Shown = if ($Path -match '^[~\w./\\:-]+$') { $Path } else { "~{0}'{1}'" -f $Path.Substring(1, 1), $Path.Substring(2).Replace("'", "''") } }
    else { $Shown = "'{0}'" -f $Path.Replace("'", "''") }
    return ("To see which subscription a token is: Import-Csv {0} | Where-Object Token -like '*{1}*'" -f $Shown, ($Token -replace '^.*_', '').Substring(0, 8))
}
