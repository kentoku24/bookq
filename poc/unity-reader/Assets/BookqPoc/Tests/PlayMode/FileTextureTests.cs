using System;
using System.Collections;
using System.IO;
using NUnit.Framework;
using UnityEngine;
using UnityEngine.Networking;
using UnityEngine.TestTools;

public sealed class FileTextureTests {
    // 1x1 transparent PNG. The test is about the file-URL/download-handler
    // path, not image content.
    private const string PngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";

    [UnityTest]
    public IEnumerator LocalFileTextureLoadsThroughDownloadHandlerTexture() {
        var path = Path.Combine(Application.persistentDataPath, "bookq-file-texture-test.png");
        File.WriteAllBytes(path, Convert.FromBase64String(PngBase64));
        using var req = ImagePipeline.CreateTextureRequest(new Uri(path).AbsoluteUri);
        yield return req.SendWebRequest();
        Assert.AreEqual(UnityWebRequest.Result.Success, req.result, req.error);
        var texture = ((DownloadHandlerTexture)req.downloadHandler).texture;
        Assert.NotNull(texture);
        if (texture != null) {
            Assert.AreEqual(1, texture.mipmapCount, "PoC page textures must not allocate a mip chain");
            UnityEngine.Object.Destroy(texture);
        }
    }

    // The stock/parity settled tier can pass a GIF through unchanged. The
    // normalized width tier protects webp, but GIF is part of the server's
    // passthrough set, so the Unity decoder boundary must be explicit rather
    // than discovered as a missing page during the format_work measurement.
    private const string GifBase64 = "R0lGODdhAgACAIEAAP8AAAAAAAAAAAAAACwAAAAAAgACAAAIBgABCAQQEAA7";
    private const string WebPBase64 = "UklGRjwAAABXRUJQVlA4IDAAAADQAQCdASoCAAIAAUAmJaACdLoB+AADsAD+8ut//NgVzXPv9//S4P0uD9Lg/9KQAAA=";

    [UnityTest]
    public IEnumerator GifOriginalTextureBoundaryIsExplicit() {
        yield return TextureFormatIsUnsupported("gif", GifBase64);
    }

    [UnityTest]
    public IEnumerator WebPOriginalTextureBoundaryIsExplicit() {
        // Width-normalized renditions keep webp away from Unity. Pin the
        // current decoder boundary explicitly: original webp/gif bytes are not
        // decodable through DownloadHandlerTexture in this Unity version, so a
        // parity-arm failure must be counted rather than silently hidden.
        yield return TextureFormatIsUnsupported("webp", WebPBase64);
    }

    private static IEnumerator TextureFormatIsUnsupported(string extension, string base64) {
        var path = Path.Combine(Application.persistentDataPath, "bookq-file-texture-test." + extension);
        File.WriteAllBytes(path, Convert.FromBase64String(base64));
        using var req = ImagePipeline.CreateTextureRequest(new Uri(path).AbsoluteUri);
        yield return req.SendWebRequest();
        Assert.AreEqual(UnityWebRequest.Result.DataProcessingError, req.result, req.error);
        Assert.IsNull(((DownloadHandlerTexture)req.downloadHandler).texture,
            "Unity gained original ." + extension + " decode support; revisit the parity-tier boundary");
    }

}
