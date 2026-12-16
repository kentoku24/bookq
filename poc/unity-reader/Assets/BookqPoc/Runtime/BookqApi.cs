using System;
using System.Collections.Generic;
using System.Text;
using System.Threading.Tasks;
using Newtonsoft.Json;
using UnityEngine.Networking;

public sealed class TreeNode {
    public string name;
    public string type;
    public List<TreeNode> children;
    public string thumb;
    public List<string> thumbs;
    public bool? archive;
    public bool? pdf;
    public string path;
    public string coverUrl;
    public List<string> coverUrls;
    public string kind;
    public string work;
    public bool IsFolder => type == "folder";
    public bool IsImage => type == "image";
}

public sealed class TreeResponse {
    public string kind;
    public List<TreeNode> nodes;
    public int generation;
}

public sealed class ImagesResponse {
    public string folder;
    public List<string> images;
}

public static class ImageUrlEncoding {
    private static bool Unreserved(byte b) {
        return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9')
            || b == '-' || b == '_' || b == '.' || b == '!' || b == '~'
            || b == '*' || b == '\'' || b == '(' || b == ')';
    }

    /// JS encodeURIComponent-compatible per-segment encoding. '/' remains a
    /// separator; every other byte is upper-hex UTF-8 percent encoding.
    public static string EncodeSegment(string segment) {
        var bytes = Encoding.UTF8.GetBytes(segment ?? "");
        var sb = new StringBuilder(bytes.Length * 2);
        foreach (var b in bytes) {
            if (Unreserved(b)) sb.Append((char)b);
            else sb.Append('%').Append(b.ToString("X2"));
        }
        return sb.ToString();
    }

    public static string EncodePath(string path) {
        var parts = (path ?? "").Split('/');
        for (var i = 0; i < parts.Length; i++) parts[i] = EncodeSegment(parts[i]);
        return string.Join("/", parts);
    }
}

public sealed class BookqApi {
    private readonly string baseUrl;
    private readonly string bearerToken;

    public BookqApi(string baseUrl, string bearerToken = "") {
        this.baseUrl = (baseUrl ?? "").TrimEnd('/');
        this.bearerToken = bearerToken ?? "";
    }

    private sealed class Response {
        public long status;
        public byte[] data;
        public string text;
        public Dictionary<string, string> headers;
    }

    private async Task<Response> Send(string url) {
        using var req = UnityWebRequest.Get(url);
        if (!string.IsNullOrEmpty(bearerToken)) req.SetRequestHeader("Authorization", "Bearer " + bearerToken);
        var op = req.SendWebRequest();
        while (!op.isDone) await Task.Yield();
        return new Response {
            status = req.responseCode,
            data = req.downloadHandler?.data,
            text = req.downloadHandler?.text,
            headers = req.GetResponseHeaders()
        };
    }

    private string ApiUrl(string path, string query = null) {
        var url = baseUrl + "/" + path.TrimStart('/');
        if (!string.IsNullOrEmpty(query)) url += "?" + query;
        return url;
    }

    public async Task<TreeResponse> GetTree() {
        for (var attempt = 0; attempt < 20; attempt++) {
            var resp = await Send(ApiUrl("api/v1/tree"));
            if (resp.status == 202) {
                var wait = 2.0;
                if (resp.headers != null && resp.headers.TryGetValue("Retry-After", out var retry)) {
                    double.TryParse(retry, out wait);
                }
                await Task.Delay(TimeSpan.FromSeconds(Math.Max(0.2, wait)));
                continue;
            }
            if (resp.status < 200 || resp.status >= 300) throw new InvalidOperationException($"tree HTTP {resp.status}");
            return JsonConvert.DeserializeObject<TreeResponse>(resp.text);
        }
        throw new InvalidOperationException("tree stayed in 202 rebuild state");
    }

    public async Task<List<string>> GetImages(string folder) {
        var query = "folder=" + UnityWebRequest.EscapeURL(folder);
        var resp = await Send(ApiUrl("api/v1/images", query));
        if (resp.status < 200 || resp.status >= 300) throw new InvalidOperationException($"images HTTP {resp.status}");
        return JsonConvert.DeserializeObject<ImagesResponse>(resp.text).images ?? new List<string>();
    }

    private string EncodedMediaUrl(string endpoint, string folder, string name, int width) {
        var rel = string.IsNullOrEmpty(folder) ? name : folder + "/" + name;
        return baseUrl + "/" + endpoint + "/" + ImageUrlEncoding.EncodePath(rel) + "?w=" + width;
    }

    public string ThumbUrl(string folder, string name, int width) => EncodedMediaUrl("thumb", folder, name, width);
    public string ViewUrl(string folder, string name, int width) => EncodedMediaUrl("view", folder, name, width);
    public string ViewUrlNoWidth(string folder, string name) {
        var rel = string.IsNullOrEmpty(folder) ? name : folder + "/" + name;
        return baseUrl + "/view/" + ImageUrlEncoding.EncodePath(rel);
    }
    public string OriginalUrl(string folder, string name) {
        var rel = string.IsNullOrEmpty(folder) ? name : folder + "/" + name;
        return baseUrl + "/image/" + ImageUrlEncoding.EncodePath(rel);
    }

    /// coverUrl is already server-resolved. Append only the width parameter;
    /// if absent, fall back to the legacy folder-relative thumb name.
    public string CoverUrl(TreeNode node, string folderPath, int width) {
        if (!string.IsNullOrEmpty(node?.coverUrl)) {
            var raw = node.coverUrl;
            Uri uri;
            if (!Uri.TryCreate(raw, UriKind.Absolute, out uri)) {
                uri = new Uri(new Uri(baseUrl + "/"), raw);
            }
            var s = uri.ToString();
            return s + (s.Contains("?") ? "&" : "?") + "w=" + width;
        }
        if (!string.IsNullOrEmpty(node?.thumb)) return ThumbUrl(folderPath, node.thumb, width);
        var first = FirstImage(node);
        return first != null ? ThumbUrl(folderPath, first.name, width) : null;
    }

    public static TreeNode FirstImage(TreeNode node) {
        if (node?.children == null) return null;
        foreach (var child in node.children) if (child.IsImage) return child;
        return null;
    }
}
