package dev.bookq.poccmp

import io.ktor.client.HttpClient
import io.ktor.client.plugins.DefaultRequest
import io.ktor.client.request.get
import io.ktor.client.request.put
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.contentType
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

const val DEFAULT_SERVER_URL = "https://bookq-dev.mats.dpdns.org"

@Serializable
data class TreeNode(
    val name: String,
    val type: String,
    val children: List<TreeNode>? = null,
    val thumb: String? = null,
) {
    val isFolder: Boolean get() = type == "folder"
    val isImage: Boolean get() = type == "image"
    val childList: List<TreeNode> get() = children.orEmpty()
    val isLeaf: Boolean get() = isFolder && (childList.any { it.isImage } || childList.isEmpty())
}

@Serializable
private data class TreeResponse(val nodes: List<TreeNode>)

@Serializable
private data class ImagesResponse(val images: List<String>)

data class PageRef(val name: String, val folder: String)

private val json = Json { ignoreUnknownKeys = true }

private val unreserved = BooleanArray(128).also { table ->
    for (c in 'A'..'Z') table[c.code] = true
    for (c in 'a'..'z') table[c.code] = true
    for (c in '0'..'9') table[c.code] = true
    for (c in "-_.!~*'()") table[c.code] = true
}
private const val HEX = "0123456789ABCDEF"

fun encodeSegment(segment: String): String {
    val bytes = segment.encodeToByteArray()
    val out = StringBuilder(bytes.size + 8)
    for (byte in bytes) {
        val u = byte.toInt() and 0xff
        if (u < 128 && unreserved[u]) out.append(u.toChar())
        else out.append('%').append(HEX[u shr 4]).append(HEX[u and 0x0f])
    }
    return out.toString()
}

fun encodePath(path: String): String = path.split('/').joinToString("/", transform = ::encodeSegment)

// Cloudflare Access service token config for the dev tunnel (#728).
// Empty means no Access headers are sent — the app then only works where
// Access is not enforced. Values arrive at runtime (Android intent extras /
// iOS host app config) so the secret is never committed.
class BookqApi(
    val baseUrl: String,
    val cfAccessClientId: String = "",
    val cfAccessClientSecret: String = "",
) {
    val client = HttpClient {
        install(DefaultRequest) {
            if (cfAccessClientId.isNotEmpty() && cfAccessClientSecret.isNotEmpty()) {
                headers.append("CF-Access-Client-Id", cfAccessClientId)
                headers.append("CF-Access-Client-Secret", cfAccessClientSecret)
            }
        }
    }
    private val root = baseUrl.trimEnd('/')

    suspend fun tree(): List<TreeNode> {
        val text = client.get("$root/api/v1/tree").bodyAsText()
        return json.decodeFromString<TreeResponse>(text).nodes
    }

    suspend fun images(folder: String): List<String> {
        val text = client.get("$root/api/v1/images?folder=${encodeSegment(folder)}").bodyAsText()
        return json.decodeFromString<ImagesResponse>(text).images
    }

    suspend fun putPosition(folder: String, page: Int, total: Int) {
        client.put("$root/api/v1/reading-positions?folder=${encodeSegment(folder)}") {
            contentType(ContentType.Application.Json)
            setBody("""{"page":$page,"total":$total,"ts":${currentTimeMillis()}}""")
        }.bodyAsText()
    }

    fun imageUrl(folder: String, name: String): String {
        val joined = if (folder.isEmpty()) name else "$folder/$name"
        return "$root/image/${encodePath(joined)}"
    }
}

expect fun currentTimeMillis(): Long
