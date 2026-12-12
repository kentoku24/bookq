package dev.bookq.poccmp

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import coil3.ImageLoader
import coil3.SingletonImageLoader
import coil3.compose.AsyncImage
import coil3.network.ktor3.KtorNetworkFetcherFactory
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private sealed interface Screen {
    data class Browse(val path: String, val title: String) : Screen
    data class Reader(val folder: String, val title: String, val pages: List<PageRef>) : Screen
}

@Composable
fun App(
    serverUrl: String,
    startReader: Boolean,
    cfAccessClientId: String = "",
    cfAccessClientSecret: String = "",
) {
    val api = remember(serverUrl, cfAccessClientId, cfAccessClientSecret) {
        BookqApi(serverUrl, cfAccessClientId, cfAccessClientSecret)
    }
    // coil3 の画像 fetch も同じ header 設定を通す。Cloudflare Access の
    // service token を全画像リクエストに載せるため、api が持つ Ktor client
    // を共有する (#728)。空なら header は付かず従来どおり。
    remember(api) {
        SingletonImageLoader.setSafe { context ->
            ImageLoader.Builder(context)
                .components { add(KtorNetworkFetcherFactory(httpClient = { api.client })) }
                .build()
        }
        true
    }
    val tree by produceState<List<TreeNode>?>(initialValue = null, api) {
        value = runCatching { api.tree() }.getOrElse { emptyList() }
    }
    var screen by remember { mutableStateOf<Screen>(Screen.Browse("", "bookq PoC CMP")) }
    var autoOpened by remember { mutableStateOf(false) }

    LaunchedEffect(tree) {
        val roots = tree.orEmpty()
        if (startReader && !autoOpened && roots.isNotEmpty()) {
            findFirstLeaf(roots, "")?.let { found ->
                autoOpened = true
                screen = readerScreen(found.node, found.path)
            }
        }
    }

    MaterialTheme(colorScheme = darkColorScheme()) {
        Surface(modifier = Modifier.fillMaxSize(), color = Color.Black) {
            when (val current = screen) {
                is Screen.Browse -> BrowseScreen(
                    api = api,
                    roots = tree,
                    path = current.path,
                    title = current.title,
                    onOpen = { node, full ->
                        screen = if (node.isLeaf) readerScreen(node, full) else Screen.Browse(full, node.name)
                    },
                )
                is Screen.Reader -> ReaderScreen(
                    api = api,
                    folder = current.folder,
                    title = current.title,
                    initialPages = current.pages,
                    onBack = { screen = Screen.Browse("", "bookq PoC CMP") },
                )
            }
        }
    }
}

private data class FoundNode(val node: TreeNode, val path: String)

private fun fullPath(parent: String, name: String): String = if (parent.isEmpty()) name else "$parent/$name"

private fun findFirstLeaf(nodes: List<TreeNode>, parent: String): FoundNode? {
    for (node in nodes) {
        val full = fullPath(parent, node.name)
        if (node.isLeaf) return FoundNode(node, full)
        findFirstLeaf(node.childList.filter { it.isFolder }, full)?.let { return it }
    }
    return null
}

private fun findNode(nodes: List<TreeNode>, target: String, parent: String = ""): FoundNode? {
    for (node in nodes) {
        val full = fullPath(parent, node.name)
        if (full == target) return FoundNode(node, full)
        findNode(node.childList.filter { it.isFolder }, target, full)?.let { return it }
    }
    return null
}

private fun readerScreen(node: TreeNode, full: String): Screen.Reader {
    val pages = node.childList.filter { it.isImage }.map { PageRef(it.name, full) }
    return Screen.Reader(full, node.name, pages)
}

@Composable
private fun BrowseScreen(
    api: BookqApi,
    roots: List<TreeNode>?,
    path: String,
    title: String,
    onOpen: (TreeNode, String) -> Unit,
) {
    Column(modifier = Modifier.fillMaxSize().background(Color(0xff111111))) {
        Text(
            text = title,
            color = Color.White,
            style = MaterialTheme.typography.titleLarge,
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
        )
        if (roots == null) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                CircularProgressIndicator()
            }
            return@Column
        }
        val nodes = if (path.isEmpty()) roots else findNode(roots, path)?.node?.childList.orEmpty()
        Text("pocGrid", modifier = Modifier.alpha(0.01f))
        LazyVerticalGrid(
            columns = GridCells.Fixed(3),
            contentPadding = PaddingValues(12.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
            modifier = Modifier.fillMaxSize().semantics { contentDescription = "pocGrid" },
        ) {
            items(nodes) { node ->
                val full = fullPath(path, node.name)
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .aspectRatio(0.68f)
                        .background(Color(0xff242424))
                        .clickable { onOpen(node, full) },
                ) {
                    Box(Modifier.weight(1f).fillMaxWidth()) {
                        val thumb = node.thumb
                        if (thumb != null) {
                            // The browse root has no access to BookqApi here; the path is
                            // reconstructed by the caller in ThumbImage below.
                            ThumbImage(api = api, path = full, thumb = thumb)
                        }
                    }
                    Text(
                        text = node.name,
                        color = Color.White,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(8.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun ThumbImage(api: BookqApi, path: String, thumb: String) {
    val url = remember(api, path, thumb) { api.imageUrl(path, thumb) }
    AsyncImage(
        model = url,
        contentDescription = null,
        contentScale = ContentScale.Crop,
        modifier = Modifier.fillMaxSize(),
    )
}

@Composable
private fun ReaderScreen(
    api: BookqApi,
    folder: String,
    title: String,
    initialPages: List<PageRef>,
    onBack: () -> Unit,
) {
    var pages by remember { mutableStateOf(initialPages) }
    var firstImageLoaded by remember { mutableStateOf(false) }
    var chrome by remember { mutableStateOf(true) }
    val scope = rememberCoroutineScope()

    LaunchedEffect(folder, initialPages) {
        if (pages.isEmpty()) {
            pages = runCatching { api.images(folder).map { PageRef(it, folder) } }.getOrDefault(emptyList())
        }
    }

    BoxWithConstraints(Modifier.fillMaxSize().background(Color.Black)) {
        val spreadMode = maxWidth >= maxHeight
        val spreads = remember(pages, spreadMode) { buildSpreads(pages.size, spreadMode) }
        val pagerState = rememberPagerState(initialPage = 0) { spreads.size.coerceAtLeast(1) }
        val spreadIndex = pagerState.currentPage.coerceIn(0, (spreads.size - 1).coerceAtLeast(0))
        val currentPage = spreads.getOrNull(spreadIndex)?.firstOrNull() ?: 0

        fun turnByTap(frac: Float) {
            when {
                frac < 0.30f -> scope.launch {
                    pagerState.animateScrollToPage((pagerState.currentPage + 1).coerceAtMost(spreads.size - 1))
                }
                frac > 0.70f -> scope.launch {
                    pagerState.animateScrollToPage((pagerState.currentPage - 1).coerceAtLeast(0))
                }
                else -> chrome = !chrome
            }
        }

        Box(
            Modifier
                .fillMaxSize()
                .semantics { contentDescription = if (pages.isEmpty() || !firstImageLoaded) "pocReaderLoading" else "pocReader" },
        ) {
            Text("pocReader", modifier = Modifier.alpha(0.01f))
            CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Rtl) {
                HorizontalPager(
                    state = pagerState,
                    modifier = Modifier.fillMaxSize(),
                ) { index ->
                    val spread = spreads.getOrElse(index) { emptyList() }
                    Row(
                        Modifier
                            .fillMaxSize()
                            .pointerInput(spreadMode, pages) {
                                detectTapGestures { offset -> turnByTap(offset.x / size.width) }
                            },
                    ) {
                        for (pageIndex in spread.reversed()) {
                            val page = pages[pageIndex]
                            Box(Modifier.weight(1f).fillMaxSize().padding(horizontal = 2.dp), contentAlignment = Alignment.Center) {
                                AsyncImage(
                                    model = api.imageUrl(page.folder, page.name),
                                    contentDescription = null,
                                    contentScale = ContentScale.Fit,
                                    onSuccess = {
                                        if (pageIndex == 0) firstImageLoaded = true
                                    },
                                    modifier = Modifier.fillMaxSize(),
                                )
                            }
                        }
                    }
                }
            }

            PrefetchWindow(api, pages, spreads, spreadIndex)

            if (chrome) {
                Row(
                    Modifier.fillMaxWidth().background(Color(0x99000000)).padding(6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    TextButton(onClick = onBack) { Text("<", color = Color.White) }
                    Text(
                        title,
                        color = Color.White,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    Text("${currentPage + 1}/${pages.size}", color = Color.White)
                }
            }
        }

        LaunchedEffect(spreadIndex, pages.size) {
            if (pages.isNotEmpty()) {
                delay(2000)
                runCatching { api.putPosition(folder, currentPage, pages.size) }
            }
        }
    }
}

@Composable
private fun PrefetchWindow(
    api: BookqApi,
    pages: List<PageRef>,
    spreads: List<List<Int>>,
    spreadIndex: Int,
) {
    val urls = buildList {
        for (s in spreadIndex - 3..spreadIndex + 8) {
            val spread = spreads.getOrNull(s) ?: continue
            for (pageIndex in spread) add(api.imageUrl(pages[pageIndex].folder, pages[pageIndex].name))
        }
    }
    Box(Modifier.size(1.dp).alpha(0.01f)) {
        for (url in urls) {
            AsyncImage(model = url, contentDescription = null, modifier = Modifier.size(1.dp))
        }
    }
}

private fun buildSpreads(pageCount: Int, spreadMode: Boolean): List<List<Int>> {
    if (!spreadMode) return List(pageCount) { listOf(it) }
    if (pageCount == 0) return emptyList()
    val out = mutableListOf(listOf(0))
    var i = 1
    while (i < pageCount) {
        out.add(if (i + 1 < pageCount) listOf(i, i + 1) else listOf(i))
        i += 2
    }
    return out
}
