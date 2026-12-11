import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

const String _envServerUrl = String.fromEnvironment('BOOKQ_SERVER_URL');
const String _fallbackServerUrl =
    'https://dev-01.javanese-goblin.ts.net';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SemanticsBinding.instance.ensureSemantics();
  // CP08-J1/Dart 3.14 could not resolve trycloudflare.com through the
  // platform resolver even though netd could. Keep TLS SNI/Host unchanged,
  // but connect Cloudflare quick-tunnel names to their anycast address.
  HttpOverrides.global = _TryCloudflareOverrides();
  runApp(const PocFlutterApp());
}

class _TryCloudflareOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.connectionFactory = (uri, proxyHost, proxyPort) {
      if (uri.host.endsWith('.trycloudflare.com')) {
        Future<Socket> socket = Socket.connect('104.16.230.132', uri.port)
            .then((raw) => SecureSocket.secure(raw, host: uri.host, context: context))
            .then<Socket>((secure) => secure);
        return Future.value(ConnectionTask.fromSocket(socket, () {}));
      }
      return uri.scheme == 'https'
          ? SecureSocket.startConnect(uri.host, uri.port, context: context)
          : Socket.startConnect(uri.host, uri.port);
    };
    return client;
  }
}

class AppConfig {
  AppConfig({required this.serverUrl, required this.startReader});

  final String serverUrl;
  final bool startReader;

  static Future<AppConfig> load() async {
    var serverUrl = _envServerUrl.isEmpty ? _fallbackServerUrl : _envServerUrl;
    var startReader = false;
    if (!kIsWeb && Platform.isAndroid) {
      try {
        final value = await const MethodChannel('bookq/config')
            .invokeMethod<Map<dynamic, dynamic>>('config');
        final extraUrl = value?['serverURL'] as String?;
        if (extraUrl != null && extraUrl.isNotEmpty) serverUrl = extraUrl;
        startReader = value?['pocStartReader'] as bool? ?? false;
      } catch (_) {
        // The compile-time fallback remains usable on iOS and in malformed launches.
      }
    }
    return AppConfig(serverUrl: serverUrl, startReader: startReader);
  }
}

class TreeNode {
  TreeNode({
    required this.name,
    required this.type,
    required this.children,
    this.thumb,
  });

  final String name;
  final String type;
  final List<TreeNode> children;
  final String? thumb;

  factory TreeNode.fromJson(Map<String, dynamic> json) => TreeNode(
        name: json['name'] as String,
        type: json['type'] as String,
        thumb: json['thumb'] as String?,
        children: ((json['children'] as List<dynamic>?) ?? const [])
            .map((e) => TreeNode.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  bool get isFolder => type == 'folder';
  bool get isImage => type == 'image';
  bool get hasImageChildren => children.any((c) => c.isImage);
  bool get isLeaf => isFolder && (hasImageChildren || children.isEmpty);
}

class PageRef {
  PageRef(this.name, this.folder);

  final String name;
  final String folder;
}

String encodeSegment(String segment) {
  const unreserved =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*\'()';
  final bytes = utf8.encode(segment);
  final out = StringBuffer();
  for (final byte in bytes) {
    final ch = String.fromCharCode(byte);
    if (byte < 128 && unreserved.contains(ch)) {
      out.write(ch);
    } else {
      out.write('%');
      out.write(byte.toRadixString(16).toUpperCase().padLeft(2, '0'));
    }
  }
  return out.toString();
}

String encodePath(String path) =>
    path.split('/').map(encodeSegment).join('/');

class BookqApi {
  BookqApi(this.baseUrl) : client = HttpClient()..connectionTimeout = const Duration(seconds: 10);

  final String baseUrl;
  final HttpClient client;

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = Uri.parse(baseUrl);
    return base.replace(
      path: '${base.path}$path',
      queryParameters: query,
    );
  }

  Future<String> _body(HttpClientRequest request) async {
    final response = await request.close().timeout(const Duration(seconds: 15));
    final text = await response.transform(utf8.decoder).join();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException('HTTP ${response.statusCode}: $text', uri: request.uri);
    }
    return text;
  }

  Future<List<TreeNode>> tree() async {
    final request = await client.getUrl(_uri('/api/v1/tree'));
    final decoded = jsonDecode(await _body(request)) as Map<String, dynamic>;
    return (decoded['nodes'] as List<dynamic>)
        .map((e) => TreeNode.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<List<String>> images(String folder) async {
    final request = await client.getUrl(_uri('/api/v1/images', {'folder': folder}));
    final decoded = jsonDecode(await _body(request)) as Map<String, dynamic>;
    return (decoded['images'] as List<dynamic>).cast<String>();
  }

  Future<void> putPosition(String folder, int page, int total) async {
    final request = await client.putUrl(_uri('/api/v1/reading-positions', {'folder': folder}));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({
      'page': page,
      'total': total,
      'ts': DateTime.now().millisecondsSinceEpoch,
    }));
    await _body(request);
  }

  String imageUrl(String folder, String name) {
    final joined = folder.isEmpty ? name : '$folder/$name';
    return '${baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl}/image/${encodePath(joined)}';
  }
}

class PocFlutterApp extends StatelessWidget {
  const PocFlutterApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'bookq PoC Flutter',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: FutureBuilder<AppConfig>(
        future: AppConfig.load(),
        builder: (context, snapshot) {
          if (!snapshot.hasData) {
            return const Scaffold(body: Center(child: CircularProgressIndicator()));
          }
          final config = snapshot.data!;
          return BrowsePage(
            api: BookqApi(config.serverUrl),
            path: '',
            title: 'bookq PoC Flutter',
            autoOpenReader: config.startReader,
          );
        },
      ),
    );
  }
}

class BrowsePage extends StatefulWidget {
  const BrowsePage({
    super.key,
    required this.api,
    required this.path,
    required this.title,
    this.autoOpenReader = false,
  });

  final BookqApi api;
  final String path;
  final String title;
  final bool autoOpenReader;

  @override
  State<BrowsePage> createState() => _BrowsePageState();
}

class _BrowsePageState extends State<BrowsePage> {
  late final Future<List<TreeNode>> _treeFuture = widget.api.tree();
  bool _autoOpened = false;

  String _fullPath(String parent, String name) => parent.isEmpty ? name : '$parent/$name';

  List<TreeNode> _nodesAt(List<TreeNode> roots, String path) {
    if (path.isEmpty) return roots;
    TreeNode? walk(List<TreeNode> nodes, String parent) {
      for (final node in nodes) {
        final full = _fullPath(parent, node.name);
        if (full == path) return node;
        final found = walk(node.children.where((c) => c.isFolder).toList(), full);
        if (found != null) return found;
      }
      return null;
    }
    return walk(roots, '')?.children ?? const [];
  }

  TreeNode? _firstLeaf(List<TreeNode> nodes) {
    for (final node in nodes) {
      if (node.isLeaf) return node;
      final child = _firstLeaf(node.children.where((c) => c.isFolder).toList());
      if (child != null) return child;
    }
    return null;
  }

  void _openNode(TreeNode node, List<TreeNode> roots) {
    final full = _fullPath(widget.path, node.name);
    if (node.isLeaf) {
      final pages = node.children
          .where((c) => c.isImage)
          .map((c) => PageRef(c.name, full))
          .toList();
      Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => ReaderPage(api: widget.api, folder: full, title: node.name, initialPages: pages),
      ));
      return;
    }
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => BrowsePage(api: widget.api, path: full, title: node.name),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: FutureBuilder<List<TreeNode>>(
        future: _treeFuture,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(child: Text('load failed: ${snapshot.error}'));
          }
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final roots = snapshot.data!;
          final nodes = widget.path.isEmpty ? roots : _nodesAt(roots, widget.path);
          if (widget.autoOpenReader && !_autoOpened && widget.path.isEmpty) {
            final leaf = _firstLeaf(roots);
            if (leaf != null) {
              _autoOpened = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _openNode(leaf, roots);
              });
            }
          }
          return Semantics(
            label: 'pocGrid',
            container: true,
            child: Stack(children: [
              const Opacity(opacity: 0.01, child: Text('pocGrid')),
              GridView.builder(
              padding: const EdgeInsets.all(12),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: 0.68,
              ),
              itemCount: nodes.length,
              itemBuilder: (context, index) {
                final node = nodes[index];
                final full = _fullPath(widget.path, node.name);
                final thumb = node.thumb == null ? null : widget.api.imageUrl(full, node.thumb!);
                return Card(
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => _openNode(node, roots),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: thumb == null
                              ? const ColoredBox(color: Colors.black26)
                              : Image.network(thumb, fit: BoxFit.cover),
                        ),
                        Padding(
                          padding: const EdgeInsets.all(8),
                          child: Text(node.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
            ]),
          );
        },
      ),
    );
  }
}

class ReaderPage extends StatefulWidget {
  const ReaderPage({
    super.key,
    required this.api,
    required this.folder,
    required this.title,
    required this.initialPages,
  });

  final BookqApi api;
  final String folder;
  final String title;
  final List<PageRef> initialPages;

  @override
  State<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends State<ReaderPage> {
  late List<PageRef> _pages = widget.initialPages;
  final PageController _controller = PageController();
  int _spreadIndex = 0;
  bool _chrome = true;
  bool _loading = false;
  Timer? _progressTimer;
  final Set<String> _prefetched = {};

  @override
  void initState() {
    super.initState();
    if (_pages.isEmpty) {
      _loading = true;
      widget.api.images(widget.folder).then((names) {
        if (!mounted) return;
        setState(() {
          _pages = names.map((n) => PageRef(n, widget.folder)).toList();
          _loading = false;
        });
        _prefetchAround(0);
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _prefetchAround(0));
  }

  @override
  void dispose() {
    _progressTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  List<List<int>> _spreads(bool spreadMode) {
    if (!spreadMode) {
      return [for (var i = 0; i < _pages.length; i++) [i]];
    }
    final out = <List<int>>[];
    if (_pages.isNotEmpty) out.add([0]);
    var i = 1;
    while (i < _pages.length) {
      out.add(i + 1 < _pages.length ? [i, i + 1] : [i]);
      i += 2;
    }
    return out;
  }

  void _prefetchAround(int spreadIndex) {
    if (!mounted) return;
    final spreads = _spreads(MediaQuery.of(context).size.width >= MediaQuery.of(context).size.height);
    for (var s = spreadIndex - 3; s <= spreadIndex + 8; s++) {
      if (s < 0 || s >= spreads.length) continue;
      for (final pageIndex in spreads[s]) {
        final page = _pages[pageIndex];
        final url = widget.api.imageUrl(page.folder, page.name);
        if (_prefetched.add(url)) {
          unawaited(precacheImage(NetworkImage(url), context));
        }
      }
    }
  }

  void _onSpreadChanged(int index) {
    setState(() => _spreadIndex = index);
    _prefetchAround(index);
    _progressTimer?.cancel();
    _progressTimer = Timer(const Duration(seconds: 2), () {
      final spreads = _spreads(MediaQuery.of(context).size.width >= MediaQuery.of(context).size.height);
      if (spreads.isEmpty || index >= spreads.length) return;
      final page = spreads[index].first;
      unawaited(widget.api.putPosition(widget.folder, page, _pages.length).catchError((Object _) {}));
    });
  }

  void _tap(TapUpDetails details, Size size) {
    final frac = details.localPosition.dx / size.width;
    if (frac < 0.30) {
      _controller.nextPage(
        duration: const Duration(milliseconds: 250),
        curve: const Cubic(0.25, 0.1, 0.25, 1),
      );
    } else if (frac > 0.70) {
      _controller.previousPage(
        duration: const Duration(milliseconds: 250),
        curve: const Cubic(0.25, 0.1, 0.25, 1),
      );
    } else {
      setState(() => _chrome = !_chrome);
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final spreadMode = size.width >= size.height;
    final spreads = _spreads(spreadMode);
    final currentPage = spreads.isEmpty || _spreadIndex >= spreads.length ? 0 : spreads[_spreadIndex].first;
    return Scaffold(
      backgroundColor: Colors.black,
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Semantics(
              label: 'pocReader',
              container: true,
              child: Stack(children: [
                const Opacity(opacity: 0.01, child: Text('pocReader')),
                GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (details) => _tap(details, size),
                child: Stack(
                  children: [
                    PageView.builder(
                      key: ValueKey('spread-$spreadMode'),
                      controller: _controller,
                      reverse: true,
                      itemCount: spreads.length,
                      onPageChanged: _onSpreadChanged,
                      itemBuilder: (context, index) {
                        final spread = spreads[index];
                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final pageIndex in spread.reversed)
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 2),
                                  child: Center(
                                    child: Image.network(
                                      widget.api.imageUrl(_pages[pageIndex].folder, _pages[pageIndex].name),
                                      fit: BoxFit.contain,
                                      filterQuality: FilterQuality.medium,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                    if (_chrome)
                      SafeArea(
                        child: Column(
                          children: [
                            Container(
                              color: Colors.black54,
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              child: Row(
                                children: [
                                  IconButton(
                                    icon: const Icon(Icons.arrow_back),
                                    onPressed: () => Navigator.of(context).pop(),
                                  ),
                                  Expanded(child: Text(widget.title, overflow: TextOverflow.ellipsis)),
                                  Text('${currentPage + 1}/${_pages.length}'),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              ]),
            ),
    );
  }
}
