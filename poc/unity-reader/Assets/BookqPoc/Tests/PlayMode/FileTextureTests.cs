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
}
