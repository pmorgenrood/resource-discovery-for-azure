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
            public int Offset;
            // The other subscriptions or resources that have this name too.
            public List<Known> Others;
        }

        // Known names: single words, and names with other signs in them by their first word.
        private sealed class NameTable
        {
            public readonly Dictionary<string, Known> Words = new Dictionary<string, Known>(StringComparer.OrdinalIgnoreCase);
            public readonly Dictionary<string, List<Known>> Phrases = new Dictionary<string, List<Known>>(StringComparer.OrdinalIgnoreCase);

            public void Add(string name, string token, string kind, string id)
            {
                if (string.IsNullOrWhiteSpace(name)) { return; }
                Known known = new Known { Token = token, Kind = kind, Name = name, Id = id };
                Known same;
                if (OneWord.IsMatch(name)) { if (Words.TryGetValue(name, out same)) { Join(same, known); } else { Words[name] = known; } return; }
                Match first = Word.Match(name);
                if (!first.Success) { return; }
                string key = first.Value.TrimEnd('.', '-');
                known.Offset = first.Index;
                List<Known> list;
                if (!Phrases.TryGetValue(key, out list)) { list = new List<Known>(); Phrases[key] = list; }
                foreach (Known have in list) { if (have.Name.Equals(name, StringComparison.OrdinalIgnoreCase)) { Join(have, known); return; } }
                // The longest name first, so 'Contoso Retail EU' is not read as 'Contoso Retail'.
                int at = 0;
                while (at < list.Count && list[at].Name.Length >= name.Length) { at++; }
                list.Insert(at, known);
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

        private const string Guid36 = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}";
        private const string TokenStart = "(?:prod|nonprod|tenant|id|name|user|host)_(?:mc_|databricks_|aks_|vmss_)?";

        private static Regex Make(string pattern) { return new Regex(pattern, RegexOptions.CultureInvariant, TimeSpan.FromSeconds(10)); }

        private static readonly Regex Word = Make(@"\w[\w.\-]*");
        private static readonly Regex OneWord = Make(@"^\w(?:[\w.\-]*\w)?$");
        private static readonly Regex Token = Make("^" + TokenStart + Guid36 + "$");
        private static readonly Regex BareId = Make("^" + Guid36 + "$");
        private static readonly Regex AzureId = Make(@"(?i)/subscriptions/[^\s'""<>|,;?&#\\]+");
        private static readonly Regex TypePath = Make(@"(?i)\bmicrosoft\.[\w.]+(?:/[^\s'""<>|,;()?&#\\/]+)+");
        private static readonly Regex Verb = Make(@"(?i)/(?:read|write|delete|action)$");
        private static readonly Regex AnyId = Make(@"(?<![0-9a-zA-Z-])(?<!(?<![0-9a-zA-Z])" + TokenStart + ")" + Guid36 + @"(?![0-9a-zA-Z-])");
        private static readonly Regex RequestId = Make(@"(?i)(?:request|correlation|trace|tracking|activity|operation)[ _-]?ids?['"":= ]*$");
        private static readonly Regex LogTag = Make(@"\[([0-9a-f]{8})\]");
        private static readonly Regex AzTenant = Make(@"(?i)(\b[a-z]+-Az[a-z]+\b[^'""\r\n|;]*?\s-Tenant(?:Id)?\s+)(?!['""]?[<$])(?:'[^'\r\n]+'|""[^""\r\n]+""|[^\s'"",;)]+)");
        private static readonly Regex AzSubscription = Make(@"(?i)(\b[a-z]+-Az[a-z]+\b[^'""\r\n|;]*?\s-Subscription(?:Id)?\s+)(?!['""]?[<$])(?:'[^'\r\n]+'|""[^""\r\n]+""|[^\s'"",;)]+)");
        private static readonly Regex Mail = Make(@"[\w.+%#\-]+@[\w\-]+(?:\.[\w\-]+)*\.[A-Za-z]{2,}(?![\w\-])");
        private static readonly Regex Host = Make(@"(?<![\w.@\-/\\])(?!(?i:system|microsoft|az)\.)\w[\w\-]*(?:\.[\w\-]+)*\.(?:com|net|org|io|cn|us|de|eu|uk|fr|nl|ch|biz|info|cloud|local|internal|corp|lan|example)(?![\w\-]|\.\w)");
        private static readonly Regex UrlHost = Make(@"(?i)(?<=\bhttps?://)[\w\-]+(?:\.[\w\-]+)+");
        private static readonly Regex Quoted = Make(@"(?i)(\b(?:group|resource|account|server|vault|database|workspace|disk|pool|cluster|machine|registry|namespace|plan|site|policy|assignment|user|named|name)(?: |""\s*:\s*))(['""])([^'""\r\n]{1,260})\2");
        private static readonly Regex OwnFile = Make(@"(?i)\.(?:ps1|psd1|psm1|json|csv|log|txt|zip|html|md)$");
        private static readonly Regex IdAfter = Make(@"\G \((?:" + TokenStart + ")?(" + Guid36 + ")");
        private static readonly Regex SubscriptionBefore = Make(@"(?i)\bsubscriptions?:? $");
        private static readonly Regex SubscriptionAfter = Make(@"^(?: \(| - |[.,:;)]|\s*$)");
        private static readonly Regex ForBefore = Make(@"\bfor $");
        private static readonly Regex ForAfter = Make("^:");
        private static readonly Regex ListBefore = Make(@"(?:^\s+(?:- )?|^- |: |\] |, | - |\()$");
        private static readonly Regex ListAfter = Make(@"^(?: - | \(|,|\)|\s*$)");
        private static readonly Regex HexOnly = Make(@"^[0-9a-fA-F._\-]+$");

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
        private readonly Dictionary<string, string> tags = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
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

        // The names file: one row for each token, on disk before the line that shows the token.
        private string namesPath;
        private long namesRead;
        private readonly List<string> waiting = new List<string>();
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
                if (kept.Length > 1) { keepPaths.Add(kept); }
            }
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

        public string NamesPath { get { return namesPath; } }

        // Whether a token was given that no names file holds yet.
        public bool RowsWaiting { get { lock (gate) { return waiting.Count > 0; } } }

        // ---- The names a run knows ------------------------------------------------

        public void AddTenant(string id, string token)
        {
            lock (gate)
            {
                ids[id] = token;
                stay.Add(IdPart(token));
                Row(token, "Tenant", "", id);
            }
        }

        // A subscription's id before its name is known. Its lines start with the first signs of the id.
        public void AddId(string id)
        {
            lock (gate) { if (id.Length >= 8 && !ids.ContainsKey(id)) { tags[id.Substring(0, 8)] = IdPart(Other(id, "id", "Other id")).Substring(0, 8); } }
        }

        public void AddSubscription(string id, string name, string token)
        {
            lock (gate)
            {
                ids[id] = token;
                if (id.Length >= 8) { tags[id.Substring(0, 8)] = IdPart(token).Substring(0, 8); }
                stay.Add(IdPart(token));
                subscriptions[id] = token;
                names.Add(name, token, "Subscription", id);
                if (!BareId.IsMatch(id)) { names.Add(id, token, "Subscription", id); }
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
                    if (name != "__none__") { groupsNow[name] = Convert.ToString(entry.Value); table.Add(name, groupsNow[name], "Resource group", groupIds.TryGetValue(name, out groupId) ? groupId : ""); }
                }
                foreach (KeyValuePair<string, string> entry in byId)
                {
                    int cut = entry.Key.TrimEnd('/').LastIndexOf('/');
                    string name = entry.Key.Substring(cut + 1);
                    if (!string.IsNullOrEmpty(entry.Value) && !typeWords.Contains(name)) { table.Add(name, entry.Value, "Resource", entry.Key); }
                }
                resources = table;
                groupTokens = groupsNow;
                resourceTokens = byId;
            }
        }

        // ---- The names file -------------------------------------------------------

        // Use this file from now on: its rows are read, so a run that goes on after a stop, and
        // each stream, keeps the tokens; the rows made so far are written to it.
        public void OpenNames(string path)
        {
            lock (gate)
            {
                namesPath = path;
                namesRead = 0;
                using (FileStream file = OpenNamesFile())
                {
                    if (file == null) { return; }
                    ReadRows(file);
                    WriteRows(file);
                }
            }
        }

        private FileStream OpenNamesFile()
        {
            if (namesPath == null) { return null; }
            // Another stream may hold the file for the moment it takes to write a row.
            for (int tries = 0; tries < 200; tries++)
            {
                try { return new FileStream(namesPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None); }
                catch (FileNotFoundException) { return null; }
                catch (IOException) { System.Threading.Thread.Sleep(5); }
                catch (UnauthorizedAccessException) { return null; }
            }
            return null;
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
            foreach (string line in Encoding.UTF8.GetString(bytes, 0, end).Split('\n'))
            {
                List<string> cells = Cells(line.TrimEnd('\r'));
                if (cells.Count != 4 || !Token.IsMatch(cells[0])) { continue; }
                string token = cells[0], kind = cells[1], name = cells[2], id = cells[3];
                written.Add(token + "|" + (id.Length > 0 ? id : name));
                stay.Add(IdPart(token));
                if (kind == "Tenant" || kind == "Subscription")
                {
                    if (!ids.ContainsKey(id)) { ids[id] = token; }
                    if (kind == "Subscription" && ids[id] == token)
                    {
                        if (id.Length >= 8) { tags[id.Substring(0, 8)] = IdPart(token).Substring(0, 8); }
                        subscriptions[id] = token;
                        names.Add(name, token, kind, id);
                    }
                }
                else if (kind == "Other id") { if (!others.ContainsKey(id)) { others[id] = token; } }
                else if (kind == "Resource" || kind == "Resource group") { Earlier(token, name, id); }
                else { if (!others.ContainsKey(name)) { others[name] = token; } }
            }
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
            earlierNames[name] = earlierNames.TryGetValue(name, out have) && !have.Equals(id, StringComparison.OrdinalIgnoreCase) ? "" : id;
        }

        private bool AddRow(string token, string kind, string name, string id)
        {
            if (kind == "Resource" || kind == "Resource group") { Earlier(token, name, id ?? ""); }
            if (!written.Add(token + "|" + (string.IsNullOrEmpty(id) ? name : id))) { return false; }
            waiting.Add(Cell(token) + "," + Cell(kind) + "," + Cell(name) + "," + Cell(id));
            return true;
        }

        private void WriteRows(FileStream file)
        {
            if (waiting.Count == 0) { return; }
            StringBuilder text = new StringBuilder();
            if (file.Length == 0) { text.Append("\"Token\",\"Kind\",\"Name\",\"Id\"\n"); }
            foreach (string row in waiting) { text.Append(row).Append('\n'); }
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
            if (!AddRow(token, kind, name, id)) { return; }
            try
            {
                using (FileStream file = OpenNamesFile())
                {
                    if (file == null) { return; }
                    ReadRows(file);
                    WriteRows(file);
                }
            }
            catch (IOException) { }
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
                if (id.Groups[1].Value == IdPart(known.Token)) { return Use(known); }
                foreach (Known other in known.Others) { if (id.Groups[1].Value == IdPart(other.Token)) { return Use(other); } }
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
            catch (IOException) { if (!others.TryGetValue(value, out token)) { throw; } }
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

        private string Mask(string text)
        {
            text = WithoutHome(text);
            // The tool's own folders stay as they are: a printed command must find them.
            int at = -1; string kept = null;
            foreach (string path in keepPaths)
            {
                int found = text.IndexOf(path, ignoreCase ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);
                if (found >= 0 && (at < 0 || found < at || (found == at && path.Length > kept.Length))) { at = found; kept = path; }
            }
            if (at < 0) { return MaskPart(text); }
            return MaskPart(text.Substring(0, at)) + text.Substring(at, kept.Length) + Mask(text.Substring(at + kept.Length));
        }

        private string MaskPart(string text)
        {
            if (text.Length == 0) { return text; }
            if (text.IndexOf("-Az", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                // A command of the Az module knows no token.
                text = AzTenant.Replace(text, "$1<your tenant id>");
                text = AzSubscription.Replace(text, "$1<your subscription id>");
            }
            if (text.IndexOf('/') >= 0)
            {
                text = AzureId.Replace(text, delegate(Match m) { return MaskAzureId(m.Value); });
                text = TypePath.Replace(text, delegate(Match m) { return MaskTypePath(m.Value); });
            }
            if (text.IndexOf('-') >= 0)
            {
                string whole = text;
                text = AnyId.Replace(text, delegate(Match m)
                {
                    if (stay.Contains(m.Value)) { return m.Value; }
                    int from = Math.Max(0, m.Index - 48);
                    // Azure's number of a request names nothing of the customer's, and support asks for it.
                    if (RequestId.IsMatch(whole.Substring(from, m.Index - from))) { stay.Add(m.Value); return m.Value; }
                    return IdPart(Other(m.Value, "id", "Other id"));
                });
            }
            if (text.IndexOf('[') >= 0)
            {
                text = LogTag.Replace(text, delegate(Match m) { string tag; return tags.TryGetValue(m.Groups[1].Value, out tag) ? "[" + tag + "]" : m.Value; });
            }
            if (text.IndexOf('@') >= 0) { text = Mail.Replace(text, delegate(Match m) { return Other(m.Value, "user", "User"); }); }
            if (text.IndexOf('.') >= 0)
            {
                text = UrlHost.Replace(text, delegate(Match m) { return MaskHost(m.Value); });
                text = Host.Replace(text, delegate(Match m) { return MaskHost(m.Value); });
            }
            text = MaskWords(text);
            if (text.IndexOf('\'') >= 0 || text.IndexOf('"') >= 0)
            {
                // A name in quotes right after what it is, which no list holds.
                text = Quoted.Replace(text, delegate(Match m)
                {
                    string value = m.Groups[3].Value;
                    if (value.IndexOf('/') >= 0 || Leave(value) || OnlyToolWords(value) || OwnFile.IsMatch(value) || HasToken(value)) { return m.Value; }
                    return m.Groups[1].Value + m.Groups[2].Value + Other(value, "name", "Name") + m.Groups[2].Value;
                });
            }
            return text;
        }

        private static bool Leave(string value)
        {
            return Token.IsMatch(value) || value.StartsWith("$", StringComparison.Ordinal) || value.StartsWith("{", StringComparison.Ordinal) || value.StartsWith("Microsoft.", StringComparison.OrdinalIgnoreCase)
                || value.StartsWith("Az.", StringComparison.Ordinal) || value.Equals("default", StringComparison.OrdinalIgnoreCase) || value == LeftOut || value == "obfuscated";
        }

        private bool HasToken(string value)
        {
            foreach (string part in value.Split(' ')) { if (Token.IsMatch(part) || BareId.IsMatch(part)) { return true; } }
            return false;
        }

        private bool OnlyToolWords(string value)
        {
            foreach (Match m in Word.Matches(value)) { if (!toolWords.Contains(m.Value)) { return false; } }
            return true;
        }

        private string MaskAzureId(string id)
        {
            string body = id.TrimEnd('.', ':');
            while (body.EndsWith(")", StringComparison.Ordinal) && body.Split('(').Length < body.Split(')').Length) { body = body.Substring(0, body.Length - 1).TrimEnd('.', ':'); }
            string[] real = body.Split('/');
            string[] masked = body.Split('/');
            for (int i = 2; i < real.Length; i += 2)
            {
                string value = real[i];
                if (value.Length == 0 || Leave(value)) { continue; }
                if (i == 2) { masked[i] = BareId.IsMatch(value) ? (stay.Contains(value) ? value : Other(value, "id", "Other id")) : Other(value, "name", "Name"); continue; }
                if (real[i - 1].Equals("providers", StringComparison.OrdinalIgnoreCase)) { continue; }
                string token;
                string path = string.Join("/", real, 0, i + 1);
                if (real[i - 1].Equals("resourcegroups", StringComparison.OrdinalIgnoreCase) && groupTokens.TryGetValue(value, out token)) { Row(token, "Resource group", value, path); masked[i] = token; }
                else if (resourceTokens != null && resourceTokens.TryGetValue(path, out token) && !string.IsNullOrEmpty(token)) { Row(token, "Resource", value, path); masked[i] = token; }
                else { masked[i] = Other(value, "name", "Name", path); }
            }
            return string.Join("/", masked) + id.Substring(body.Length);
        }

        // 'Microsoft.Compute/disks/<name>'. The tool's own type paths and an action
        // ('Microsoft.Compute/disks/read') hold no name.
        private string MaskTypePath(string path)
        {
            string body = path.TrimEnd('.', ':');
            if (toolTypes.Contains(body) || Verb.IsMatch(body)) { return path; }
            string[] parts = body.Split('/');
            for (int i = 2; i < parts.Length; i += 2)
            {
                Known known;
                if (Leave(parts[i]) || typeWords.Contains(parts[i]) || stay.Contains(parts[i])) { continue; }
                parts[i] = resources.Words.TryGetValue(parts[i], out known) ? Named(known, path, path.Length) : Other(parts[i], BareId.IsMatch(parts[i]) ? "id" : "name", BareId.IsMatch(parts[i]) ? "Other id" : "Name");
            }
            return string.Join("/", parts) + path.Substring(body.Length);
        }

        private string MaskHost(string host)
        {
            Known known;
            if (toolHosts.Contains(host) || host.EndsWith(".metrics.monitor.azure.com", StringComparison.OrdinalIgnoreCase)) { return host; }
            if (resources.Words.TryGetValue(host, out known) || names.Words.TryGetValue(host, out known)) { return Named(known, host, host.Length); }
            return Other(host, "host", "Host");
        }

        private string MaskWords(string text)
        {
            StringBuilder done = null;
            int at = 0;
            foreach (Match m in Word.Matches(text))
            {
                if (m.Index < at) { continue; }
                string word = m.Value.TrimEnd('.', '-');
                if (word.Length == 0 || Token.IsMatch(word) || BareId.IsMatch(word)) { continue; }
                int start = m.Index, length = word.Length;
                Known known = Phrase(text, word, at, ref start, ref length);
                if (known == null && (names.Words.TryGetValue(word, out known) || resources.Words.TryGetValue(word, out known)) && !NamePlace(text, start, start + length, word)) { known = null; }
                if (known != null)
                {
                    if (done == null) { done = new StringBuilder(text.Length + 64); }
                    done.Append(text, at, start - at).Append(Named(known, text, start + length));
                    at = start + length;
                    continue;
                }
                // A known name inside a longer word: the name of a child, or a machine's full name.
                int from = 0;
                while (from < word.Length)
                {
                    int size = 0;
                    known = Inside(word, from, ref size);
                    if (known != null)
                    {
                        if (done == null) { done = new StringBuilder(text.Length + 64); }
                        done.Append(text, at, m.Index + from - at).Append(Named(known, text, m.Index + from + size));
                        at = m.Index + from + size;
                        from += size;
                    }
                    int next = word.IndexOfAny(Separators, from);
                    if (next < 0) { break; }
                    from = next + 1;
                }
            }
            return done == null ? text : done.Append(text, at, text.Length - at).ToString();
        }

        private static readonly char[] Separators = new char[] { '-', '_', '.' };

        private Known Phrase(string text, string word, int at, ref int start, ref int length)
        {
            Known best = null;
            foreach (NameTable table in new NameTable[] { names, resources })
            {
                List<Known> list;
                if (!table.Phrases.TryGetValue(word, out list)) { continue; }
                foreach (Known known in list)
                {
                    int from = start - known.Offset, end = from + known.Name.Length;
                    if (from < at || end > text.Length || (best != null && best.Name.Length >= known.Name.Length)) { continue; }
                    if (string.Compare(text, from, known.Name, 0, known.Name.Length, StringComparison.OrdinalIgnoreCase) != 0) { continue; }
                    if (end < text.Length && char.IsLetterOrDigit(text[end]) && char.IsLetterOrDigit(text[end - 1])) { continue; }
                    best = known;
                    break;
                }
            }
            if (best != null) { start -= best.Offset; length = best.Name.Length; }
            return best;
        }

        private Known Inside(string word, int from, ref int size)
        {
            // From the longest part to the shortest: 'vm-pay-01' before 'vm-pay'.
            for (int end = word.Length; end - from >= 4; end = word.LastIndexOfAny(Separators, end - 1))
            {
                if (from == 0 && end == word.Length) { continue; }
                string part = word.Substring(from, end - from);
                Known known;
                if ((names.Words.TryGetValue(part, out known) || resources.Words.TryGetValue(part, out known)) && !IsPlain(part) && !HexOnly.IsMatch(part)) { size = part.Length; return known; }
            }
            return null;
        }

        // A name that is also a word of the tool's own lines, or too short to stand out.
        private bool IsPlain(string name) { return name.Length <= 2 || toolWords.Contains(name) || !HasLetter(name); }

        private static bool HasLetter(string name)
        {
            foreach (char c in name) { if (char.IsLetter(c)) { return true; } }
            return false;
        }

        // Whether a name that is a plain word stands where a name stands. Elsewhere the word is
        // the tool's, and the line would say something else with a token in its place.
        private bool NamePlace(string text, int start, int end, string name)
        {
            if (!IsPlain(name)) { return true; }
            char before = start > 0 ? text[start - 1] : '\0', after = end < text.Length ? text[end] : '\0';
            if ((before == '\'' || before == '"') && before == after) { return true; }
            if (before == '/' || before == '\\')
            {
                // Inside a path, not a word pair such as 'start/stop'.
                int first = start; int last = end;
                while (first > 0 && !char.IsWhiteSpace(text[first - 1])) { first--; }
                while (last < text.Length && !char.IsWhiteSpace(text[last])) { last++; }
                int slashes = 0;
                for (int i = first; i < last; i++) { if (text[i] == '/' || text[i] == '\\') { slashes++; } }
                return slashes > 1;
            }
            if (IdAfter.IsMatch(text, end)) { return true; }
            string next = text.Substring(end, Math.Min(64, text.Length - end));
            if (!HasLetter(name)) { return false; }
            int back = Math.Max(0, start - 48);
            string behind = text.Substring(back, start - back);
            if (back > 0) { behind = "." + behind; }
            return (SubscriptionBefore.IsMatch(behind) && SubscriptionAfter.IsMatch(next)) || (ForBefore.IsMatch(behind) && ForAfter.IsMatch(next)) || (ListBefore.IsMatch(behind) && ListAfter.IsMatch(next));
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

# The masked screen of this run, or $null in a run without -Obfuscate. Looked up
# from the caller outwards, so every script of the run finds the one of the script
# the person started.
function Global:Get-RdaMaskedScreen
{
    return (Get-Variable -Name 'RdaMaskedScreen' -ValueOnly -ErrorAction Ignore)
}

# The text with tokens for its real names and ids; in a run without -Obfuscate
# the text as it is. For text that goes to a file, not to the screen.
function Global:Protect-RdaText
{
    param([AllowNull()][AllowEmptyString()][string]$Text)
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return $Text }
    return $Screen.Protect($Text)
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

# Says how many lines the filter failed on, once for each: at the end of the run,
# before its transcript closes. Nothing when there are none.
function Global:Write-RdaMaskFaultCount
{
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen -or $Screen.Failed -le $Screen.FailedTold) { return }
    $Count = $Screen.Failed - $Screen.FailedTold
    $Screen.FailedTold = $Screen.Failed
    Write-Host ('WARNING: {0} line(s) of this run could not be masked and are left out of the screen and the logs.' -f $Count) -ForegroundColor Yellow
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
                Write-RdaMaskFaultCount
                # A run that stopped before it knew its run id has shown tokens no file holds yet.
                if ($Screen.RowsWaiting -and [string]::IsNullOrEmpty($Screen.NamesPath))
                {
                    try { $null = Open-RdaPrivateName -InventoryRoot (Split-Path -Path $Screen.TranscriptPath -Parent) }
                    catch { Write-Verbose ('The names file could not be made: {0}' -f $_.Exception.Message) }
                }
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
# be made (the run goes on, and nothing leads back from its tokens), and when
# other users of the machine may read it. Nothing in a run without -Obfuscate.
function Start-RdaPrivateName
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot, [AllowNull()][AllowEmptyString()][string]$RunId)
    if ($null -eq (Get-RdaMaskedScreen)) { return }
    if (-not (Get-Command -Name 'New-OwnerOnlyFile' -CommandType Function -ErrorAction Ignore)) { . (Get-RdaOwnerOnlyFileFunction) }
    try
    {
        $Names = Open-RdaPrivateName -InventoryRoot $InventoryRoot -RunId $RunId
        Write-Host ('Real names of the tokens: {0} (stays on this machine; do not share it)' -f $Names.Path) -ForegroundColor DarkGray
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
    foreach ($File in @(Get-ChildItem -LiteralPath $InventoryRoot -Filter 'PrivateNames_*.csv' -File -ErrorAction SilentlyContinue | Sort-Object -Property LastWriteTimeUtc -Descending))
    {
        $Rows = @(try { Import-Csv -LiteralPath $File.FullName -ErrorAction Stop } catch { $null = $_ })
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
    if ($Typed -match '_') { $Answer.Problem = ('it is a token of a masked run, and no PrivateNames_*.csv file in {0} holds it' -f $InventoryRoot) }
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
