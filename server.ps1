# ============================================================================
# server.ps1 — UAV Data Intelligence Platform 本地服务器
#
# 功能：
#   1. 静态文件服务：托管 index.html / app.js / styles.css 及 data\*.json 索引
#   2. /api/health ：健康检查（缓存状态）
#   3. /api/thumb  ：用 System.Drawing 实时生成缩略图（带 LRU 内存缓存）
#   4. /api/full   ：从数据盘读取原始照片（原图大图查看）
#
# 用法：
#   powershell -File server.ps1                       # 使用默认参数
#   powershell -File server.ps1 -DataRoot D:\UAVData  # 指定媒体数据根目录
#
# 依赖：Windows PowerShell 5.1+（System.Drawing 为 .NET Framework 内置）
# ============================================================================
param(
    # 无人机媒体数据根目录（其下为 DJI_*/1-RGB、2-Zoom 等飞行子目录）。
    # 数据在别的盘/路径时用 -DataRoot 覆盖；仅浏览 JSON 索引时无需真实媒体。
    [string]$DataRoot = "C:\Data\20261130",
    # Web 根目录：默认取本脚本所在目录，克隆到任意机器均可直接运行
    [string]$WebRoot  = $PSScriptRoot,
    # 监听端口（仅绑定 127.0.0.1，不对外暴露）
    [int]$Port        = 8787
)

$ErrorActionPreference = "Stop"

$csServer = @"
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public class DroneWebServer
{
    private readonly string _dataRoot;
    private readonly string _dataRootNorm;
    private readonly string _webRoot;
    private readonly string _webRootNorm;
    private readonly int _port;
    private readonly HttpListener _listener = new HttpListener();
    private readonly ConcurrentDictionary<string, byte[]> _thumbCache = new ConcurrentDictionary<string, byte[]>();
    private readonly ConcurrentQueue<string> _cacheOrder = new ConcurrentQueue<string>();
    private long _cacheBytes = 0;
    private const long MAX_CACHE_BYTES = 200L * 1024L * 1024L; // 200MB RAM LRU

    private static readonly Dictionary<string, string> MimeTypes = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
    {
        { ".html", "text/html; charset=utf-8" },
        { ".css",  "text/css; charset=utf-8" },
        { ".js",   "application/javascript; charset=utf-8" },
        { ".json", "application/json; charset=utf-8" },
        { ".svg",  "image/svg+xml" },
        { ".png",  "image/png" },
        { ".jpg",  "image/jpeg" },
        { ".jpeg", "image/jpeg" },
        { ".ico",  "image/x-icon" },
        { ".woff2","font/woff2" },
        { ".wasm", "application/wasm" },
        { ".gif",  "image/gif" },
        { ".xml",  "application/xml" },
        { ".cjs",  "application/javascript; charset=utf-8" }
    };

    private static ImageCodecInfo _jpgCodec;

    public DroneWebServer(string dataRoot, string webRoot, int port)
    {
        _dataRoot = Path.GetFullPath(dataRoot);
        _dataRootNorm = _dataRoot.TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
        _webRoot = Path.GetFullPath(webRoot);
        _webRootNorm = _webRoot.TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
        _port = port;
        _jpgCodec = ImageCodecInfo.GetImageDecoders().FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);
    }

    public void Start()
    {
        string prefix = "http://127.0.0.1:" + _port + "/";
        _listener.Prefixes.Add(prefix);
        _listener.Start();
        Console.WriteLine("==========================================================");
        Console.WriteLine("  Drone 3D Viewer Server running at: " + prefix);
        Console.WriteLine("  DataRoot : " + _dataRoot);
        Console.WriteLine("  WebRoot  : " + _webRoot);
        Console.WriteLine("  Press Ctrl+C to stop.");
        Console.WriteLine("==========================================================");

        while (_listener.IsListening)
        {
            try
            {
                var ctx = _listener.GetContext();
                ThreadPool.QueueUserWorkItem(_ => Handle(ctx));
            }
            catch (HttpListenerException) { break; }
            catch (Exception ex) { Console.WriteLine("ERR: " + ex.Message); }
        }
    }

    private static string GetQueryParamUtf8(string rawUrl, string name)
    {
        if (string.IsNullOrEmpty(rawUrl)) return null;
        int qIdx = rawUrl.IndexOf('?');
        if (qIdx < 0) return null;
        string q = rawUrl.Substring(qIdx + 1);
        foreach (string part in q.Split('&'))
        {
            int eq = part.IndexOf('=');
            if (eq <= 0) continue;
            string k = Uri.UnescapeDataString(part.Substring(0, eq).Replace('+', ' '));
            if (k.Equals(name, StringComparison.OrdinalIgnoreCase))
                return Uri.UnescapeDataString(part.Substring(eq + 1).Replace('+', ' '));
        }
        return null;
    }

    private string SafeDataPath(string rel)
    {
        if (string.IsNullOrEmpty(rel)) return null;
        string cleaned = rel.Replace('/', Path.DirectorySeparatorChar).TrimStart(Path.DirectorySeparatorChar);
        string full = Path.GetFullPath(Path.Combine(_dataRoot, cleaned));
        if (!full.StartsWith(_dataRootNorm, StringComparison.OrdinalIgnoreCase)) return null;
        return File.Exists(full) ? full : null;
    }

    private string SafeWebPath(string urlPath)
    {
        string rel = urlPath.TrimStart('/').Replace('/', Path.DirectorySeparatorChar);
        if (string.IsNullOrEmpty(rel)) rel = "index.html";
        string full = Path.GetFullPath(Path.Combine(_webRoot, rel));
        if (!full.StartsWith(_webRootNorm, StringComparison.OrdinalIgnoreCase)) return null;
        return File.Exists(full) ? full : null;
    }

    private byte[] MakeThumbnail(string fullPath, int targetW)
    {
        string ext = Path.GetExtension(fullPath).ToLowerInvariant();
        if (ext == ".tif" || ext == ".tiff")
        {
            // Render fast auto-stretched preview or use System.Drawing fallback
            try
            {
                using (var fs = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                using (var img = Image.FromStream(fs, false, false))
                {
                    return ResizeToJpeg(img, targetW, 82L);
                }
            }
            catch
            {
                // 16-bit multispectral TIFF fallback: generate informative placeholder SVG/JPG
                return MakePlaceholderJpeg(Path.GetFileName(fullPath), "16-bit Multispectral TIF", targetW);
            }
        }

        using (var fs = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        using (var img = Image.FromStream(fs, false, false))
        {
            return ResizeToJpeg(img, targetW, 82L);
        }
    }

    private static byte[] MakePlaceholderJpeg(string title, string subtitle, int targetW)
    {
        int w = Math.Max(320, Math.Min(640, targetW));
        int h = (int)(w * 0.75);
        using (var bmp = new Bitmap(w, h))
        using (var g = Graphics.FromImage(bmp))
        {
            g.Clear(Color.FromArgb(16, 26, 40));
            using (var pen = new Pen(Color.FromArgb(56, 189, 248), 2))
                g.DrawRectangle(pen, 8, 8, w - 16, h - 16);
            using (var f1 = new Font("Segoe UI", 14, FontStyle.Bold))
            using (var f2 = new Font("Segoe UI", 10))
            using (var b1 = new SolidBrush(Color.FromArgb(125, 211, 252)))
            using (var b2 = new SolidBrush(Color.FromArgb(148, 163, 184)))
            using (var sf = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center })
            {
                g.DrawString(subtitle, f1, b1, new RectangleF(20, h / 2 - 40, w - 40, 32), sf);
                g.DrawString(title, f2, b2, new RectangleF(20, h / 2, w - 40, 28), sf);
            }
            using (var ms = new MemoryStream())
            {
                bmp.Save(ms, ImageFormat.Jpeg);
                return ms.ToArray();
            }
        }
    }

    private static byte[] ResizeToJpeg(Image img, int targetW, long quality)
    {
        int w = targetW;
        int h = Math.Max(1, (int)Math.Round(img.Height * ((double)targetW / img.Width)));
        if (img.Width <= targetW) { w = img.Width; h = img.Height; }
        using (var bmp = new Bitmap(w, h, PixelFormat.Format24bppRgb))
        using (var g = Graphics.FromImage(bmp))
        {
            g.InterpolationMode = InterpolationMode.HighQualityBilinear;
            g.CompositingQuality = CompositingQuality.HighSpeed;
            g.SmoothingMode = SmoothingMode.HighSpeed;
            g.DrawImage(img, 0, 0, w, h);
            using (var ms = new MemoryStream())
            {
                if (_jpgCodec != null)
                {
                    var ep = new EncoderParameters(1);
                    ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, quality);
                    bmp.Save(ms, _jpgCodec, ep);
                }
                else bmp.Save(ms, ImageFormat.Jpeg);
                return ms.ToArray();
            }
        }
    }

    private void CachePut(string key, byte[] data)
    {
        if (_thumbCache.TryAdd(key, data))
        {
            _cacheOrder.Enqueue(key);
            long total = Interlocked.Add(ref _cacheBytes, data.Length);
            byte[] oldBytes;
            string oldKey;
            while (total > MAX_CACHE_BYTES && _cacheOrder.TryDequeue(out oldKey))
            {
                if (_thumbCache.TryRemove(oldKey, out oldBytes))
                    total = Interlocked.Add(ref _cacheBytes, -oldBytes.Length);
            }
        }
    }

    private void SendBytes(HttpListenerResponse res, byte[] data, string mime, string cacheControl = null, bool gzip = false, string acceptEnc = "", bool head = false)
    {
        res.ContentType = mime;
        if (cacheControl != null) res.Headers["Cache-Control"] = cacheControl;
        res.ContentLength64 = data.Length;
        if (head) return; // HEAD: headers only, never write a body
        if (gzip && !string.IsNullOrEmpty(acceptEnc) && acceptEnc.IndexOf("gzip", StringComparison.OrdinalIgnoreCase) >= 0)
        {
            using (var ms = new MemoryStream())
            {
                using (var gz = new GZipStream(ms, CompressionLevel.Fastest, true))
                    gz.Write(data, 0, data.Length);
                byte[] comp = ms.ToArray();
                res.Headers["Content-Encoding"] = "gzip";
                res.ContentLength64 = comp.Length;
                res.OutputStream.Write(comp, 0, comp.Length);
                return;
            }
        }
        res.OutputStream.Write(data, 0, data.Length);
    }

    private void Handle(HttpListenerContext ctx)
    {
        var req = ctx.Request;
        var res = ctx.Response;
        res.Headers["Access-Control-Allow-Origin"] = "*";
        try
        {
            string path = req.Url.AbsolutePath;
            string acceptEnc = req.Headers["Accept-Encoding"] ?? "";
            bool isHead = string.Equals(req.HttpMethod, "HEAD", StringComparison.OrdinalIgnoreCase);

            if (path == "/api/health")
            {
                string mb = (_cacheBytes / (1024.0 * 1024.0)).ToString("F2", System.Globalization.CultureInfo.InvariantCulture);
                string json = "{\"status\":\"ok\",\"cacheItems\":" + _thumbCache.Count + ",\"cacheMB\":" + mb + "}";
                SendBytes(res, Encoding.UTF8.GetBytes(json), "application/json; charset=utf-8", head: isHead);
                return;
            }

            if (path == "/api/thumb")
            {
                string rel = GetQueryParamUtf8(req.RawUrl, "path");
                int w = 640;
                int.TryParse(GetQueryParamUtf8(req.RawUrl, "w"), out w);
                w = Math.Max(160, Math.Min(1600, w == 0 ? 640 : w));
                string full = SafeDataPath(rel);
                if (full == null) { res.StatusCode = 404; return; }
                string key = w + ":" + rel;
                byte[] jpg;
                if (!_thumbCache.TryGetValue(key, out jpg))
                {
                    jpg = MakeThumbnail(full, w);
                    CachePut(key, jpg);
                }
                SendBytes(res, jpg, "image/jpeg", "public, max-age=86400", head: isHead);
                return;
            }

            if (path == "/api/full")
            {
                string rel = GetQueryParamUtf8(req.RawUrl, "path");
                string full = SafeDataPath(rel);
                if (full == null) { res.StatusCode = 404; return; }
                string ext = Path.GetExtension(full);
                string mime;
                if (!MimeTypes.TryGetValue(ext, out mime)) mime = "application/octet-stream";
                res.ContentType = mime;
                using (var fs = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                {
                    res.ContentLength64 = fs.Length;
                    if (!isHead) fs.CopyTo(res.OutputStream);
                }
                return;
            }

            string file = SafeWebPath(path);
            if (file == null) { res.StatusCode = 404; SendBytes(res, Encoding.UTF8.GetBytes("Not Found"), "text/plain", head: isHead); return; }
            string fext = Path.GetExtension(file);
            string fmime;
            if (!MimeTypes.TryGetValue(fext, out fmime)) fmime = "application/octet-stream";
            bool doGz = fext.Equals(".json", StringComparison.OrdinalIgnoreCase) || fext.Equals(".js", StringComparison.OrdinalIgnoreCase) || fext.Equals(".css", StringComparison.OrdinalIgnoreCase);
            byte[] bytes = File.ReadAllBytes(file);
            SendBytes(res, bytes, fmime, "no-cache", doGz, acceptEnc, isHead);
        }
        catch (Exception ex)
        {
            try { res.StatusCode = 500; SendBytes(res, Encoding.UTF8.GetBytes(ex.Message), "text/plain"); } catch { }
        }
        finally
        {
            try { res.OutputStream.Close(); } catch { }
        }
    }
}
"@

Add-Type -TypeDefinition $csServer -ReferencedAssemblies System.Drawing, System.Core, System.Net.Http, System.IO.Compression
$srv = New-Object DroneWebServer($DataRoot, $WebRoot, $Port)
$srv.Start()
