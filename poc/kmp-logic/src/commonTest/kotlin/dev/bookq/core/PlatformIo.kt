package dev.bookq.core

/** PoC test IO — the vectors live outside the sandboxed test runtime, so
 *  platform file access is needed. This is itself a measurement point: how
 *  much shim does trivial IO cost in KMP. */
expect fun readTextFile(path: String): String?

expect fun getenvOrNull(name: String): String?

/** Locate `api/vectors`: env override first, then walk-up candidates that
 *  cover gradle-run working directories (project dir and below). */
fun vectorsDir(): String {
    getenvOrNull("BOOKQ_VECTORS_DIR")?.let { return it.trimEnd('/') }
    val candidates = listOf(
        "../../api/vectors",
        "../api/vectors",
        "api/vectors",
        "../../../api/vectors",
    )
    for (c in candidates) {
        if (readTextFile("$c/work-chapters.json") != null) return c
    }
    error("api/vectors not found — set BOOKQ_VECTORS_DIR")
}
