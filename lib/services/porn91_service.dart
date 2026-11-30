import 'dart:convert';
import 'dart:io';

import '../models.dart';
import 'io_helpers.dart';

class Porn91Exception implements Exception {
  Porn91Exception(this.message);
  final String message;

  @override
  String toString() => message;
}

class Porn91Video {
  const Porn91Video({
    required this.viewkey,
    required this.title,
    this.duration = '',
    this.thumbnail = '',
    this.author = '',
    this.heat = 0,
    this.likes = 0,
    this.comments = 0,
    this.publishedAt = '',
    this.videoId = '',
    this.fetchUrl = '',
  });

  final String viewkey;
  final String title;
  final String duration;
  final String thumbnail;
  final String author;
  final int heat;
  final int likes;
  final int comments;
  final String publishedAt;
  final String videoId;
  final String fetchUrl;

  String get pageUrl => 'https://91porn.com/view_video.php?viewkey=$viewkey';

  String get requestUrl {
    final raw = fetchUrl.trim();
    if (raw.isEmpty) {
      return pageUrl;
    }
    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      return raw;
    }
    if (raw.startsWith('//')) {
      return 'https:$raw';
    }
    if (raw.startsWith('/')) {
      return '${Porn91Service.host}$raw';
    }
    return '${Porn91Service.host}/$raw';
  }
}

class Porn91PageResult {
  const Porn91PageResult({
    required this.videos,
    required this.page,
    required this.hasMore,
  });

  final List<Porn91Video> videos;
  final int page;
  final bool hasMore;
}

class Porn91Service {
  Porn91Service(this.settings);
  final AppSettings settings;
  final Map<String, String> _cookies = <String, String>{'language': 'cn_CN'};
  final Map<String, _Porn91DownloadLog> _logs = <String, _Porn91DownloadLog>{};

  static const host = 'https://91porn.com';
  static const userAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  static const imageHeaders = <String, String>{
    'User-Agent': userAgent,
    'Referer': '$host/',
  };
  static const downloadedLogFile = 'downloaded.json';
  static final _stampSuffix = RegExp(
    r'_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(?:_\d+)?$',
  );

  Future<Porn91PageResult> fetchIndex({
    int page = 1,
    String category = 'top',
    String? month,
  }) async {
    final index = page < 1 ? 1 : page;
    final query = <String, String>{
      'category': category.trim().isEmpty ? 'top' : category.trim(),
      'viewtype': 'basic',
    };
    final monthValue = (month ?? '').trim();
    if (monthValue.isNotEmpty) {
      query['m'] = monthValue;
    }
    if (index > 1) {
      query['page'] = '$index';
    }
    final uri = Uri.parse('$host/v.php').replace(queryParameters: query);
    final html = await _getHtml(uri);
    final videos = _parseIndex(html);
    final hasMore = videos.isNotEmpty &&
        (RegExp('page=${index + 1}\\b', caseSensitive: false).hasMatch(html) ||
            videos.length >= 12);
    return Porn91PageResult(videos: videos, page: index, hasMore: hasMore);
  }

  Future<List<Porn91Video>> fetchTopVideos({
    int pages = 3,
    String category = 'top',
    String? month,
  }) async {
    final limit = pages < 1 ? 1 : pages;
    final videos = <Porn91Video>[];
    final seen = <String>{};
    Object? lastError;
    for (var page = 1; page <= limit; page++) {
      try {
        final result = await fetchIndex(
          page: page,
          category: category,
          month: month,
        );
        for (final item in result.videos) {
          if (seen.add(item.viewkey)) {
            videos.add(item);
          }
        }
        if (result.videos.isEmpty || !result.hasMore) {
          break;
        }
      } catch (error) {
        lastError = error;
        break;
      }
    }
    if (videos.isEmpty && lastError != null) {
      throw lastError;
    }
    return videos;
  }

  Future<String> resolveVideoUrl(Porn91Video video) async {
    final urls = await _resolveDownloadUrls(video);
    return urls.first;
  }

  Future<String> download({
    required Porn91Video video,
    required String dir,
    required void Function(double progress, String speed) onProgress,
  }) async {
    onProgress(0.04, '解析中');
    final urls = await _resolveDownloadUrls(video);
    await IoHelpers.ensureDownloadDir(dir);
    var title = video.title.trim();
    if (title.isEmpty) {
      title = video.viewkey;
    }
    if (title.length > 72) {
      title = title.substring(0, 72);
    }
    final stamp = IoHelpers.formatSavedStamp(DateTime.now());
    final label = IoHelpers.sanitizeFileName('${title}_$stamp');
    Object? lastError;
    for (var i = 0; i < urls.length; i++) {
      final url = urls[i];
      if (url.toLowerCase().contains('.m3u8')) {
        lastError = Porn91Exception('这个视频是切片流，暂时只支持直链 mp4。');
        continue;
      }
      onProgress(0.08, urls.length > 1 ? '开始下载（${i + 1}/${urls.length}）' : '开始下载');
      final path = await IoHelpers.uniqueSavePath(
        dir: dir,
        label: label,
        ext: _extFromUrl(url),
      );
      try {
        await IoHelpers.downloadFile(
          url,
          path,
          referer: video.requestUrl,
          onProgress: onProgress,
        );
        onProgress(1, '');
        return path;
      } catch (error) {
        lastError = error;
        try {
          await File(path).delete();
        } catch (_) {}
      }
    }
    final error = lastError;
    if (error is Exception) {
      throw error;
    }
    throw Porn91Exception('视频下载失败，请确认 VPN/代理已开启。');
  }

  Future<bool> hasDownloaded(Porn91Video video) async {
    final log = await _ensureDownloadedLog(IoHelpers.porn91Folder);
    return _matches(video, log);
  }

  Future<void> markDownloaded(Porn91Video video) async {
    final log = await _ensureDownloadedLog(IoHelpers.porn91Folder);
    var changed = _addKey(log, video.viewkey);
    if (_addKey(log, video.videoId)) {
      changed = true;
    }
    if (_addTitle(log, recordedTitle(video))) {
      changed = true;
    }
    if (changed) {
      await _saveDownloadedLog(IoHelpers.porn91Folder, log);
    }
  }

  String recordedTitle(Porn91Video video) {
    final title = video.title.trim();
    return title.isEmpty ? video.viewkey.trim() : title;
  }

  bool _matches(Porn91Video video, _Porn91DownloadLog log) {
    final key = video.viewkey.trim().toLowerCase();
    if (key.isNotEmpty && log.keys.contains(key)) {
      return true;
    }
    final videoId = video.videoId.trim().toLowerCase();
    if (videoId.isNotEmpty && log.keys.contains(videoId)) {
      return true;
    }
    return _hasTitle(log, recordedTitle(video));
  }

  File _downloadedLogFile(String folder) {
    return File('${settings.downloadDir}/$folder/$downloadedLogFile');
  }

  Future<_Porn91DownloadLog> _ensureDownloadedLog(String folder) async {
    final existing = _logs[folder];
    if (existing != null && existing.loaded) {
      return existing;
    }
    final log = existing ?? _Porn91DownloadLog();
    _logs[folder] = log;
    log.loaded = true;
    final file = _downloadedLogFile(folder);
    if (await file.exists()) {
      try {
        final raw = jsonDecode(await file.readAsString());
        if (raw is List) {
          for (final item in raw) {
            _addTitle(log, '$item');
          }
        } else if (raw is Map) {
          final titles = raw['titles'];
          if (titles is List) {
            for (final item in titles) {
              _addTitle(log, '$item');
            }
          }
          final keys = raw['viewkeys'];
          if (keys is List) {
            for (final item in keys) {
              _addKey(log, '$item');
            }
          }
        }
      } catch (_) {}
    }
    var changed = await _importExistingFiles(folder, log);
    if (folder == IoHelpers.porn91Folder) {
      if (await _importRecordFile(IoHelpers.monthlyDownloadFolder, log)) {
        changed = true;
      }
      if (await _importRecordFile(IoHelpers.monthlyHotFolder, log)) {
        changed = true;
      }
    }
    if (changed) {
      await _saveDownloadedLog(folder, log);
    }
    return log;
  }

  Future<bool> _importRecordFile(String folder, _Porn91DownloadLog log) async {
    final file = _downloadedLogFile(folder);
    if (!await file.exists()) {
      return false;
    }
    var changed = false;
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is List) {
        for (final item in raw) {
          if (_addTitle(log, '$item')) {
            changed = true;
          }
        }
      } else if (raw is Map) {
        final titles = raw['titles'];
        if (titles is List) {
          for (final item in titles) {
            if (_addTitle(log, '$item')) {
              changed = true;
            }
          }
        }
        final keys = raw['viewkeys'];
        if (keys is List) {
          for (final item in keys) {
            if (_addKey(log, '$item')) {
              changed = true;
            }
          }
        }
      }
    } catch (_) {}
    return changed;
  }

  Future<bool> _importExistingFiles(String folder, _Porn91DownloadLog log) async {
    final dir = Directory('${settings.downloadDir}/$folder');
    if (!await dir.exists()) {
      return false;
    }
    var changed = false;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) {
        continue;
      }
      final name = entity.uri.pathSegments.isEmpty
          ? entity.path.split(RegExp(r'[\\/]')).last
          : entity.uri.pathSegments.last;
      if (name == downloadedLogFile || name.startsWith('.')) {
        continue;
      }
      final title = _titleFromFileName(name);
      if (title != null && _addTitle(log, title)) {
        changed = true;
      }
    }
    return changed;
  }

  Future<void> _saveDownloadedLog(String folder, _Porn91DownloadLog log) async {
    final file = _downloadedLogFile(folder);
    await file.parent.create(recursive: true);
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(<String, Object>{
        'titles': log.savedTitles,
        'viewkeys': log.keys.toList(),
      }),
    );
  }

  bool _hasTitle(_Porn91DownloadLog log, String title) {
    final key = _titleKey(title);
    if (key.isEmpty) {
      return false;
    }
    if (log.titles.contains(key)) {
      return true;
    }
    if (key.length > 72) {
      return log.titles.contains(key.substring(0, 72).trim());
    }
    return false;
  }

  bool _addTitle(_Porn91DownloadLog log, String title) {
    final raw = title.trim();
    final key = _titleKey(raw);
    if (key.isEmpty || !log.titles.add(key)) {
      return false;
    }
    log.savedTitles.add(raw);
    if (key.length > 72) {
      log.titles.add(key.substring(0, 72).trim());
    }
    return true;
  }

  bool _addKey(_Porn91DownloadLog log, String viewkey) {
    final key = viewkey.trim().toLowerCase();
    return key.isNotEmpty && log.keys.add(key);
  }

  String _titleKey(String title) {
    return title.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
  }

  String? _titleFromFileName(String name) {
    final base = name.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final stripped = base.replaceFirst(_stampSuffix, '');
    final title = stripped.replaceAll(RegExp(r'_+$'), '').trim();
    if (title.isEmpty) {
      return null;
    }
    return title;
  }

  Future<List<String>> _resolveDownloadUrls(Porn91Video video) async {
    await _ensureSession();
    var html = await _getHtml(
      Uri.parse(video.requestUrl),
      referer: '$host/v.php?category=top&viewtype=basic',
    );
    var urls = _extractVideoUrls(html, videoId: video.videoId);
    if (video.videoId.isNotEmpty && !_urlsMatchVideo(urls, video.videoId)) {
      _cookies.remove('CLIPSHARE');
      await _ensureSession();
      html = await _getHtml(
        Uri.parse(video.requestUrl),
        referer: '$host/v.php?category=top&viewtype=basic',
      );
      urls = _extractVideoUrls(html, videoId: video.videoId);
    }
    if (urls.isEmpty) {
      throw Porn91Exception('找到了页面，但没有可下载的视频地址。');
    }
    if (video.videoId.isNotEmpty && !_urlsMatchVideo(urls, video.videoId)) {
      throw Porn91Exception('没有拿到这条视频的完整地址，请稍后重试。');
    }
    return urls;
  }

  bool _urlsMatchVideo(List<String> urls, String videoId) {
    return urls.any((url) => url.contains(videoId));
  }

  Future<void> _ensureSession() async {
    if ((_cookies['CLIPSHARE'] ?? '').isNotEmpty) {
      return;
    }
    await _getHtml(Uri.parse('$host/v.php?category=top&viewtype=basic'));
  }

  List<Porn91Video> _parseIndex(String html) {
    final videos = <Porn91Video>[];
    final seen = <String>{};
    final hiddenClasses = _displayNoneClasses(html);
    final cardRe = RegExp(
      r'''view_video\.php\?viewkey=([0-9a-zA-Z]+)[^"'>\s]*''',
      caseSensitive: false,
    );
    for (final match in cardRe.allMatches(html)) {
      final key = match.group(1)?.trim() ?? '';
      if (key.isEmpty || _cardIsHidden(html, match.start, hiddenClasses)) {
        continue;
      }
      if (!seen.add(key)) {
        continue;
      }
      final start = match.start;
      final end = (start + 3200).clamp(0, html.length);
      final chunk = html.substring(start, end);
      final beforeStart = (start - 400).clamp(0, html.length);
      final around = html.substring(beforeStart, end);
      final fetchUrl = _absUrl(match.group(0) ?? '');
      final videoId = _firstGroup(
            chunk,
            RegExp(r'/thumb/(\d+)\.(?:jpg|jpeg|png|webp)', caseSensitive: false),
          ) ??
          _firstGroup(
            chunk,
            RegExp(r'playvthumb_(\d+)', caseSensitive: false),
          ) ??
          '';
      final thumb = _firstGroup(
            around,
            RegExp(
              r'''<img[^>]+(?:src|data-src)=["']([^"']+)["']''',
              caseSensitive: false,
            ),
          ) ??
          '';
      final title = _decodeHtml(
        _firstGroup(
              chunk,
              RegExp(r'<bdi>([^<]+)</bdi>', caseSensitive: false),
            ) ??
            _firstGroup(
              chunk,
              RegExp(
                r'class="[^"]*video-title[^"]*"[^>]*>([^<]+)',
                caseSensitive: false,
              ),
            ) ??
            _firstGroup(
              chunk,
              RegExp(r'''title=["']([^"']+)["']''', caseSensitive: false),
            ) ??
            key,
      );
      final duration = _firstGroup(
            chunk,
            RegExp(
              r'class="[^"]*duration[^"]*"[^>]*>([^<]+)',
              caseSensitive: false,
            ),
          ) ??
          '';
      final author = _decodeHtml(
        _firstGroup(
              chunk,
              RegExp(
                r'(?:author|uploader)[^<]{0,40}>([^<]+)',
                caseSensitive: false,
              ),
            ) ??
            '',
      );
      final heat = _parseCount(
        chunk,
        const <String>[
          r'热度[:：]\s*</span>\s*([\d,]+)',
          r'热度[:：]\s*([\d,]+)',
        ],
      );
      final likes = _parseCount(
        chunk,
        const <String>[
          r'收藏[:：]?\s*</span>\s*([\d,]+)',
          r'Favorites?[:：]?\s*</span>\s*([\d,]+)',
          r'收藏[:：]\s*([\d,]+)',
          r'Favorites?[:：]\s*([\d,]+)',
        ],
      );
      final comments = _parseCount(
        chunk,
        const <String>[
          r'留言[:：]\s*</span>\s*([\d,]+)',
          r'评论[:：]\s*</span>\s*([\d,]+)',
          r'留言[:：]\s*([\d,]+)',
          r'评论[:：]\s*([\d,]+)',
        ],
      );
      final publishedAt = _decodeHtml(
        _firstGroup(
              chunk,
              RegExp(
                r'添加时间[:：]\s*</span>\s*([^<]+)',
                caseSensitive: false,
              ),
            ) ??
            '',
      ).replaceAll(RegExp(r'\s+'), ' ').trim();
      videos.add(
        Porn91Video(
          viewkey: key,
          title: title,
          duration: duration.trim(),
          thumbnail: _absUrl(thumb),
          author: author.trim(),
          heat: heat,
          likes: likes,
          comments: comments,
          publishedAt: publishedAt,
          videoId: videoId,
          fetchUrl: fetchUrl,
        ),
      );
    }
    return videos;
  }

  /// 列表页用随机 class 把干扰卡片设成 display:none，只收简单类选择器。
  Set<String> _displayNoneClasses(String html) {
    final hidden = <String>{};
    final styleRe = RegExp(
      r'<style[^>]*>(.*?)</style>',
      caseSensitive: false,
      dotAll: true,
    );
    final ruleRe = RegExp(r'([^{}]+)\{([^{}]*)\}');
    final noneRe = RegExp(r'display\s*:\s*none', caseSensitive: false);
    final classRe = RegExp(r'^\.([A-Za-z0-9_-]+)$');
    for (final style in styleRe.allMatches(html)) {
      final css = style.group(1) ?? '';
      for (final rule in ruleRe.allMatches(css)) {
        if (!noneRe.hasMatch(rule.group(2) ?? '')) {
          continue;
        }
        for (final part in (rule.group(1) ?? '').split(',')) {
          final name = classRe.firstMatch(part.trim())?.group(1) ?? '';
          if (name.isNotEmpty) {
            hidden.add(name);
          }
        }
      }
    }
    return hidden;
  }

  bool _cardIsHidden(String html, int index, Set<String> hiddenClasses) {
    if (hiddenClasses.isEmpty) {
      return false;
    }
    final start = (index - 800).clamp(0, html.length);
    final before = html.substring(start, index);
    final classes = RegExp(
      r'class="([^"]+)"',
      caseSensitive: false,
    ).allMatches(before).toList();
    for (var i = classes.length - 1; i >= 0; i--) {
      final names = (classes[i].group(1) ?? '')
          .split(RegExp(r'\s+'))
          .where((name) => name.isNotEmpty)
          .toList();
      if (!names.any((name) => name.startsWith('col-'))) {
        continue;
      }
      return names.any(hiddenClasses.contains);
    }
    return false;
  }

  List<String> _extractVideoUrls(String html, {String videoId = ''}) {
    final urls = <String>[];
    final seen = <String>{};

    void add(String? raw) {
      if (!_looksLikeMedia(raw) || _isAdUrl(raw!)) {
        return;
      }
      final url = _absUrl(raw);
      if (url.isEmpty || !seen.add(url)) {
        return;
      }
      urls.add(url);
    }

    void addFromHtml(String text) {
      for (final match in RegExp(
        r'''<source[^>]+src=["']([^"']+)["']''',
        caseSensitive: false,
      ).allMatches(text)) {
        add(match.group(1));
      }
      add(
        _firstGroup(
          text,
          RegExp(
            r'''(?:file|video_url|src)\s*[:=]\s*["'](https?://[^"']+\.(?:mp4|m3u8)[^"']*)["']''',
            caseSensitive: false,
          ),
        ),
      );
      for (final match in RegExp(
        r'https?://[^\s"<>]+?\.(?:mp4|m3u8)[^\s"<>]*',
        caseSensitive: false,
      ).allMatches(text)) {
        add(match.group(0));
      }
    }

    for (final match in RegExp(
      r'''strencode2?\(\s*["']([^"']+)["']''',
      caseSensitive: false,
    ).allMatches(html)) {
      addFromHtml(_decodePacked(match.group(1) ?? ''));
    }
    addFromHtml(html);
    if (videoId.isEmpty) {
      return urls;
    }
    final matched = urls.where((url) => url.contains(videoId)).toList();
    if (matched.isEmpty) {
      return urls;
    }
    final rest = urls.where((url) => !url.contains(videoId)).toList();
    return <String>[...matched, ...rest];
  }

  String _decodePacked(String encoded) {
    final unescaped = _unescapeJs(encoded);
    if (unescaped != encoded &&
        (unescaped.contains('http') || unescaped.contains('<source'))) {
      return unescaped;
    }
    try {
      final normalized = encoded.replaceAll(RegExp(r'\s'), '');
      final bytes = base64.decode(normalized);
      var text = utf8.decode(bytes, allowMalformed: true);
      try {
        text = Uri.decodeComponent(text.replaceAll('+', '%20'));
      } catch (_) {
        text = _unescapeJs(text);
      }
      if (text.contains('http') || text.contains('<source')) {
        return text;
      }
    } catch (_) {}
    return encoded;
  }

  bool _isAdUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('kwai.net') ||
        lower.contains('preroll') ||
        lower.contains('ad-i18n') ||
        lower.contains('googleads') ||
        lower.contains('doubleclick') ||
        lower.contains('/358999.mp4') ||
        lower.contains('/378999.mp4');
  }

  String _unescapeJs(String input) {
    return input
        .replaceAllMapped(RegExp(r'%u([0-9a-fA-F]{4})'), (match) {
          return String.fromCharCode(int.parse(match.group(1)!, radix: 16));
        })
        .replaceAllMapped(RegExp(r'%([0-9a-fA-F]{2})'), (match) {
          return String.fromCharCode(int.parse(match.group(1)!, radix: 16));
        });
  }

  bool _looksLikeMedia(String? url) {
    if (url == null || url.trim().isEmpty) {
      return false;
    }
    final lower = url.toLowerCase();
    return lower.contains('.mp4') || lower.contains('.m3u8');
  }

  String _absUrl(String raw) {
    final text = raw.trim();
    if (text.isEmpty) {
      return '';
    }
    if (text.startsWith('//')) {
      return 'https:$text';
    }
    if (text.startsWith('/')) {
      return '$host$text';
    }
    return text;
  }

  String _extFromUrl(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
    if (path.contains('.m3u8')) {
      return '.m3u8';
    }
    return '.mp4';
  }

  String? _firstGroup(String html, RegExp re) {
    return re.firstMatch(html)?.group(1)?.trim();
  }

  int _parseCount(String html, List<String> patterns) {
    for (final pattern in patterns) {
      final raw = _firstGroup(html, RegExp(pattern, caseSensitive: false));
      if (raw == null || raw.isEmpty) {
        continue;
      }
      final value = int.tryParse(raw.replaceAll(',', ''));
      if (value != null) {
        return value;
      }
    }
    return 0;
  }

  String _decodeHtml(String raw) {
    return raw
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAllMapped(RegExp(r'&#(\d+);'), (match) {
          return String.fromCharCode(int.parse(match.group(1)!));
        })
        .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (match) {
          return String.fromCharCode(int.parse(match.group(1)!, radix: 16));
        })
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  String _cookieHeader() {
    return _cookies.entries
        .where((entry) => entry.key.isNotEmpty && entry.value.isNotEmpty)
        .map((entry) => '${entry.key}=${entry.value}')
        .join('; ');
  }

  void _storeCookies(HttpClientResponse response) {
    for (final cookie in response.cookies) {
      final name = cookie.name.trim();
      if (name.isEmpty) {
        continue;
      }
      _cookies[name] = cookie.value;
    }
  }

  Future<String> _getHtml(Uri uri, {String? referer}) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 20);
    client.userAgent = userAgent;
    try {
      final request = await client.getUrl(uri);
      request.headers.set('Accept', 'text/html,application/xhtml+xml');
      request.headers.set('Accept-Language', 'zh-CN,zh;q=0.9,en;q=0.8');
      request.headers.set('Cookie', _cookieHeader());
      request.headers.set('Referer', referer ?? '$host/');
      request.followRedirects = true;
      request.maxRedirects = 8;
      final response = await request.close().timeout(const Duration(seconds: 30));
      _storeCookies(response);
      final body = await utf8.decodeStream(response);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Porn91Exception('请求失败（HTTP ${response.statusCode}）');
      }
      if (body.trim().isEmpty) {
        throw Porn91Exception('页面是空的，请确认 VPN/代理已开启。');
      }
      return body;
    } on SocketException {
      throw Porn91Exception('无法连接 91porn，请确认 VPN/代理已开启。');
    } on HandshakeException {
      throw Porn91Exception('无法连接 91porn，请确认 VPN/代理已开启。');
    } finally {
      client.close(force: true);
    }
  }
}

class _Porn91DownloadLog {
  final Set<String> titles = <String>{};
  final Set<String> keys = <String>{};
  final List<String> savedTitles = <String>[];
  bool loaded = false;
}
