package dev.bookq.core.reader

import dev.bookq.core.api.TreeNode
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * PoC facade (#723 Track L) — JSON-in/JSON-out boundary over the shared
 * page-composition logic. Demonstrates the realistic consumption shape a
 * SwiftUI app would use when it does not want to marshal deep object graphs
 * across the ObjC bridge: the server already ships JSON tree models, so the
 * client hands the raw payload over and gets a JSON result back.
 *
 * The typed API (ReaderWork / PageRef / ...) remains directly callable from
 * Swift as well — the facade is an ergonomics layer, not a requirement.
 */
object ReaderPocFacade {

    private val json = Json { ignoreUnknownKeys = true }

    /** Parse a JSON tree payload, assemble chapters for [folder] via
     *  [ReaderWork.chapters], and return a JSON summary:
     *  `{cross: bool, chapters: [{name, folder, pages: [...]}]}`. */
    fun assembleChaptersJson(treeJson: String, folder: String): String {
        val roots = json.decodeFromJsonElement(
            ListSerializer(TreeNode.serializer()),
            json.parseToJsonElement(treeJson).jsonArrayOrSelf(),
        )
        val (chapters, cross) = ReaderWork.chapters(folder, roots)
        return buildJsonObject {
            put("cross", cross)
            put("chapters", buildJsonArray {
                for (ch in chapters) {
                    add(buildJsonObject {
                        put("name", ch.name)
                        put("folder", ch.fullPath)
                        put("pages", buildJsonArray {
                            for (p in ch.images) add(kotlinx.serialization.json.JsonPrimitive(p.name))
                        })
                    })
                }
            })
        }.toString()
    }

    /** Spread construction across the bridge with typed input flattened to
     *  primitives — `images` as `folder/name` pairs joined by unit separator,
     *  avoiding per-element object marshalling cost in the smoke measurement. */
    fun rebuildSpreadsJson(
        flatImages: List<String>,
        boundaries: List<Int>,
        spreadMode: Boolean,
        offset: Int,
    ): String {
        val pages = flatImages.map {
            val idx = it.lastIndexOf('/')
            PageRef(it.substring(idx + 1), it.substring(0, idx))
        }
        val work = ReaderWork(
            clickedPath = "",
            images = pages,
            chapters = emptyList(),
            boundaries = boundaries,
            globalToReal = emptyList(),
            realCount = pages.size,
            spreads = emptyList(),
            idxToSpread = emptyList(),
            chapterStartSpreads = emptySet(),
            pageMode = if (spreadMode) ReaderPageMode.SPREAD else ReaderPageMode.SINGLE,
        )
        val built = work.rebuildSpreads(offset)
        return buildJsonObject {
            put("spreads", buildJsonArray {
                for (row in built.spreads) {
                    add(buildJsonArray { row.forEach { add(kotlinx.serialization.json.JsonPrimitive(it)) } })
                }
            })
        }.toString()
    }

    private fun kotlinx.serialization.json.JsonElement.jsonArrayOrSelf() =
        this as? kotlinx.serialization.json.JsonArray
            ?: error("tree payload must be a JSON array")
}
