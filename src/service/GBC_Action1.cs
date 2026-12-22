using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Net;
using System.Net.Security;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace GbcAction1
{
    static class Native
    {
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern bool LogonUser(string user, string domain, string password, int logonType, int provider, out IntPtr token);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr h);
        [StructLayout(LayoutKind.Sequential)]
        public struct LSA_OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public int Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
        [StructLayout(LayoutKind.Sequential)]
        public struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
        [DllImport("advapi32.dll")]
        public static extern uint LsaOpenPolicy(IntPtr systemName, ref LSA_OBJECT_ATTRIBUTES attrs, uint access, out IntPtr policy);
        [DllImport("advapi32.dll")]
        public static extern uint LsaAddAccountRights(IntPtr policy, byte[] sid, LSA_UNICODE_STRING[] rights, uint count);
        [DllImport("advapi32.dll")]
        public static extern uint LsaClose(IntPtr policy);

        public static void GrantLogonRight(string account)
        {
            SecurityIdentifier sid = (SecurityIdentifier)new NTAccount(account).Translate(typeof(SecurityIdentifier));
            byte[] sidBytes = new byte[sid.BinaryLength];
            sid.GetBinaryForm(sidBytes, 0);
            LSA_OBJECT_ATTRIBUTES oa = new LSA_OBJECT_ATTRIBUTES();
            IntPtr h;
            uint rc = LsaOpenPolicy(IntPtr.Zero, ref oa, 0x810, out h);
            if (rc != 0) throw new Exception("LsaOpenPolicy returned " + rc);
            string right = "SeServiceLogonRight";
            LSA_UNICODE_STRING[] rs = new LSA_UNICODE_STRING[1];
            rs[0].Buffer = Marshal.StringToHGlobalUni(right);
            rs[0].Length = (ushort)(right.Length * 2);
            rs[0].MaximumLength = (ushort)(right.Length * 2 + 2);
            try
            {
                rc = LsaAddAccountRights(h, sidBytes, rs, 1);
                if (rc != 0) throw new Exception("LsaAddAccountRights returned " + rc);
            }
            finally { Marshal.FreeHGlobal(rs[0].Buffer); LsaClose(h); }
        }
    }

    static class Log
    {
        static readonly object L = new object();
        public static void W(string m)
        {
            try
            {
                lock (L)
                {
                    string p = Path.Combine(Path.Combine(Settings.Data, "logs"), "service.log");
                    FileInfo fi = new FileInfo(p);
                    if (fi.Exists && fi.Length > 5000000) { File.Copy(p, p + ".old", true); File.Delete(p); }
                    File.AppendAllText(p, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + m + "\r\n");
                }
            }
            catch (Exception) { }
        }
    }

    static class Settings
    {
        public static string Data = @"C:\ProgramData\GBC_Action1";
        public static string Install = @"C:\Program Files\GBC_Action1";
        static readonly object L = new object();
        static Dictionary<string, string> V = new Dictionary<string, string>();
        static readonly byte[] Ent = Encoding.UTF8.GetBytes("GBC_Action1.v1");
        public static readonly string[] Secrets = { "A1Secret", "ExPass", "PeerKey", "RcKey", "CfToken", "SmtpPass" };
        public static readonly string[] Shared = { "Domain", "A1Base", "A1Org", "A1Client", "A1Secret", "A1Template", "ExUser", "ExPass", "VeeamServer", "VeeamWait", "AutoCycle", "CheckHours", "MinPending", "Hold", "NoticeMin", "MinFreeGB", "Canary", "CanaryBake", "SoakMin", "NoCheckpoint", "Sides", "Hosts", "HomeEx", "HomeSql", "Witness", "Admins", "LinuxHosts", "LinuxUser", "LinuxDocker", "RcBase", "RcKey", "RcMinutes", "RcPause", "RcTrustCert", "CfPause", "CfAccount", "CfToken", "CfMatch", "MailOn", "MailTo", "MailFrom", "SmtpHost", "SmtpPort", "SmtpTls", "SmtpUser", "SmtpPass", "SmtpTrustCert" };

        static string CfgPath() { return Path.Combine(Data, "config.json"); }
        public static string Get(string k) { lock (L) { string s; return V.TryGetValue(k, out s) ? s : ""; } }
        public static void Put(string k, string v) { lock (L) { V[k] = v; } }
        public static bool IsSecret(string k) { return Array.IndexOf(Secrets, k) >= 0; }
        public static string Protect(string plain)
        {
            return "dp:" + Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(plain), Ent, DataProtectionScope.LocalMachine));
        }
        static string Unprotect(string b64)
        {
            return Encoding.UTF8.GetString(ProtectedData.Unprotect(Convert.FromBase64String(b64), Ent, DataProtectionScope.LocalMachine));
        }
        public static void Load()
        {
            lock (L)
            {
                V = new Dictionary<string, string>();
                if (!File.Exists(CfgPath())) return;
                JavaScriptSerializer js = new JavaScriptSerializer();
                Dictionary<string, object> d = js.Deserialize<Dictionary<string, object>>(File.ReadAllText(CfgPath()));
                foreach (KeyValuePair<string, object> kv in d)
                {
                    string s = Convert.ToString(kv.Value);
                    if (IsSecret(kv.Key) && s.StartsWith("dp:")) s = Unprotect(s.Substring(3));
                    V[kv.Key] = s;
                }
            }
        }
        public static void Save()
        {
            lock (L)
            {
                Dictionary<string, string> o = new Dictionary<string, string>();
                foreach (KeyValuePair<string, string> kv in V) o[kv.Key] = (IsSecret(kv.Key) && kv.Value.Length > 0) ? Protect(kv.Value) : kv.Value;
                string tmp = CfgPath() + ".tmp";
                File.WriteAllText(tmp, new JavaScriptSerializer().Serialize(o));
                File.Copy(tmp, CfgPath(), true);
                File.Delete(tmp);
            }
        }
        public static Hashtable AsHashtable()
        {
            lock (L) { Hashtable h = new Hashtable(); foreach (KeyValuePair<string, string> kv in V) h[kv.Key] = kv.Value; return h; }
        }
    }

    class Engine
    {
        public volatile bool Running;
        public string Mode = "";
        public DateTime Since;
        public Action<string> OnDone;
        readonly List<string> tail = new List<string>();
        long total;
        readonly object tl = new object();
        PowerShell ps;
        Runspace rs;
        StreamWriter lw;

        public bool Start(string mode, bool resume)
        {
            lock (this)
            {
                if (Running) return false;
                Running = true; Mode = mode; Since = DateTime.Now;
            }
            Thread t = new Thread(delegate() { Run(mode, resume); });
            t.IsBackground = true;
            t.Start();
            return true;
        }

        public void Stop()
        {
            PowerShell p = ps;
            if (p != null && Running) { try { p.Stop(); } catch (Exception) { } }
        }

        public List<string> Tail(int n)
        {
            lock (tl) { int from = Math.Max(0, tail.Count - n); return tail.GetRange(from, tail.Count - from); }
        }

        // Lines added after sequence number 'since' (the number the caller got last time). A caller that is new, or that saw an older
        // service run, or that fell behind the ring, gets the latest 'max' lines and reset=true so it can start its view again.
        public Dictionary<string, object> LinesAfter(long since, int max)
        {
            Dictionary<string, object> d = new Dictionary<string, object>();
            lock (tl)
            {
                long first = total - tail.Count;
                bool reset = since <= 0 || since > total || since < first;
                long from = reset ? Math.Max(first, total - max) : since;
                long take = total - from;
                if (take > max) { from = total - max; take = max; }
                List<string> lines = tail.GetRange((int)(from - first), (int)take);
                d["seq"] = total; d["reset"] = reset; d["lines"] = lines; d["running"] = Running; d["mode"] = Mode;
            }
            return d;
        }

        // After a service restart the page would show an empty log. Start it with the end of the newest run log on disk.
        public void Preload()
        {
            try
            {
                string dir = Path.Combine(Settings.Data, "logs");
                if (!Directory.Exists(dir)) return;
                FileInfo best = null;
                foreach (FileInfo fi in new DirectoryInfo(dir).GetFiles("*.log"))
                {
                    if (string.Equals(fi.Name, "service.log", StringComparison.OrdinalIgnoreCase)) continue;
                    if (best == null || fi.LastWriteTime > best.LastWriteTime) best = fi;
                }
                if (best == null) return;
                string t = Svc.ReadText(best.FullName);
                if (string.IsNullOrEmpty(t)) return;
                string[] ls = t.Split('\n');
                List<string> keep = new List<string>();
                for (int i = Math.Max(0, ls.Length - 400); i < ls.Length; i++) { string l = ls[i].TrimEnd('\r'); if (l.Length > 0) keep.Add(l); }
                lock (tl)
                {
                    tail.Add("--- (earlier log, " + best.Name + ")"); total++;
                    foreach (string l in keep) { tail.Add(l); total++; }
                }
            }
            catch (Exception) { }
        }

        void Add(string line)
        {
            if (line == null) return;
            lock (tl) { tail.Add(line); total++; if (tail.Count > 3000) tail.RemoveRange(0, tail.Count - 3000); }
            try { if (lw != null) lw.WriteLine(line); } catch (Exception) { }
        }

        void Run(string mode, bool resume)
        {
            try
            {
                string dir = Path.Combine(Settings.Data, "logs");
                Directory.CreateDirectory(dir);
                lw = new StreamWriter(Path.Combine(dir, DateTime.Now.ToString("yyyyMMdd-HHmmss") + "-" + mode + ".log"), false, new UTF8Encoding(false));
                lw.AutoFlush = true;
                Add("--- " + mode + (resume ? " (resume)" : "") + " starting on " + Svc.Self);
                string script = File.ReadAllText(Path.Combine(Settings.Install, "engine.ps1"));
                rs = RunspaceFactory.CreateRunspace();
                rs.Open();
                rs.SessionStateProxy.SetVariable("Cfg", Settings.AsHashtable());
                rs.SessionStateProxy.SetVariable("Mode", mode);
                rs.SessionStateProxy.SetVariable("Resume", resume);
                rs.SessionStateProxy.SetVariable("DataDir", Settings.Data);
                rs.SessionStateProxy.SetVariable("InstallDir", Settings.Install);
                rs.SessionStateProxy.SetVariable("Self", Svc.Self);
                ps = PowerShell.Create();
                ps.Runspace = rs;
                ps.AddScript(script);
                ps.Streams.Information.DataAdded += delegate(object s, DataAddedEventArgs e) { Add(Convert.ToString(ps.Streams.Information[e.Index].MessageData)); };
                ps.Streams.Warning.DataAdded += delegate(object s, DataAddedEventArgs e) { Add("WARNING: " + ps.Streams.Warning[e.Index].Message); };
                ps.Streams.Error.DataAdded += delegate(object s, DataAddedEventArgs e) { Add("ERROR: " + ps.Streams.Error[e.Index].ToString()); };
                System.Collections.ObjectModel.Collection<PSObject> output = ps.Invoke();
                foreach (PSObject o in output) { if (o != null) Add(o.ToString()); }
            }
            catch (Exception ex) { Add("ENGINE EXCEPTION: " + ex.Message); Log.W("engine " + mode + ": " + ex.Message); }
            finally
            {
                try { if (ps != null) ps.Dispose(); } catch (Exception) { }
                try { if (rs != null) { rs.Close(); rs.Dispose(); } } catch (Exception) { }
                ps = null; rs = null;
                Add("--- " + mode + " finished");
                try { if (lw != null) lw.Close(); } catch (Exception) { }
                lw = null;
                Running = false;
                if (OnDone != null) { try { OnDone(mode); } catch (Exception e2) { Log.W("done: " + e2.Message); } }
            }
        }
    }

    class Sess { public string User; public DateTime Exp; }

    class Svc : ServiceBase
    {
        public static string Self = Environment.MachineName.ToUpperInvariant();
        public static Engine Eng = new Engine();
        static JavaScriptSerializer Ser = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
        static readonly object SL = new object();
        static Dictionary<string, Sess> sessions = new Dictionary<string, Sess>();
        static Dictionary<string, int> fails = new Dictionary<string, int>();
        static Dictionary<string, DateTime> locks = new Dictionary<string, DateTime>();
        HttpListener listener;
        volatile bool stop;
        volatile bool peerOk;
        string peerInfo = "";
        DateTime nextCheck = DateTime.MinValue;
        DateTime lastAuto = DateTime.MinValue;
        Dictionary<string, int> autoResumes = new Dictionary<string, int>();
        string lastPushed = "";
        string handedFor = "";

        public Svc() { ServiceName = "GBC_Action1"; }
        protected override void OnStart(string[] args) { Begin(); }
        protected override void OnStop() { End(); }

        static string StatePath { get { return Path.Combine(Settings.Data, "state.json"); } }
        static string CheckPath { get { return Path.Combine(Settings.Data, "check.json"); } }

        public void Begin()
        {
            Directory.CreateDirectory(Path.Combine(Settings.Data, "logs"));
            Settings.Load();
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
            Eng.OnDone = EngineDone;
            Eng.Preload();
            listener = new HttpListener();
            listener.Prefixes.Add("https://+:" + Settings.Get("Port") + "/");
            listener.Start();
            Thread ht = new Thread(HttpLoop); ht.IsBackground = true; ht.Start();
            Thread lt = new Thread(Loop); lt.IsBackground = true; lt.Start();
            Log.W("started on " + Self + ", port " + Settings.Get("Port"));
        }

        public void End()
        {
            stop = true;
            try { listener.Stop(); } catch (Exception) { }
            if (Eng.Running) { Eng.Stop(); SetState("Interrupted", "The service was stopped while a cycle was running. Check the log, then Resume."); }
            Log.W("stopped");
        }

        // ------------------------------------------------------------ small helpers
        static bool Same(string a, string b) { return string.Equals(a, b, StringComparison.OrdinalIgnoreCase); }
        static string S(Dictionary<string, object> d, string k) { object o; return (d != null && d.TryGetValue(k, out o) && o != null) ? Convert.ToString(o) : ""; }
        static int ToInt(string s) { int n; return int.TryParse(s, out n) ? n : 0; }
        static string J(object o) { return Ser.Serialize(o); }

        public static string ReadText(string path)
        {
            for (int i = 0; i < 5; i++)
            {
                try
                {
                    using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    using (StreamReader sr = new StreamReader(fs, Encoding.UTF8)) { return sr.ReadToEnd(); }
                }
                catch (FileNotFoundException) { return null; }
                catch (DirectoryNotFoundException) { return null; }
                catch (IOException) { Thread.Sleep(150); }
            }
            return null;
        }
        static Dictionary<string, object> ReadDict(string path)
        {
            string t = ReadText(path);
            if (string.IsNullOrEmpty(t)) return null;
            try { return Ser.Deserialize<Dictionary<string, object>>(t); } catch (Exception) { return null; }
        }
        static void WriteText(string path, string text)
        {
            string tmp = path + ".tmp";
            File.WriteAllText(tmp, text, new UTF8Encoding(false));
            File.Copy(tmp, path, true);
            File.Delete(tmp);
        }
        static void SetState(string status, string msg)
        {
            Dictionary<string, object> st = ReadDict(StatePath) ?? new Dictionary<string, object>();
            st["Status"] = status; st["Message"] = msg; st["Updated"] = DateTime.Now.ToString("s");
            WriteText(StatePath, Ser.Serialize(st));
        }
        static string PeerName { get { return Settings.Get("Peer"); } }

        // ------------------------------------------------------------ scheduler
        void Loop()
        {
            try
            {
                Dictionary<string, object> st = ReadDict(StatePath);
                lastPushed = S(st, "Updated");
                if (st != null && S(st, "Status") == "Running" && Same(S(st, "Executor"), Self))
                    SetState("Interrupted", "The service restarted while a cycle was running. Check the log, then press Resume.");
            }
            catch (Exception e) { Log.W("startup check: " + e.Message); }
            DateTime nextPeer = DateTime.MinValue;
            while (!stop)
            {
                try
                {
                    Tick();
                    if (DateTime.Now >= nextPeer) { RefreshPeer(); nextPeer = DateTime.Now.AddSeconds(20); }
                }
                catch (Exception e) { Log.W("tick: " + e.Message); }
                for (int i = 0; i < 5 && !stop; i++) Thread.Sleep(1000);
            }
        }

        void Tick()
        {
            Dictionary<string, object> st = ReadDict(StatePath);
            string status = st == null ? "Idle" : S(st, "Status");
            string exec = S(st, "Executor");
            string upd = S(st, "Updated");
            if (st != null && upd.Length > 0 && upd != lastPushed && PeerName.Length > 0)
            {
                string r = PeerCall("POST", "/api/peer/state", ReadText(StatePath), 4000);
                if (r != null) lastPushed = upd;
            }
            if (st != null && status == "Handoff" && Same(exec, PeerName) && handedFor != upd)
            {
                string r = PeerCall("POST", "/api/peer/takeover", ReadText(StatePath), 8000);
                if (r != null) { handedFor = upd; Log.W("handed over to " + PeerName); }
            }
            if (st != null && status == "Handoff" && Same(exec, Self) && !Eng.Running && DateTime.Now > lastAuto.AddMinutes(2))
            {
                lastAuto = DateTime.Now;
                Log.W("taking over a cycle");
                Eng.Start("Cycle", true);
            }
            // Unattended recovery: with automatic cycles on, a cycle that this host owns and that was interrupted (service restart) or
            // stopped on an error is resumed by itself, up to three times per cycle. Every step can be run again safely.
            if (st != null && Settings.Get("AutoCycle") == "true" && !Eng.Running && Same(exec, Self) && (status == "Interrupted" || status == "Failed"))
            {
                string cid = S(st, "Id");
                int tries;
                autoResumes.TryGetValue(cid, out tries);
                DateTime updAt;
                TimeSpan quiet = status == "Interrupted" ? TimeSpan.FromMinutes(2) : TimeSpan.FromMinutes(15);
                if (cid.Length > 0 && tries < 3 && DateTime.TryParse(upd, out updAt) && DateTime.Now > updAt.Add(quiet) && DateTime.Now > lastAuto.AddMinutes(2))
                {
                    autoResumes[cid] = tries + 1;
                    lastAuto = DateTime.Now;
                    Log.W("automatic resume " + (tries + 1) + " of 3 for cycle " + cid + " (was " + status + ")");
                    Eng.Start("Cycle", true);
                }
            }
            if (st != null && status == "Done" && S(st, "Ended").Length > 0 && Settings.Get("LastEnd") != S(st, "Ended"))
            {
                Settings.Put("LastEnd", S(st, "Ended")); Settings.Put("LastSig", S(st, "Signature")); Settings.Save();
            }
            bool idleLike = status == "Idle" || status == "Done" || status == "Blocked";
            if (!Eng.Running && idleLike && Settings.Get("AutoCycle") == "true" && Same(Self, Settings.Get("Starter")) && DateTime.Now >= nextCheck)
            {
                int hrs = Math.Max(1, ToInt(Settings.Get("CheckHours")));
                nextCheck = DateTime.Now.AddHours(hrs);
                Log.W("scheduled pending-update check");
                Eng.Start("Check", false);
            }
        }

        void EngineDone(string mode)
        {
            if (mode != "Check") return;
            if (Settings.Get("AutoCycle") != "true") return;
            Dictionary<string, object> ck = ReadDict(CheckPath);
            if (ck == null) return;
            int pending = ToInt(S(ck, "Pending"));
            // Only critical updates start an automatic cycle. A check file from an older engine has no Critical field; then the old rule (all updates) applies.
            string critS = S(ck, "Critical");
            int crit = critS.Length > 0 ? ToInt(critS) : pending;
            string sig = critS.Length > 0 ? S(ck, "CritSignature") : S(ck, "Signature");
            int min = Math.Max(1, ToInt(Settings.Get("MinPending")));
            if (crit < min) { Log.W("check: " + crit + " critical (" + pending + " missing in all), nothing to do"); return; }
            DateTime lastEnd;
            if (sig == Settings.Get("LastSig") && DateTime.TryParse(Settings.Get("LastEnd"), out lastEnd) && lastEnd > DateTime.Now.AddDays(-7))
            { Log.W("check: same pending set as when the last cycle ended; not starting again"); return; }
            if (!peerOk) { Log.W("check: the other host's service is not answering; not starting"); return; }
            Dictionary<string, object> st = ReadDict(StatePath);
            string status = st == null ? "Idle" : S(st, "Status");
            if (!(status == "Idle" || status == "Done" || status == "Blocked")) return;
            Log.W("check: " + crit + " critical (" + pending + " missing in all), starting a cycle");
            Eng.Start("Cycle", false);
        }

        void RefreshPeer()
        {
            if (PeerName.Length == 0) return;
            string r = PeerCall("GET", "/api/peer/hello", null, 4000);
            peerOk = r != null;
            peerInfo = r ?? "";
        }

        // ------------------------------------------------------------ peer calls
        static string Sign(string t, string method, string path, string body)
        {
            byte[] key = Convert.FromBase64String(Settings.Get("PeerKey"));
            using (HMACSHA256 h = new HMACSHA256(key))
                return Convert.ToBase64String(h.ComputeHash(Encoding.UTF8.GetBytes(t + "|" + method + "|" + path + "|" + (body ?? ""))));
        }

        static string PeerCall(string method, string path, string body, int timeoutMs)
        {
            try
            {
                string url = "https://" + PeerName + "." + Settings.Get("Domain") + ":" + Settings.Get("Port") + path;
                HttpWebRequest rq = (HttpWebRequest)WebRequest.Create(url);
                rq.Method = method; rq.Timeout = timeoutMs; rq.ReadWriteTimeout = timeoutMs; rq.Proxy = null;
                string t = DateTime.UtcNow.Ticks.ToString();
                rq.Headers["X-GBC-Time"] = t;
                rq.Headers["X-GBC-Sig"] = Sign(t, method, path, body);
                string pin = Settings.Get("PeerThumb");
                rq.ServerCertificateValidationCallback = delegate(object s, X509Certificate c, X509Chain ch, SslPolicyErrors e)
                {
                    if (e == SslPolicyErrors.None) return true;
                    return pin.Length > 0 && c != null && string.Equals(new X509Certificate2(c).Thumbprint, pin, StringComparison.OrdinalIgnoreCase);
                };
                if (body != null)
                {
                    byte[] b = Encoding.UTF8.GetBytes(body);
                    rq.ContentType = "application/json"; rq.ContentLength = b.Length;
                    using (Stream os = rq.GetRequestStream()) os.Write(b, 0, b.Length);
                }
                using (HttpWebResponse rp = (HttpWebResponse)rq.GetResponse())
                using (StreamReader sr = new StreamReader(rp.GetResponseStream(), Encoding.UTF8))
                    return sr.ReadToEnd();
            }
            catch (Exception) { return null; }
        }

        static bool VerifyPeer(HttpListenerRequest rq, string path, string body)
        {
            try
            {
                string t = rq.Headers["X-GBC-Time"]; string sig = rq.Headers["X-GBC-Sig"];
                if (string.IsNullOrEmpty(t) || string.IsNullOrEmpty(sig)) return false;
                long ticks = long.Parse(t);
                if (Math.Abs((DateTime.UtcNow - new DateTime(ticks, DateTimeKind.Utc)).TotalMinutes) > 5) return false;
                return string.Equals(sig, Sign(t, rq.HttpMethod, path, body), StringComparison.Ordinal);
            }
            catch (Exception) { return false; }
        }

        // ------------------------------------------------------------ logs and reports
        public const string Build = "2.2";
        static readonly DateTime Started = DateTime.Now;
        static long ToLong(string s) { long n; return long.TryParse(s, out n) ? n : 0; }
        static bool SafeName(string n, string[] exts)
        {
            if (string.IsNullOrEmpty(n) || n.Length > 120 || n.Contains("..")) return false;
            foreach (char ch in n) { if (!(char.IsLetterOrDigit(ch) || ch == '.' || ch == '_' || ch == '-')) return false; }
            foreach (string e in exts) { if (n.EndsWith(e, StringComparison.OrdinalIgnoreCase)) return true; }
            return false;
        }
        static List<object> ListFiles(string sub, string pattern, int max)
        {
            List<object> o = new List<object>();
            try
            {
                string dir = Path.Combine(Settings.Data, sub);
                if (!Directory.Exists(dir)) return o;
                FileInfo[] fs = new DirectoryInfo(dir).GetFiles(pattern);
                Array.Sort(fs, delegate(FileInfo a, FileInfo b) { return b.LastWriteTime.CompareTo(a.LastWriteTime); });
                for (int i = 0; i < fs.Length && i < max; i++)
                {
                    Dictionary<string, object> r = new Dictionary<string, object>();
                    r["name"] = fs[i].Name; r["size"] = fs[i].Length; r["when"] = fs[i].LastWriteTime.ToString("s");
                    o.Add(r);
                }
            }
            catch (Exception) { }
            return o;
        }
        static Dictionary<string, object> ReadLogLines(string name, int tailN)
        {
            Dictionary<string, object> d = new Dictionary<string, object>();
            d["name"] = name;
            if (tailN <= 0) tailN = 1500;
            if (tailN > 6000) tailN = 6000;
            if (!SafeName(name, new string[] { ".log", ".old" })) { d["error"] = "That is not a log file name."; return d; }
            string t = ReadText(Path.Combine(Path.Combine(Settings.Data, "logs"), name));
            if (t == null) { d["error"] = "That log file is not here (it may have been removed)."; return d; }
            string[] ls = t.Split('\n');
            List<string> o = new List<string>();
            int from = Math.Max(0, ls.Length - tailN);
            for (int i = from; i < ls.Length; i++) { string l = ls[i].TrimEnd('\r'); if (l.Length > 0) o.Add(l); }
            d["lines"] = o; d["truncated"] = from > 0; d["total"] = ls.Length;
            return d;
        }
        Dictionary<string, object> PeerJson(string path, string body, int ms)
        {
            Dictionary<string, object> d = null;
            string r = PeerCall("POST", path, body, ms);
            if (r != null) { try { d = Ser.Deserialize<Dictionary<string, object>>(r); } catch (Exception) { d = null; } }
            if (d == null) { d = new Dictionary<string, object>(); d["ok"] = false; d["error"] = "The other host did not answer."; }
            else if (!d.ContainsKey("ok")) d["ok"] = true;
            return d;
        }
        // The live log of this host and of the other one, as new lines since the sequence numbers the page sent.
        Dictionary<string, object> LogBoth(HttpListenerRequest rq)
        {
            long since = ToLong(rq.QueryString["since"]);
            long psince = ToLong(rq.QueryString["psince"]);
            int max = ToInt(rq.QueryString["n"]);
            if (max <= 0) max = 400;
            if (max > 2000) max = 2000;
            Dictionary<string, object> d = new Dictionary<string, object>();
            d["self"] = Self; d["peerName"] = PeerName;
            d["local"] = Eng.LinesAfter(since, max);
            if (PeerName.Length > 0 && peerOk) d["peer"] = PeerJson("/api/peer/log", "{\"since\":" + psince + ",\"max\":" + max + "}", 4000);
            else { Dictionary<string, object> p = new Dictionary<string, object>(); p["ok"] = false; p["error"] = "The other host is not answering."; d["peer"] = p; }
            return d;
        }
        Dictionary<string, object> LogFiles(string host)
        {
            if (host == "peer") return PeerJson("/api/peer/logfiles", "{}", 6000);
            Dictionary<string, object> d = new Dictionary<string, object>();
            d["ok"] = true; d["files"] = ListFiles("logs", "*.log", 80);
            return d;
        }
        Dictionary<string, object> LogFile(string host, string name, int n)
        {
            if (host == "peer") return PeerJson("/api/peer/logfile", J(new Dictionary<string, object> { { "name", name }, { "n", n } }), 20000);
            Dictionary<string, object> d = ReadLogLines(name, n);
            d["ok"] = !d.ContainsKey("error");
            return d;
        }

        // ------------------------------------------------------------ actions
        Dictionary<string, object> Result(bool ok, string msg)
        {
            Dictionary<string, object> d = new Dictionary<string, object>();
            d["ok"] = ok; d["msg"] = msg;
            return d;
        }

        Dictionary<string, object> Forward(string action)
        {
            string r = PeerCall("POST", "/api/peer/action", "{\"action\":\"" + action + "\"}", 15000);
            if (r == null) return Result(false, "The other host's service did not answer.");
            try { return Ser.Deserialize<Dictionary<string, object>>(r); } catch (Exception) { return Result(false, "Unreadable reply from the other host."); }
        }

        static string HostOfPhase(string phase)
        {
            if (string.IsNullOrEmpty(phase)) return "";
            foreach (string part in Settings.Get("Hosts").Split(';'))
            {
                string[] kv = part.Split('=');
                if (kv.Length == 2 && Same(kv[0].Trim(), phase)) return kv[1].Trim();
            }
            return "";
        }

        const string PeerDownMsg = "The other host's service is not answering, so this cannot hand work to it. Abort, Recover, Dry run and Check still work here.";

        Dictionary<string, object> DoAction(string a, bool fromPeer)
        {
            Dictionary<string, object> st = ReadDict(StatePath);
            string status = st == null ? "Idle" : S(st, "Status");
            string exec = S(st, "Executor");
            bool busy = status == "Running" || status == "Handoff" || status == "Hold" || status == "Interrupted" || status == "Failed" || status == "Aborted";
            switch (a)
            {
                case "dryrun":
                    return Eng.Start("DryRun", false) ? Result(true, "Dry run started.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
                case "check":
                    return Eng.Start("Check", false) ? Result(true, "Check started.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
                case "start":
                    if (!Same(Self, Settings.Get("Starter"))) return fromPeer ? Result(false, "This host cannot start a cycle.") : Forward(a);
                    if (busy) return Result(false, "A cycle is in progress or needs attention (" + status + ").");
                    if (!peerOk) return Result(false, PeerDownMsg);
                    return Eng.Start("Cycle", false) ? Result(true, "Cycle started.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
                case "resume":
                    if (Same(exec, Self)) return Eng.Start("Cycle", true) ? Result(true, "Resuming.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
                    return (!fromPeer && Same(exec, PeerName)) ? Forward(a) : Result(false, "Nothing to resume here.");
                case "continue":
                    if (status != "Hold") return Result(false, "Not holding.");
                    if (!Same(exec, Self)) return (!fromPeer && Same(exec, PeerName)) ? Forward(a) : Result(false, "The other host runs this cycle.");
                    if (!peerOk) return Result(false, PeerDownMsg);
                    File.WriteAllText(Path.Combine(Settings.Data, "release.flag"), "go");
                    return Eng.Start("Cycle", true) ? Result(true, "Continuing.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
                case "abort":
                    if (Eng.Running)
                    {
                        string m = Eng.Mode;
                        Eng.Stop();
                        if (m == "Cycle") SetState("Aborted", "Aborted by an administrator. Nothing was rolled back. Use Resume or Recover.");
                        return Result(true, "Stopped " + m + ".");
                    }
                    return (!fromPeer && Same(exec, PeerName) && (status == "Running" || status == "Handoff")) ? Forward(a) : Result(false, "Nothing is running here.");
                case "recover":
                    return Eng.Start("Recover", false) ? Result(true, "Recovery started.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
                case "veeam":
                    return Eng.Start("VeeamEnable", false) ? Result(true, "Re-enabling Veeam jobs.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
                case "cpremove":
                    return Eng.Start("Checkpoints", false) ? Result(true, "Removing checkpoints.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
                case "health":
                    return Eng.Start("Health", false) ? Result(true, "Reading the health of the hosts, Exchange, SQL and the clusters.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
                case "mailtest":
                    return Eng.Start("MailTest", false) ? Result(true, "Sending a test report. The log shows the result.") : Result(false, "The engine is busy (" + Eng.Mode + ").");
            }
            return Result(false, "Unknown action.");
        }

        void ApplySettings(Dictionary<string, object> inp, bool fromPeer)
        {
            foreach (string k in Settings.Shared)
            {
                object o;
                if (!inp.TryGetValue(k, out o) || o == null) continue;
                string v = Convert.ToString(o).Trim();
                if (Settings.IsSecret(k) && v.Length == 0) continue;
                Settings.Put(k, v);
            }
            Settings.Save();
            if (!fromPeer)
            {
                Dictionary<string, string> o2 = new Dictionary<string, string>();
                foreach (string k in Settings.Shared) o2[k] = Settings.Get(k);
                if (PeerCall("POST", "/api/peer/config", J(o2), 8000) == null) Log.W("settings saved here; the other host did not answer");
            }
        }

        // ------------------------------------------------------------ web
        void HttpLoop()
        {
            while (!stop)
            {
                try
                {
                    HttpListenerContext c = listener.GetContext();
                    ThreadPool.QueueUserWorkItem(delegate(object o) { Handle((HttpListenerContext)o); }, c);
                }
                catch (Exception e) { if (stop) break; Log.W("http: " + e.Message); Thread.Sleep(500); }
            }
        }

        static string ReadBody(HttpListenerRequest rq)
        {
            if (rq.ContentLength64 > 1048576) throw new Exception("body too large");
            using (StreamReader r = new StreamReader(rq.InputStream, Encoding.UTF8)) return r.ReadToEnd();
        }

        static void Send(HttpListenerContext c, int code, string text, string type)
        {
            byte[] b = Encoding.UTF8.GetBytes(text);
            c.Response.StatusCode = code;
            c.Response.ContentType = type;
            c.Response.ContentLength64 = b.Length;
            c.Response.OutputStream.Write(b, 0, b.Length);
        }
        static void SendJson(HttpListenerContext c, int code, object o) { Send(c, code, J(o), "application/json; charset=utf-8"); }

        static Sess GetSession(HttpListenerRequest rq)
        {
            Cookie ck = rq.Cookies["gbc"];
            if (ck == null) return null;
            lock (SL)
            {
                Sess s;
                if (!sessions.TryGetValue(ck.Value, out s)) return null;
                if (s.Exp < DateTime.Now) { sessions.Remove(ck.Value); return null; }
                return s;
            }
        }

        static bool CheckLogin(string user, string pass, out string err)
        {
            err = "";
            if (string.IsNullOrEmpty(user) || string.IsNullOrEmpty(pass)) { err = "empty"; return false; }
            string dom = Settings.Get("Domain");
            string u = user.Trim(); string d = dom;
            int bs = u.IndexOf('\\');
            if (bs >= 0) u = u.Substring(bs + 1);
            if (u.IndexOf('@') >= 0) d = null;
            IntPtr tok;
            if (!Native.LogonUser(u, d, pass, 3, 0, out tok)) { err = "LogonUser error " + Marshal.GetLastWin32Error(); return false; }
            try
            {
                WindowsIdentity wi = new WindowsIdentity(tok);
                SecurityIdentifier gsid = (SecurityIdentifier)new NTAccount(dom, Settings.Get("Admins")).Translate(typeof(SecurityIdentifier));
                foreach (IdentityReference g in wi.Groups) { if (g.Value == gsid.Value) return true; }
                err = "not in " + Settings.Get("Admins");
                return false;
            }
            finally { Native.CloseHandle(tok); }
        }

        static string NewToken()
        {
            byte[] b = new byte[24];
            using (RNGCryptoServiceProvider r = new RNGCryptoServiceProvider()) r.GetBytes(b);
            return Convert.ToBase64String(b).Replace('+', '-').Replace('/', '_').TrimEnd('=');
        }

        void Handle(HttpListenerContext c)
        {
            try
            {
                string path = c.Request.Url.AbsolutePath;
                string m = c.Request.HttpMethod;
                c.Response.AppendHeader("Cache-Control", "no-store");
                c.Response.AppendHeader("X-Frame-Options", "DENY");
                c.Response.AppendHeader("X-Content-Type-Options", "nosniff");
                c.Response.AppendHeader("Content-Security-Policy", "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'");
                if (path.StartsWith("/api/peer/")) { HandlePeer(c, path); return; }
                if (m == "GET" && (path == "/" || path == "/index.html"))
                {
                    Send(c, 200, File.ReadAllText(Path.Combine(Settings.Install, "index.html")), "text/html; charset=utf-8");
                    return;
                }
                if (path == "/api/login" && m == "POST") { HandleLogin(c); return; }
                Sess s = GetSession(c.Request);
                if (s == null) { SendJson(c, 401, new Dictionary<string, object> { { "error", "signin" } }); return; }
                if (m == "POST" && c.Request.Headers["X-GBC"] != "1") { SendJson(c, 403, new Dictionary<string, object> { { "error", "header" } }); return; }
                if (path == "/api/status" && m == "GET") { SendJson(c, 200, Status(s)); return; }
                if (path == "/api/log" && m == "GET") { SendJson(c, 200, LogBoth(c.Request)); return; }
                if (path == "/api/logfiles" && m == "GET") { SendJson(c, 200, LogFiles(c.Request.QueryString["host"])); return; }
                if (path == "/api/logfile" && m == "GET") { SendJson(c, 200, LogFile(c.Request.QueryString["host"], c.Request.QueryString["name"], ToInt(c.Request.QueryString["n"]))); return; }
                if (path == "/report" && m == "GET")
                {
                    string rn = c.Request.QueryString["name"];
                    string rt = SafeName(rn, new string[] { ".html" }) ? ReadText(Path.Combine(Path.Combine(Settings.Data, "reports"), rn)) : null;
                    if (rt == null) { Send(c, 404, "That report is not here.", "text/plain; charset=utf-8"); return; }
                    Send(c, 200, rt, "text/html; charset=utf-8");
                    return;
                }
                if (path == "/api/logout" && m == "POST")
                {
                    Cookie ck = c.Request.Cookies["gbc"];
                    if (ck != null) lock (SL) { sessions.Remove(ck.Value); }
                    SendJson(c, 200, Result(true, "bye"));
                    return;
                }
                if (path == "/api/action" && m == "POST")
                {
                    Dictionary<string, object> b = Ser.Deserialize<Dictionary<string, object>>(ReadBody(c.Request));
                    string a = S(b, "action");
                    Log.W(s.User + " action " + a);
                    SendJson(c, 200, DoAction(a, false));
                    return;
                }
                if (path == "/api/settings" && m == "POST")
                {
                    Dictionary<string, object> b = Ser.Deserialize<Dictionary<string, object>>(ReadBody(c.Request));
                    Log.W(s.User + " changed settings");
                    ApplySettings(b, false);
                    SendJson(c, 200, Result(true, "Saved."));
                    return;
                }
                SendJson(c, 404, new Dictionary<string, object> { { "error", "not found" } });
            }
            catch (Exception e)
            {
                Log.W("handle: " + e.Message);
                try { SendJson(c, 500, new Dictionary<string, object> { { "error", "server error" } }); } catch (Exception) { }
            }
            finally { try { c.Response.Close(); } catch (Exception) { } }
        }

        void HandleLogin(HttpListenerContext c)
        {
            string ip = c.Request.RemoteEndPoint.Address.ToString();
            lock (SL)
            {
                DateTime until;
                if (locks.TryGetValue(ip, out until) && until > DateTime.Now) { SendJson(c, 429, Result(false, "Too many attempts. Wait a few minutes.")); return; }
            }
            Dictionary<string, object> b = Ser.Deserialize<Dictionary<string, object>>(ReadBody(c.Request));
            string err;
            if (!CheckLogin(S(b, "u"), S(b, "p"), out err))
            {
                Log.W("sign-in failed for " + S(b, "u") + " from " + ip + ": " + err);
                Thread.Sleep(1000);
                lock (SL)
                {
                    int n; fails.TryGetValue(ip, out n); n++;
                    fails[ip] = n;
                    if (n >= 5) { locks[ip] = DateTime.Now.AddMinutes(5); fails[ip] = 0; }
                }
                SendJson(c, 401, Result(false, "Sign-in failed."));
                return;
            }
            string tok = NewToken();
            lock (SL)
            {
                fails[ip] = 0;
                sessions[tok] = new Sess { User = S(b, "u"), Exp = DateTime.Now.AddHours(8) };
            }
            Log.W(S(b, "u") + " signed in from " + ip);
            c.Response.AppendHeader("Set-Cookie", "gbc=" + tok + "; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=28800");
            SendJson(c, 200, Result(true, "ok"));
        }

        void HandlePeer(HttpListenerContext c, string path)
        {
            string body = c.Request.HttpMethod == "POST" ? ReadBody(c.Request) : "";
            if (!VerifyPeer(c.Request, path, body)) { SendJson(c, 403, Result(false, "peer auth")); return; }
            if (path == "/api/peer/hello")
            {
                Dictionary<string, object> h = new Dictionary<string, object>();
                h["host"] = Self; h["engine"] = Eng.Running ? Eng.Mode : "";
                Dictionary<string, object> st = ReadDict(StatePath);
                h["status"] = st == null ? "Idle" : S(st, "Status");
                SendJson(c, 200, h);
            }
            else if (path == "/api/peer/state")
            {
                if (Eng.Running) { SendJson(c, 409, Result(false, "busy")); return; }
                Dictionary<string, object> inc = Ser.Deserialize<Dictionary<string, object>>(body);
                Dictionary<string, object> loc = ReadDict(StatePath);
                if (loc != null && string.CompareOrdinal(S(inc, "Updated"), S(loc, "Updated")) < 0) { SendJson(c, 409, Result(false, "older")); return; }
                WriteText(StatePath, body);
                lastPushed = S(inc, "Updated");
                SendJson(c, 200, Result(true, "stored"));
            }
            else if (path == "/api/peer/takeover")
            {
                if (Eng.Running) { SendJson(c, 409, Result(false, "busy")); return; }
                Dictionary<string, object> inc = Ser.Deserialize<Dictionary<string, object>>(body);
                WriteText(StatePath, body);
                lastPushed = S(inc, "Updated");
                lastAuto = DateTime.Now;
                bool ok = Eng.Start("Cycle", true);
                Log.W("takeover requested: " + (ok ? "started" : "engine busy"));
                SendJson(c, ok ? 200 : 409, Result(ok, ok ? "started" : "busy"));
            }
            else if (path == "/api/peer/log")
            {
                Dictionary<string, object> b = Ser.Deserialize<Dictionary<string, object>>(body);
                int mx = ToInt(S(b, "max"));
                if (mx <= 0) mx = 400;
                if (mx > 2000) mx = 2000;
                SendJson(c, 200, Eng.LinesAfter(ToLong(S(b, "since")), mx));
            }
            else if (path == "/api/peer/logfiles")
            {
                Dictionary<string, object> d = new Dictionary<string, object>();
                d["ok"] = true; d["files"] = ListFiles("logs", "*.log", 80);
                SendJson(c, 200, d);
            }
            else if (path == "/api/peer/logfile")
            {
                Dictionary<string, object> b = Ser.Deserialize<Dictionary<string, object>>(body);
                Dictionary<string, object> d = ReadLogLines(S(b, "name"), ToInt(S(b, "n")));
                d["ok"] = !d.ContainsKey("error");
                SendJson(c, 200, d);
            }
            else if (path == "/api/peer/config")
            {
                ApplySettings(Ser.Deserialize<Dictionary<string, object>>(body), true);
                SendJson(c, 200, Result(true, "stored"));
            }
            else if (path == "/api/peer/action")
            {
                Dictionary<string, object> b = Ser.Deserialize<Dictionary<string, object>>(body);
                SendJson(c, 200, DoAction(S(b, "action"), true));
            }
            else SendJson(c, 404, Result(false, "unknown"));
        }

        Dictionary<string, object> Status(Sess s)
        {
            Dictionary<string, object> d = new Dictionary<string, object>();
            d["user"] = s.User; d["self"] = Self; d["peerName"] = PeerName; d["starter"] = Settings.Get("Starter");
            object st = null; object ck = null;
            string t = ReadText(StatePath); if (!string.IsNullOrEmpty(t)) { try { st = Ser.DeserializeObject(t); } catch (Exception) { } }
            t = ReadText(CheckPath); if (!string.IsNullOrEmpty(t)) { try { ck = Ser.DeserializeObject(t); } catch (Exception) { } }
            d["state"] = st; d["check"] = ck;
            Dictionary<string, object> en = new Dictionary<string, object>();
            en["running"] = Eng.Running; en["mode"] = Eng.Mode; en["since"] = Eng.Since.ToString("s");
            d["engine"] = en;
            d["peerOk"] = peerOk;
            string expected = "";
            Dictionary<string, object> sd = ReadDict(StatePath);
            if (sd != null && (S(sd, "Status") == "Running" || S(sd, "Status") == "Handoff"))
            {
                string rebooting = HostOfPhase(S(sd, "Phase"));
                if (rebooting.Length > 0 && Same(rebooting, PeerName)) expected = rebooting;
            }
            d["peerExpected"] = expected;
            object pi = null;
            if (peerInfo.Length > 0) { try { pi = Ser.DeserializeObject(peerInfo); } catch (Exception) { } }
            d["peer"] = pi;
            d["nextCheck"] = nextCheck == DateTime.MinValue ? "" : nextCheck.ToString("s");
            List<object> hist = new List<object>();
            string ht = ReadText(Path.Combine(Settings.Data, "history.jsonl"));
            if (ht != null)
            {
                string[] lines = ht.Split(new char[] { '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = Math.Max(0, lines.Length - 30); i < lines.Length; i++)
                { try { hist.Add(Ser.DeserializeObject(lines[i].Trim())); } catch (Exception) { } }
            }
            hist.Reverse();
            d["history"] = hist;
            object hl = null;
            t = ReadText(Path.Combine(Settings.Data, "health.json"));
            if (!string.IsNullOrEmpty(t)) { try { hl = Ser.DeserializeObject(t); } catch (Exception) { } }
            d["health"] = hl;
            d["reports"] = ListFiles("reports", "*.html", 40);
            d["build"] = Build; d["svcStarted"] = Started.ToString("s");
            Dictionary<string, object> sv = new Dictionary<string, object>();
            foreach (string k in Settings.Shared)
            {
                if (Settings.IsSecret(k)) { sv[k] = ""; sv[k + "Set"] = Settings.Get(k).Length > 0; }
                else sv[k] = Settings.Get(k);
            }
            d["settings"] = sv;
            return d;
        }
    }

    static class Program
    {
        static int Main(string[] args)
        {
            if (args.Length >= 2 && args[0] == "grantlogon")
            {
                try { Native.GrantLogonRight(args[1]); Console.WriteLine("granted"); return 0; }
                catch (Exception e) { Console.WriteLine("failed: " + e.Message); return 1; }
            }
            if (args.Length >= 1 && args[0] == "console")
            {
                Svc s = new Svc();
                s.Begin();
                Console.WriteLine("Running. Press Enter to stop.");
                Console.ReadLine();
                s.End();
                return 0;
            }
            ServiceBase.Run(new Svc());
            return 0;
        }
    }
}
