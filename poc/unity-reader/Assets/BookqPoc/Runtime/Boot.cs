using UnityEngine;

public static class BookqPocBoot {
    [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.AfterSceneLoad)]
    private static void StartPoc() {
        if (Object.FindFirstObjectByType<PocAppController>() != null) return;
        var go = new GameObject("BookqPoc");
        Object.DontDestroyOnLoad(go);
        go.AddComponent<PocAppController>();
    }
}
