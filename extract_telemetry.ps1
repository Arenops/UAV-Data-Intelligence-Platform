# ============================================================================
# extract_telemetry.ps1 — 无人机媒体遥测提取器
#
# 功能：
#   扫描数据根目录下所有飞行架次（DJI_*/1-RGB、2-Zoom、3-IR、4-M3M 等），
#   从照片 EXIF/XMP（drone-dji 标签）与视频 SRT 字幕中提取：
#   GPS 坐标、海拔、云台姿态、RTK 状态、激光测距、相机标定等，
#   输出 4 个紧凑 JSON 索引到 data\ 目录：
#     photos.json  — 全部有 GPS 的照片（列式存储，体积小加载快）
#     videos.json  — 视频 SRT 遥测轨迹（pts 数组）
#     flights.json — 按架次聚合的统计
#     summary.json — 全局摘要
#
# 用法：
#   powershell -File extract_telemetry.ps1                      # 默认参数
#   powershell -File extract_telemetry.ps1 -DataRoot D:\UAVData # 指定数据根目录
#
# 依赖：Windows PowerShell 5.1+；首次扫描 1TB+ 媒体约需 15–30 分钟
# ============================================================================
param(
    # 待扫描的无人机媒体数据根目录（其下为按架次命名的子目录）
    [string]$DataRoot = "C:\Data\20261130",
    # JSON 输出目录：默认取脚本同级的 data\ 子目录，克隆后可直接使用
    [string]$OutDir = (Join-Path $PSScriptRoot "data")
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$csCode = @"
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

public class PhotoRecord
{
    public int id;
    public string relPath;
    public string flight;
    public string subDir;
    public string name;
    public string kind; // rgb_m4t, rgb_m3m, rgb_other, ms_station
    public string model;
    public string product;
    public string src;
    public string ts;
    public long size;
    public double lat;
    public double lon;
    public double absAlt;
    public double relAlt;
    public double gYaw;
    public double gPitch;
    public double gRoll;
    public double fYaw;
    public double fPitch;
    public double fRoll;
    public string gpsStatus;
    public int rtkFlag;
    public double rtkStdH;
    public double rtkStdV;
    public double lrfDist;
    public double lrfLat;
    public double lrfLon;
    public double lrfAbsAlt;
    public double calFocalPx;
    public double focal35;
    public int imgW;
    public int imgH;
    public int msBands;
    public bool hasGeo;
}

public class VideoTrack
{
    public string relPath;
    public string flight;
    public string name;
    public long size;
    public int durationSec;
    public double avgAlt;
    public List<double[]> pts = new List<double[]>(); // [lon, lat, absAlt, relAlt, yaw, pitch, tSec]
}

public static class DroneExtractor
{
    static readonly Regex RxAttr = new Regex(@"drone-dji:([A-Za-z0-9_]+)=""([^""]*)""", RegexOptions.Compiled);
    static readonly Regex RxModel = new Regex(@"tiff:Model=""([^""]*)""", RegexOptions.Compiled);
    static readonly Regex RxDate = new Regex(@"xmp:CreateDate=""([^""]*)""", RegexOptions.Compiled);
    static readonly Regex RxSrtLat = new Regex(@"\[latitude:\s*(-?\d+(?:\.\d+)?)\]", RegexOptions.Compiled);
    static readonly Regex RxSrtLon = new Regex(@"\[longitude:\s*(-?\d+(?:\.\d+)?)\]", RegexOptions.Compiled);
    static readonly Regex RxSrtRelAlt = new Regex(@"\[rel_alt:\s*(-?\d+(?:\.\d+)?)\s+abs_alt:\s*(-?\d+(?:\.\d+)?)\]", RegexOptions.Compiled);
    static readonly Regex RxSrtGb = new Regex(@"\[gb_yaw:\s*(-?\d+(?:\.\d+)?)\s+gb_pitch:\s*(-?\d+(?:\.\d+)?)\s+gb_roll:\s*(-?\d+(?:\.\d+)?)\]", RegexOptions.Compiled);
    static readonly Regex RxSrtTime = new Regex(@"(\d{2}):(\d{2}):(\d{2}),(\d{3})\s*-->", RegexOptions.Compiled);

    static double ParseD(Dictionary<string, string> d, string k, double def = double.NaN)
    {
        string v;
        if (d.TryGetValue(k, out v) && !string.IsNullOrWhiteSpace(v))
        {
            double res;
            if (double.TryParse(v.Trim().TrimStart('+'), NumberStyles.Float, CultureInfo.InvariantCulture, out res))
                return res;
        }
        return def;
    }

    static int ParseI(Dictionary<string, string> d, string k, int def = 0)
    {
        string v;
        if (d.TryGetValue(k, out v) && !string.IsNullOrWhiteSpace(v))
        {
            int res;
            if (int.TryParse(v.Trim().TrimStart('+'), NumberStyles.Integer, CultureInfo.InvariantCulture, out res))
                return res;
        }
        return def;
    }

    static void ParseJpegDimensions(byte[] buf, int len, out int w, out int h)
    {
        w = 0; h = 0;
        int i = 2;
        if (len < 4 || buf[0] != 0xFF || buf[1] != 0xD8) return;
        while (i + 9 < len)
        {
            if (buf[i] != 0xFF) { i++; continue; }
            byte marker = buf[i + 1];
            if (marker == 0xFF) { i++; continue; }
            if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) { i += 2; continue; }
            if (marker == 0xDA || marker == 0xD9) break;
            int segLen = (buf[i + 2] << 8) + buf[i + 3];
            if (segLen < 2) break;
            if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2)
            {
                h = (buf[i + 5] << 8) + buf[i + 6];
                w = (buf[i + 7] << 8) + buf[i + 8];
                return;
            }
            i += 2 + segLen;
        }
    }

    // Minimal TIFF EXIF check for width/height (tag 256/257) if little-endian
    static void ParseTiffDimensions(byte[] buf, int len, out int w, out int h)
    {
        w = 0; h = 0;
        if (len < 16) return;
        bool le = (buf[0] == 'I' && buf[1] == 'I');
        bool be = (buf[0] == 'M' && buf[1] == 'M');
        if (!le && !be) return;
        Func<int, ushort> r16 = (off) => le ? (ushort)(buf[off] | (buf[off + 1] << 8)) : (ushort)((buf[off] << 8) | buf[off + 1]);
        Func<int, uint> r32 = (off) => le
            ? (uint)(buf[off] | (buf[off + 1] << 8) | (buf[off + 2] << 16) | (buf[off + 3] << 24))
            : (uint)((buf[off] << 24) | (buf[off + 1] << 16) | (buf[off + 2] << 8) | buf[off + 3]);
        int ifd = (int)r32(4);
        if (ifd <= 0 || ifd + 2 >= len) return;
        int n = r16(ifd);
        for (int k = 0; k < n; k++)
        {
            int pos = ifd + 2 + k * 12;
            if (pos + 12 > len) break;
            ushort tag = r16(pos);
            ushort type = r16(pos + 2);
            if (tag == 256 || tag == 257)
            {
                int val = (type == 3) ? r16(pos + 8) : (int)r32(pos + 8);
                if (tag == 256) w = val;
                if (tag == 257) h = val;
            }
        }
    }

    static byte[] ReadHeader(string path, int maxBytes)
    {
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 4096))
        {
            int toRead = (int)Math.Min(maxBytes, fs.Length);
            byte[] buf = new byte[toRead];
            int read = 0;
            while (read < toRead)
            {
                int r = fs.Read(buf, read, toRead - read);
                if (r <= 0) break;
                read += r;
            }
            if (read != toRead) Array.Resize(ref buf, read);
            return buf;
        }
    }

    static string RelTo(string root, string full)
    {
        string r = root.TrimEnd('\\', '/') + "\\";
        if (full.StartsWith(r, StringComparison.OrdinalIgnoreCase))
            return full.Substring(r.Length);
        return full;
    }

    static void SplitFlight(string rel, out string flight, out string subDir)
    {
        var parts = rel.Split(new char[] { '\\', '/' }, StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length >= 3)
        {
            // e.g. 20261125\DJI_202611251031_016_双堡松材线虫\file.JPG
            flight = parts[0] + "/" + parts[1];
            subDir = parts[0];
        }
        else if (parts.Length == 2)
        {
            flight = parts[0];
            subDir = parts[0];
        }
        else
        {
            flight = "root";
            subDir = "root";
        }
    }

    static string Esc(string s)
    {
        if (string.IsNullOrEmpty(s)) return "";
        var sb = new StringBuilder(s.Length + 4);
        foreach (char c in s)
        {
            if (c == '\\') sb.Append("\\\\");
            else if (c == '"') sb.Append("\\\"");
            else if (c == '\r' || c == '\n' || c == '\t') sb.Append(' ');
            else if (c < 32) continue;
            else sb.Append(c);
        }
        return sb.ToString();
    }

    static string Num(double v, int dec)
    {
        if (double.IsNaN(v) || double.IsInfinity(v)) return "null";
        return Math.Round(v, dec).ToString(CultureInfo.InvariantCulture);
    }

    public static void Run(string root, string outDir)
    {
        var t0 = DateTime.UtcNow;
        var allFiles = Directory.EnumerateFiles(root, "*.*", SearchOption.AllDirectories).ToList();

        var jpgFiles = new List<string>();
        var msGFiles = new List<string>();
        var srtFiles = new List<string>();
        var mp4Map = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        var extStats = new Dictionary<string, long[]>(StringComparer.OrdinalIgnoreCase); // [count, bytes]
        var msStationBands = new ConcurrentDictionary<string, int>(StringComparer.OrdinalIgnoreCase);

        foreach (var f in allFiles)
        {
            string ext = Path.GetExtension(f).ToUpperInvariant();
            long len = 0;
            try { len = new FileInfo(f).Length; } catch { }
            long[] st;
            if (!extStats.TryGetValue(ext, out st)) { st = new long[2]; extStats[ext] = st; }
            st[0]++; st[1] += len;

            if (ext == ".JPG" || ext == ".JPEG") jpgFiles.Add(f);
            else if (ext == ".TIF" || ext == ".TIFF")
            {
                string nm = Path.GetFileNameWithoutExtension(f);
                if (nm.EndsWith("_MS_G", StringComparison.OrdinalIgnoreCase))
                    msGFiles.Add(f);
                // group prefix e.g. path without _G/_R/_RE/_NIR
                int idx = nm.LastIndexOf("_MS_", StringComparison.OrdinalIgnoreCase);
                if (idx > 0)
                {
                    string key = Path.Combine(Path.GetDirectoryName(f), nm.Substring(0, idx));
                    msStationBands.AddOrUpdate(key, 1, (k, v) => v + 1);
                }
            }
            else if (ext == ".SRT") srtFiles.Add(f);
            else if (ext == ".MP4" || ext == ".MOV") mp4Map[f] = len;
        }

        Console.WriteLine(string.Format("Scanned {0} files: {1} JPG, {2} MS_G TIF, {3} SRT, {4} MP4/MOV",
            allFiles.Count, jpgFiles.Count, msGFiles.Count, srtFiles.Count, mp4Map.Count));

        var targets = new List<Tuple<string, bool>>(jpgFiles.Count + msGFiles.Count);
        foreach (var f in jpgFiles) targets.Add(Tuple.Create(f, false));
        foreach (var f in msGFiles) targets.Add(Tuple.Create(f, true));

        var bag = new ConcurrentBag<PhotoRecord>();
        int processed = 0;

        Parallel.ForEach(targets, new ParallelOptions { MaxDegreeOfParallelism = Math.Max(4, Environment.ProcessorCount) }, item =>
        {
            string path = item.Item1;
            bool isMs = item.Item2;
            try
            {
                var fi = new FileInfo(path);
                byte[] buf = ReadHeader(path, 65536);
                string txt = Encoding.ASCII.GetString(buf);
                int xmpIdx = txt.IndexOf("<x:xmpmeta", StringComparison.Ordinal);
                if (xmpIdx < 0 && fi.Length > 65536)
                {
                    buf = ReadHeader(path, 262144);
                    txt = Encoding.ASCII.GetString(buf);
                    xmpIdx = txt.IndexOf("<x:xmpmeta", StringComparison.Ordinal);
                }

                var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                string model = "";
                string createDate = "";
                if (xmpIdx >= 0)
                {
                    int xmpEnd = txt.IndexOf("</x:xmpmeta>", xmpIdx, StringComparison.Ordinal);
                    string xmp = xmpEnd > xmpIdx ? txt.Substring(xmpIdx, xmpEnd - xmpIdx + 12) : txt.Substring(xmpIdx);
                    foreach (Match m in RxAttr.Matches(xmp))
                        d[m.Groups[1].Value] = m.Groups[2].Value;
                    var mm = RxModel.Match(xmp);
                    if (mm.Success) model = mm.Groups[1].Value;
                    var md = RxDate.Match(xmp);
                    if (md.Success) createDate = md.Groups[1].Value;
                }

                int imgW = 0, imgH = 0;
                if (isMs) ParseTiffDimensions(buf, buf.Length, out imgW, out imgH);
                else ParseJpegDimensions(buf, buf.Length, out imgW, out imgH);

                double lat = ParseD(d, "GpsLatitude");
                double lon = ParseD(d, "GpsLongitude");
                double absAlt = ParseD(d, "AbsoluteAltitude", 0);
                double relAlt = ParseD(d, "RelativeAltitude", 0);
                bool hasGeo = !double.IsNaN(lat) && !double.IsNaN(lon) && Math.Abs(lat) > 0.01 && Math.Abs(lon) > 0.01;

                string rel = RelTo(root, path);
                string flight, subDir;
                SplitFlight(rel, out flight, out subDir);

                string dm;
                if (!d.TryGetValue("DroneModel", out dm) || string.IsNullOrEmpty(dm)) dm = model;
                string pn;
                if (!d.TryGetValue("ProductName", out pn) || string.IsNullOrEmpty(pn)) pn = dm;
                string src;
                if (!d.TryGetValue("ImageSource", out src)) src = "";
                string gps;
                if (!d.TryGetValue("GpsStatus", out gps)) gps = "";

                double rtkLat = ParseD(d, "RtkStdLat", 0);
                double rtkLon = ParseD(d, "RtkStdLon", 0);
                double rtkH = Math.Sqrt(rtkLat * rtkLat + rtkLon * rtkLon);
                double rtkV = ParseD(d, "RtkStdHgt", 0);

                string kind = "rgb_other";
                int bands = 1;
                if (isMs)
                {
                    kind = "ms_station";
                    string nm = Path.GetFileNameWithoutExtension(path);
                    int idx = nm.LastIndexOf("_MS_", StringComparison.OrdinalIgnoreCase);
                    if (idx > 0)
                    {
                        string key = Path.Combine(Path.GetDirectoryName(path), nm.Substring(0, idx));
                        msStationBands.TryGetValue(key, out bands);
                    }
                    if (bands < 1) bands = 4;
                }
                else if (dm.IndexOf("M4T", StringComparison.OrdinalIgnoreCase) >= 0) kind = "rgb_m4t";
                else if (dm.IndexOf("M3M", StringComparison.OrdinalIgnoreCase) >= 0) kind = "rgb_m3m";
                else if (dm.IndexOf("M4E", StringComparison.OrdinalIgnoreCase) >= 0) kind = "rgb_m4e";
                else if (dm.IndexOf("M3E", StringComparison.OrdinalIgnoreCase) >= 0) kind = "rgb_m3e";
                else if (dm.IndexOf("M3T", StringComparison.OrdinalIgnoreCase) >= 0) kind = "rgb_m3t";

                var rec = new PhotoRecord
                {
                    relPath = rel.Replace('\\', '/'),
                    flight = flight,
                    subDir = subDir,
                    name = Path.GetFileName(path),
                    kind = kind,
                    model = dm ?? "",
                    product = pn ?? "",
                    src = src ?? "",
                    ts = createDate ?? "",
                    size = fi.Length,
                    lat = hasGeo ? lat : double.NaN,
                    lon = hasGeo ? lon : double.NaN,
                    absAlt = absAlt,
                    relAlt = relAlt,
                    gYaw = ParseD(d, "GimbalYawDegree", 0),
                    gPitch = ParseD(d, "GimbalPitchDegree", -90),
                    gRoll = ParseD(d, "GimbalRollDegree", 0),
                    fYaw = ParseD(d, "FlightYawDegree", 0),
                    fPitch = ParseD(d, "FlightPitchDegree", 0),
                    fRoll = ParseD(d, "FlightRollDegree", 0),
                    gpsStatus = gps ?? "",
                    rtkFlag = ParseI(d, "RtkFlag", 0),
                    rtkStdH = rtkH,
                    rtkStdV = rtkV,
                    lrfDist = ParseD(d, "LRFTargetDistance", double.NaN),
                    lrfLat = ParseD(d, "LRFTargetLat", double.NaN),
                    lrfLon = ParseD(d, "LRFTargetLon", double.NaN),
                    lrfAbsAlt = ParseD(d, "LRFTargetAbsAlt", double.NaN),
                    calFocalPx = ParseD(d, "CalibratedFocalLength", double.NaN),
                    focal35 = 0,
                    imgW = imgW,
                    imgH = imgH,
                    msBands = bands,
                    hasGeo = hasGeo
                };
                bag.Add(rec);
            }
            catch { }
            int c = Interlocked.Increment(ref processed);
            if (c % 10000 == 0) Console.WriteLine("  Processed " + c + " / " + targets.Count);
        });

        var records = bag.OrderBy(r => r.flight).ThenBy(r => r.ts).ThenBy(r => r.name).ToList();
        for (int i = 0; i < records.Count; i++) records[i].id = i;

        // Parse SRT video tracks (1 point every ~2 seconds for compact 3D trajectory overlay)
        var vTracks = new ConcurrentBag<VideoTrack>();
        Parallel.ForEach(srtFiles, new ParallelOptions { MaxDegreeOfParallelism = Math.Max(4, Environment.ProcessorCount) }, sp =>
        {
            try
            {
                string rel = RelTo(root, sp).Replace('\\', '/');
                string flight, subDir;
                SplitFlight(rel, out flight, out subDir);
                long vSize = 0;
                string mp4Candidate = Path.ChangeExtension(sp, ".MP4");
                if (!mp4Map.TryGetValue(mp4Candidate, out vSize))
                {
                    mp4Candidate = Path.ChangeExtension(sp, ".MOV");
                    mp4Map.TryGetValue(mp4Candidate, out vSize);
                }

                var vt = new VideoTrack { relPath = rel, flight = flight, name = Path.GetFileName(sp), size = vSize };
                int lastSec = -10;
                int curSec = 0;
                double altSum = 0; int altCnt = 0;
                foreach (var line in File.ReadLines(sp))
                {
                    var mt = RxSrtTime.Match(line);
                    if (mt.Success)
                    {
                        curSec = int.Parse(mt.Groups[1].Value) * 3600 + int.Parse(mt.Groups[2].Value) * 60 + int.Parse(mt.Groups[3].Value);
                        if (curSec > vt.durationSec) vt.durationSec = curSec;
                        continue;
                    }
                    if (curSec - lastSec < 2) continue;
                    if (!line.Contains("[latitude:")) continue;
                    var mLat = RxSrtLat.Match(line);
                    var mLon = RxSrtLon.Match(line);
                    if (!mLat.Success || !mLon.Success) continue;
                    double lat = double.Parse(mLat.Groups[1].Value, CultureInfo.InvariantCulture);
                    double lon = double.Parse(mLon.Groups[1].Value, CultureInfo.InvariantCulture);
                    if (Math.Abs(lat) < 0.01 || Math.Abs(lon) < 0.01) continue;
                    double relA = 0, absA = 0, yaw = 0, pitch = -90;
                    var mAlt = RxSrtRelAlt.Match(line);
                    if (mAlt.Success)
                    {
                        relA = double.Parse(mAlt.Groups[1].Value, CultureInfo.InvariantCulture);
                        absA = double.Parse(mAlt.Groups[2].Value, CultureInfo.InvariantCulture);
                    }
                    var mGb = RxSrtGb.Match(line);
                    if (mGb.Success)
                    {
                        yaw = double.Parse(mGb.Groups[1].Value, CultureInfo.InvariantCulture);
                        pitch = double.Parse(mGb.Groups[2].Value, CultureInfo.InvariantCulture);
                    }
                    vt.pts.Add(new double[] { lon, lat, absA, relA, yaw, pitch, curSec });
                    altSum += relA; altCnt++;
                    lastSec = curSec;
                }
                if (altCnt > 0) vt.avgAlt = altSum / altCnt;
                if (vt.pts.Count >= 2) vTracks.Add(vt);
            }
            catch { }
        });

        var tracks = vTracks.OrderBy(t => t.flight).ThenBy(t => t.name).ToList();

        // Build flight aggregates
        var flightGroups = records.Where(r => r.hasGeo).GroupBy(r => r.flight).OrderBy(g => g.Key).ToList();
        var sbFlights = new StringBuilder();
        sbFlights.Append('[');
        bool firstF = true;
        foreach (var g in flightGroups)
        {
            if (!firstF) sbFlights.Append(',');
            firstF = false;
            var list = g.ToList();
            double minLat = list.Min(r => r.lat), maxLat = list.Max(r => r.lat);
            double minLon = list.Min(r => r.lon), maxLon = list.Max(r => r.lon);
            double avgAbs = list.Average(r => r.absAlt);
            double avgRel = list.Average(r => r.relAlt);
            int nM4T = list.Count(r => r.kind == "rgb_m4t");
            int nM3M = list.Count(r => r.kind == "rgb_m3m");
            int nMs = list.Count(r => r.kind == "ms_station");
            int nRtk = list.Count(r => r.rtkFlag == 50);
            int nLrf = list.Count(r => !double.IsNaN(r.lrfDist) && r.lrfDist > 1);
            int nOblique = list.Count(r => r.gPitch > -75);
            long totBytes = list.Sum(r => r.size);
            string models = string.Join(", ", list.Select(r => r.model).Where(m => !string.IsNullOrEmpty(m)).Distinct());
            string ts0 = list.Select(r => r.ts).Where(t => !string.IsNullOrEmpty(t)).OrderBy(t => t).FirstOrDefault() ?? "";
            string ts1 = list.Select(r => r.ts).Where(t => !string.IsNullOrEmpty(t)).OrderByDescending(t => t).FirstOrDefault() ?? "";
            int nVid = tracks.Count(t => t.flight == g.Key);
            double cLat = (minLat + maxLat) / 2.0, cLon = (minLon + maxLon) / 2.0;
            sbFlights.Append('{');
            sbFlights.AppendFormat(CultureInfo.InvariantCulture,
                "\"flight\":\"{0}\",\"count\":{1},\"m4t\":{2},\"m3m\":{3},\"ms\":{4},\"rtk\":{5},\"lrf\":{6},\"oblique\":{7},\"videos\":{8},\"bytes\":{9},\"models\":\"{10}\",\"cLat\":{11},\"cLon\":{12},\"minLat\":{13},\"maxLat\":{14},\"minLon\":{15},\"maxLon\":{16},\"avgAbs\":{17},\"avgRel\":{18},\"t0\":\"{19}\",\"t1\":\"{20}\"",
                Esc(g.Key), list.Count, nM4T, nM3M, nMs, nRtk, nLrf, nOblique, nVid, totBytes, Esc(models),
                Num(cLat, 6), Num(cLon, 6), Num(minLat, 6), Num(maxLat, 6), Num(minLon, 6), Num(maxLon, 6),
                Num(avgAbs, 1), Num(avgRel, 1), Esc(ts0), Esc(ts1));
            sbFlights.Append('}');
        }
        sbFlights.Append(']');
        File.WriteAllText(Path.Combine(outDir, "flights.json"), sbFlights.ToString(), new UTF8Encoding(false));

        // Write compact photos.json (columnar/tuple format for ultra-fast load & tiny size!)
        // Fields order documented in "cols"
        var geoRecords = records.Where(r => r.hasGeo).ToList();
        var sbP = new StringBuilder(geoRecords.Count * 150);
        sbP.Append("{\"cols\":[\"id\",\"flight\",\"name\",\"relPath\",\"kind\",\"model\",\"src\",\"ts\",\"size\",\"lon\",\"lat\",\"absAlt\",\"relAlt\",\"gYaw\",\"gPitch\",\"gRoll\",\"fYaw\",\"rtkFlag\",\"rtkStdH\",\"rtkStdV\",\"lrfDist\",\"lrfLon\",\"lrfLat\",\"lrfAbsAlt\",\"calFocalPx\",\"imgW\",\"imgH\",\"msBands\"],\"rows\":[");
        for (int i = 0; i < geoRecords.Count; i++)
        {
            var r = geoRecords[i];
            if (i > 0) sbP.Append(',');
            sbP.Append('[');
            sbP.Append(r.id).Append(',');
            sbP.Append('"').Append(Esc(r.flight)).Append("\",");
            sbP.Append('"').Append(Esc(r.name)).Append("\",");
            sbP.Append('"').Append(Esc(r.relPath)).Append("\",");
            sbP.Append('"').Append(Esc(r.kind)).Append("\",");
            sbP.Append('"').Append(Esc(r.model)).Append("\",");
            sbP.Append('"').Append(Esc(r.src)).Append("\",");
            sbP.Append('"').Append(Esc(r.ts)).Append("\",");
            sbP.Append(r.size).Append(',');
            sbP.Append(Num(r.lon, 7)).Append(',');
            sbP.Append(Num(r.lat, 7)).Append(',');
            sbP.Append(Num(r.absAlt, 2)).Append(',');
            sbP.Append(Num(r.relAlt, 2)).Append(',');
            sbP.Append(Num(r.gYaw, 1)).Append(',');
            sbP.Append(Num(r.gPitch, 1)).Append(',');
            sbP.Append(Num(r.gRoll, 1)).Append(',');
            sbP.Append(Num(r.fYaw, 1)).Append(',');
            sbP.Append(r.rtkFlag).Append(',');
            sbP.Append(Num(r.rtkStdH, 4)).Append(',');
            sbP.Append(Num(r.rtkStdV, 4)).Append(',');
            sbP.Append(Num(r.lrfDist, 2)).Append(',');
            sbP.Append(Num(r.lrfLon, 7)).Append(',');
            sbP.Append(Num(r.lrfLat, 7)).Append(',');
            sbP.Append(Num(r.lrfAbsAlt, 2)).Append(',');
            sbP.Append(Num(r.calFocalPx, 1)).Append(',');
            sbP.Append(r.imgW).Append(',');
            sbP.Append(r.imgH).Append(',');
            sbP.Append(r.msBands);
            sbP.Append(']');
        }
        sbP.Append("]}");
        File.WriteAllText(Path.Combine(outDir, "photos.json"), sbP.ToString(), new UTF8Encoding(false));

        // Write video tracks
        var sbV = new StringBuilder(tracks.Count * 1000);
        sbV.Append('[');
        for (int i = 0; i < tracks.Count; i++)
        {
            var t = tracks[i];
            if (i > 0) sbV.Append(',');
            sbV.Append("{\"flight\":\"").Append(Esc(t.flight))
               .Append("\",\"name\":\"").Append(Esc(t.name))
               .Append("\",\"relPath\":\"").Append(Esc(t.relPath))
               .Append("\",\"size\":").Append(t.size)
               .Append(",\"dur\":").Append(t.durationSec)
               .Append(",\"avgAlt\":").Append(Num(t.avgAlt, 1))
               .Append(",\"pts\":[");
            for (int j = 0; j < t.pts.Count; j++)
            {
                if (j > 0) sbV.Append(',');
                var p = t.pts[j];
                sbV.Append('[').Append(Num(p[0], 6)).Append(',')
                   .Append(Num(p[1], 6)).Append(',')
                   .Append(Num(p[2], 1)).Append(',')
                   .Append(Num(p[3], 1)).Append(',')
                   .Append(Num(p[4], 1)).Append(',')
                   .Append(Num(p[5], 1)).Append(',')
                   .Append((int)p[6]).Append(']');
            }
            sbV.Append("]}");
        }
        sbV.Append(']');
        File.WriteAllText(Path.Combine(outDir, "videos.json"), sbV.ToString(), new UTF8Encoding(false));

        // Summary stats + exact extension breakdown
        var sbS = new StringBuilder();
        long totalBytes = extStats.Values.Sum(v => v[1]);
        var modelsCount = geoRecords.GroupBy(r => string.IsNullOrEmpty(r.model) ? "Unknown" : r.model)
                                    .ToDictionary(g => g.Key, g => g.Count());
        var kindsCount = geoRecords.GroupBy(r => r.kind).ToDictionary(g => g.Key, g => g.Count());
        int totalPhotosScanned = records.Count;
        int totalGeo = geoRecords.Count;
        int totalNoGeo = totalPhotosScanned - totalGeo;
        int totalRtkFixed = geoRecords.Count(r => r.rtkFlag == 50);
        int totalLrfValid = geoRecords.Count(r => !double.IsNaN(r.lrfDist) && r.lrfDist > 1);
        int totalOblique = geoRecords.Count(r => r.gPitch > -75);
        int totalCalFocal = geoRecords.Count(r => !double.IsNaN(r.calFocalPx) && r.calFocalPx > 100);
        double elapsed = (DateTime.UtcNow - t0).TotalSeconds;

        sbS.Append('{');
        sbS.AppendFormat(CultureInfo.InvariantCulture,
            "\"dataRoot\":\"{0}\",\"extractedAt\":\"{1}\",\"elapsedSec\":{2},\"totalFiles\":{3},\"totalBytes\":{4},\"totalPhotosScanned\":{5},\"geoPhotos\":{6},\"noGeoPhotos\":{7},\"flights\":{8},\"videoTracks\":{9},\"rtkFixed\":{10},\"lrfValid\":{11},\"obliqueCount\":{12},\"calFocalCount\":{13},",
            Esc(root), DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"), Num(elapsed, 2), allFiles.Count, totalBytes,
            totalPhotosScanned, totalGeo, totalNoGeo, flightGroups.Count, tracks.Count,
            totalRtkFixed, totalLrfValid, totalOblique, totalCalFocal);
        sbS.Append("\"extensions\":{");
        bool firstE = true;
        foreach (var kv in extStats.OrderByDescending(k => k.Value[1]))
        {
            if (!firstE) sbS.Append(',');
            firstE = false;
            sbS.AppendFormat("\"{0}\":{{\"count\":{1},\"bytes\":{2}}}", Esc(kv.Key), kv.Value[0], kv.Value[1]);
        }
        sbS.Append("},\"models\":{");
        firstE = true;
        foreach (var kv in modelsCount.OrderByDescending(k => k.Value))
        {
            if (!firstE) sbS.Append(',');
            firstE = false;
            sbS.AppendFormat("\"{0}\":{1}", Esc(kv.Key), kv.Value);
        }
        sbS.Append("},\"kinds\":{");
        firstE = true;
        foreach (var kv in kindsCount.OrderByDescending(k => k.Value))
        {
            if (!firstE) sbS.Append(',');
            firstE = false;
            sbS.AppendFormat("\"{0}\":{1}", Esc(kv.Key), kv.Value);
        }
        sbS.Append("}}");
        File.WriteAllText(Path.Combine(outDir, "summary.json"), sbS.ToString(), new UTF8Encoding(false));

        Console.WriteLine(string.Format("DONE in {0:F1}s! GeoPhotos={1}/{2}, Flights={3}, VideoTracks={4}, RTK50={5}, LRF={6}, Oblique={7}",
            elapsed, totalGeo, totalPhotosScanned, flightGroups.Count, tracks.Count, totalRtkFixed, totalLrfValid, totalOblique));
    }
}
"@

Add-Type -TypeDefinition $csCode -Language CSharp
[DroneExtractor]::Run($DataRoot, $OutDir)
Get-ChildItem $OutDir | Select-Object Name, @{N='SizeMB';E={[math]::Round($_.Length/1MB,2)}} | Format-Table -AutoSize
