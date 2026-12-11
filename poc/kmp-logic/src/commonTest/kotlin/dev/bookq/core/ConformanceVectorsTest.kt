package dev.bookq.core

import dev.bookq.core.api.BookqJson
import dev.bookq.core.api.ImagePath
import dev.bookq.core.api.TreeNode
import dev.bookq.core.browse.BrowseRules
import dev.bookq.core.reader.PageRef
import dev.bookq.core.reader.ReaderPageMode
import dev.bookq.core.reader.ReaderWork
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Conformance vectors (#280) — KMP port for Track L (#723).
 *
 * Same cases as android/core ConformanceVectorsTest (JVM/JUnit), but written
 * against kotlin.test so the identical source compiles for both jvmTest and
 * the native (macosArm64/iosSimulator) test binaries — one source, two
 * runtimes, one golden. The vectors are never edited to fit the implementation.
 */
class ConformanceVectorsTest {

    private val json = Json { ignoreUnknownKeys = true }

    private fun load(name: String) = json.parseToJsonElement(
        readTextFile("${vectorsDir()}/$name") ?: error("vector $name unreadable")
    ).jsonObject

    private fun rootsOf(case: kotlinx.serialization.json.JsonObject): List<TreeNode> =
        BookqJson.decodeFromJsonElement(
            ListSerializer(TreeNode.serializer()),
            case["tree"]!!,
        )

    @Test fun workChapters() {
        val vec = load("work-chapters.json")
        assertTrue(vec["languages"]!!.jsonArray.map { it.jsonPrimitive.content }.contains("kotlin"))
        for (raw in vec["cases"]!!.jsonArray) {
            val c = raw.jsonObject
            val name = c["name"]!!.jsonPrimitive.content
            val roots = rootsOf(c)
            val folder = c["folder"]!!.jsonPrimitive.content
            val (list, cross) = ReaderWork.chapters(folder, roots)
            assertEquals(c["expectCross"]!!.jsonPrimitive.boolean, cross, name)
            assertEquals(
                c["expectChapterFolders"]!!.jsonArray.map { it.jsonPrimitive.content },
                list.map { it.fullPath },
                name,
            )
            val expect = c["expectChapters"]!!.jsonArray
            assertEquals(expect.size, list.size, name)
            for (i in expect.indices) {
                val e = expect[i].jsonObject
                assertEquals(e["name"]!!.jsonPrimitive.content, list[i].name, name)
                assertEquals(e["folder"]!!.jsonPrimitive.content, list[i].fullPath, name)
                assertEquals(
                    e["pages"]!!.jsonArray.map { it.jsonPrimitive.content },
                    list[i].images.map { it.name },
                    name,
                )
                assertTrue(list[i].images.all { it.folder == list[i].fullPath }, name)
            }
        }
    }

    @Test fun soloSpreads() {
        val vec = load("solo-spreads.json")
        assertTrue(vec["languages"]!!.jsonArray.map { it.jsonPrimitive.content }.contains("kotlin"))
        for (raw in vec["cases"]!!.jsonArray) {
            val c = raw.jsonObject
            val name = c["name"]!!.jsonPrimitive.content
            val images = c["images"]!!.jsonArray.map {
                val o = it.jsonObject
                PageRef(
                    o["name"]!!.jsonPrimitive.content,
                    o["folder"]!!.jsonPrimitive.content,
                    o["isSpacer"]?.jsonPrimitive?.booleanOrNull ?: false,
                )
            }
            val boundaries = c["chapterBoundaries"]!!.jsonArray.map { it.jsonPrimitive.int }
            val mode = if (c["pageMode"]!!.jsonPrimitive.content == "spread") {
                ReaderPageMode.SPREAD
            } else {
                ReaderPageMode.SINGLE
            }
            val offset = c["spreadOffset"]!!.jsonPrimitive.int
            val work = ReaderWork(
                clickedPath = "",
                images = images,
                chapters = emptyList(),
                boundaries = boundaries,
                globalToReal = emptyList(),
                realCount = 0,
                spreads = emptyList(),
                idxToSpread = emptyList(),
                chapterStartSpreads = emptySet(),
                pageMode = mode,
            )
            val built = work.rebuildSpreads(offset)
            val expectSpreads = c["expectSpreads"]!!.jsonArray.map { row ->
                row.jsonArray.map { it.jsonPrimitive.int }
            }
            assertEquals(expectSpreads, built.spreads, name)
        }
    }

    @Test fun encodePath() {
        val vec = load("encode-path.json")
        assertTrue(vec["languages"]!!.jsonArray.map { it.jsonPrimitive.content }.contains("kotlin"))
        for (raw in vec["cases"]!!.jsonArray) {
            val c = raw.jsonObject
            val name = c["name"]!!.jsonPrimitive.content
            val path = c["path"]!!.jsonPrimitive.content
            assertEquals(c["expect"]!!.jsonPrimitive.content, ImagePath.encodePath(path), name)
            val folderEl = c["folder"]
            if (folderEl != null && folderEl !is JsonNull) {
                val folder = folderEl.jsonPrimitive.content
                val file = c["file"]!!.jsonPrimitive.content
                val inner = if (folder.isEmpty()) file else "$folder/$file"
                assertEquals(c["expect"]!!.jsonPrimitive.content, ImagePath.encodePath(inner), name)
                assertEquals(
                    c["expectImageUrl"]!!.jsonPrimitive.content,
                    "/image/" + ImagePath.encodePath(inner),
                    name,
                )
            }
        }
    }

    @Test fun pathLookup() {
        val vec = load("path-lookup.json")
        assertTrue(vec["languages"]!!.jsonArray.map { it.jsonPrimitive.content }.contains("kotlin"))
        for (raw in vec["cases"]!!.jsonArray) {
            val c = raw.jsonObject
            val name = c["name"]!!.jsonPrimitive.content
            val roots = rootsOf(c)
            val target = c["target"]!!.jsonPrimitive.content
            val node = if (target.isEmpty()) null else BrowseRules.nodeAt(target, roots)
            val expectNode = c["expectNode"]!!
            if (expectNode !is JsonNull) {
                val e = expectNode.jsonObject
                assertNotNull(node, name)
                assertEquals(e["name"]!!.jsonPrimitive.content, node!!.name, name)
                assertEquals(e["type"]!!.jsonPrimitive.content, node.type, name)
            } else {
                assertNull(node, name)
            }
            val expectParent = c["expectParent"]!!
            if (expectParent !is JsonNull) {
                val parent = expectParent.jsonPrimitive.content
                assertNotNull(BrowseRules.nodeAt(parent, roots), name)
                assertTrue(
                    BrowseRules.foldersAt(parent, roots).map { it.first }.contains(target),
                    name,
                )
            } else if (node != null) {
                assertTrue(roots.any { it.name == node.name }, name)
            }
        }
    }
}
