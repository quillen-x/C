import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../models.dart';
import '../services/porn91_service.dart';
import '../theme.dart';
import '../widgets/app_layout.dart';
import '../widgets/app_scope.dart';
import '../widgets/common.dart';
import '../widgets/x_feed_widgets.dart';

enum _Porn91Sort { heat, likes, comments }

class _Porn91Feed {
  const _Porn91Feed({
    required this.label,
    required this.category,
    required this.sort,
    this.month,
  });

  final String label;
  final String category;
  final _Porn91Sort sort;
  final String? month;
}

int _compareVideos(Porn91Video a, Porn91Video b, _Porn91Sort sort) {
  switch (sort) {
    case _Porn91Sort.heat:
      return b.heat.compareTo(a.heat);
    case _Porn91Sort.likes:
      return b.likes.compareTo(a.likes);
    case _Porn91Sort.comments:
      return b.comments.compareTo(a.comments);
  }
}

class Porn91Page extends StatefulWidget {
  const Porn91Page({super.key});

  @override
  State<Porn91Page> createState() => _Porn91PageState();
}

class _FeedCache {
  final List<Porn91Video> videos = <Porn91Video>[];
  final Set<String> downloadedKeys = <String>{};
  final ScrollController scroll = ScrollController();
  bool loading = false;
  bool started = false;
  String? error;
  int loadId = 0;
}

class _Porn91PageState extends State<Porn91Page> {
  static const _maxPages = 10;
  static const _feeds = <_Porn91Feed>[
    _Porn91Feed(label: '本月最热', category: 'top', sort: _Porn91Sort.heat),
    _Porn91Feed(label: '本月收藏', category: 'tf', sort: _Porn91Sort.likes),
    _Porn91Feed(label: '每月最热', category: 'top', month: '-1', sort: _Porn91Sort.heat),
    _Porn91Feed(label: '本月讨论', category: 'md', sort: _Porn91Sort.comments),
  ];

  late final List<_FeedCache> _caches = List.generate(_feeds.length, (_) => _FeedCache());
  bool _downloadingPopular = false;
  int _feedIndex = 0;

  _FeedCache get _cache => _caches[_feedIndex];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _load(_feedIndex);
      }
    });
  }

  @override
  void dispose() {
    for (final cache in _caches) {
      cache.scroll.dispose();
    }
    super.dispose();
  }

  void _selectFeed(int index) {
    if (index == _feedIndex || index < 0 || index >= _feeds.length) {
      return;
    }
    setState(() => _feedIndex = index);
    if (!_caches[index].started) {
      _load(index);
    }
  }

  void _markDownloaded(String viewkey) {
    for (final cache in _caches) {
      if (cache.videos.any((video) => video.viewkey == viewkey)) {
        cache.downloadedKeys.add(viewkey);
      }
    }
  }

  Future<void> _load(int index) async {
    final cache = _caches[index];
    final feed = _feeds[index];
    final id = ++cache.loadId;
    setState(() {
      cache.started = true;
      cache.error = null;
      cache.loading = true;
      cache.videos.clear();
      cache.downloadedKeys.clear();
    });
    try {
      final videos = await AppScope.of(context).porn91.fetchTopVideos(
        pages: _maxPages,
        category: feed.category,
        month: feed.month,
      );
      if (!mounted || id != cache.loadId) {
        return;
      }
      final downloaded = await _downloadedViewkeys(videos);
      if (!mounted || id != cache.loadId) {
        return;
      }
      final order = videos.asMap().entries.toList();
      order.sort((a, b) {
        final by = _compareVideos(a.value, b.value, feed.sort);
        if (by != 0) {
          return by;
        }
        return a.key.compareTo(b.key);
      });
      videos
        ..clear()
        ..addAll(order.map((entry) => entry.value));
      setState(() {
        cache.videos
          ..clear()
          ..addAll(videos);
        cache.downloadedKeys
          ..clear()
          ..addAll(downloaded);
      });
    } catch (error) {
      if (!mounted || id != cache.loadId) {
        return;
      }
      setState(() => cache.error = error.toString());
    } finally {
      if (mounted && id == cache.loadId) {
        setState(() => cache.loading = false);
      }
    }
  }

  Future<void> _download(Porn91Video video) async {
    final app = AppScope.of(context);
    if (app.findExistingDownload(video.pageUrl) != null ||
        await app.porn91.hasDownloaded(video)) {
      if (!mounted) {
        return;
      }
      setState(() => _markDownloaded(video.viewkey));
      showAppSnack(context, '已经下载过，不用重复下载');
      return;
    }
    if (app.isInDownloadList(video.pageUrl)) {
      showAppSnack(context, '已经在下载列表中');
      return;
    }
    showQuickSnack(context, '已加入下载：${video.title}');
    unawaited(
      app.downloadPorn91(video).then((task) {
        if (!mounted) {
          return;
        }
        if (task.alreadyDownloaded || task.status == TaskStatus.done) {
          setState(() => _markDownloaded(video.viewkey));
        }
        if (task.alreadyDownloaded) {
          showAppSnack(context, '已经下载过，不用重复下载');
        }
      }).catchError((Object error) {
        if (!mounted) {
          return;
        }
        showAppSnack(context, error.toString(), error: true);
      }),
    );
  }

  Future<void> _downloadPopular() async {
    if (_downloadingPopular) {
      return;
    }
    final app = AppScope.of(context);
    final batch = <Porn91Video>[];
    for (final video in _cache.videos) {
      if (app.activeTaskFor(video.pageUrl) != null) {
        continue;
      }
      if (app.findExistingDownload(video.pageUrl) != null) {
        continue;
      }
      if (await app.porn91.hasDownloaded(video)) {
        continue;
      }
      batch.add(video);
    }
    if (!mounted) {
      return;
    }
    if (batch.isEmpty) {
      showQuickSnack(context, '没有可下载的视频');
      return;
    }
    setState(() => _downloadingPopular = true);
    var done = 0;
    var skipped = 0;
    try {
      showQuickSnack(context, '开始下载 ${batch.length} 个视频');
      for (final video in batch) {
        if (!mounted) {
          return;
        }
        final task = await app.downloadPorn91(video);
        if (task.alreadyDownloaded || task.status == TaskStatus.done) {
          _markDownloaded(video.viewkey);
        }
        if (task.alreadyDownloaded) {
          skipped += 1;
          continue;
        }
        if (task.status == TaskStatus.done) {
          done += 1;
        }
      }
    } finally {
      if (mounted) {
        setState(() => _downloadingPopular = false);
      }
    }
    if (!mounted) {
      return;
    }
    if (skipped > 0 && done == 0) {
      showQuickSnack(context, '这些视频都已经下载过，不用重复下载');
      return;
    }
    showQuickSnack(
      context,
      skipped > 0 ? '已下载 $done 个视频，跳过 $skipped 个重复' : '已下载 $done 个视频',
    );
  }

  Future<Set<String>> _downloadedViewkeys(List<Porn91Video> videos) async {
    final app = AppScope.of(context);
    final keys = <String>{};
    for (final video in videos) {
      if (app.findExistingDownload(video.pageUrl) != null ||
          await app.porn91.hasDownloaded(video)) {
        keys.add(video.viewkey);
      }
    }
    return keys;
  }

  int _columns(BuildContext context) {
    if (AppLayout.isCompact(context)) {
      return 2;
    }
    return 4;
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        IndexedStack(
          index: _feedIndex,
          sizing: StackFit.expand,
          children: [
            for (var i = 0; i < _feeds.length; i++) _buildBody(i),
          ],
        ),
        Positioned(
          left: 16.w,
          right: 128.w,
          bottom: 16.h,
          child: _Porn91FeedBar(
            feeds: _feeds,
            selected: _feedIndex,
            onSelect: _selectFeed,
          ),
        ),
        MediaHubFabs(
          onRefresh: () => _load(_feedIndex),
          refreshBusy: _cache.loading,
          onDownload: _downloadPopular,
          downloadBusy: _downloadingPopular,
        ),
      ],
    );
  }

  Widget _buildBody(int index) {
    final cache = _caches[index];
    final feed = _feeds[index];
    if (!cache.started || (cache.loading && cache.videos.isEmpty)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (cache.error != null && cache.videos.isEmpty) {
      return EmptyHint(
        icon: Icons.wifi_off_rounded,
        title: '${feed.label} 加载失败',
        detail: '${cache.error}\n请确认 VPN 已开启后再点右下角刷新。',
      );
    }
    if (cache.videos.isEmpty) {
      return EmptyHint(
        icon: Icons.smart_display_outlined,
        title: '暂时没有视频',
        detail: '没有读到${feed.label}视频。点右下角刷新。',
      );
    }
    final columns = _columns(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final basePadding = AppLayout.mediaHubPadding(context);
        final padding = basePadding.copyWith(bottom: basePadding.bottom + 36.h);
        final spacing = 10.w;
        final gridWidth = constraints.maxWidth - padding.horizontal;
        final tileWidth = (gridWidth - spacing * (columns - 1)) / columns;
        final titleHeight = 8.h * 2 + 12.sp * 1.25 * 2 + 6.h + 11.sp * 1.2 + 2;
        final tileHeight = tileWidth * 9 / 16 + titleHeight;
        final aspect = tileWidth / tileHeight;
        return CustomScrollView(
          controller: cache.scroll,
          slivers: [
            SliverPadding(
              padding: padding,
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  mainAxisSpacing: 10.h,
                  crossAxisSpacing: spacing,
                  childAspectRatio: aspect,
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, itemIndex) {
                    final video = cache.videos[itemIndex];
                    return _Porn91Tile(
                      video: video,
                      downloaded: cache.downloadedKeys.contains(video.viewkey),
                      onDownload: () => _download(video),
                    );
                  },
                  childCount: cache.videos.length,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _Porn91FeedBar extends StatelessWidget {
  const _Porn91FeedBar({
    required this.feeds,
    required this.selected,
    required this.onSelect,
  });

  final List<_Porn91Feed> feeds;
  final int selected;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return Align(
          alignment: Alignment.center,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: constraints.maxWidth),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999.w),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  height: 44.h,
                  padding: EdgeInsets.all(4.w),
                  decoration: BoxDecoration(
                    color: AppColors.surface.withValues(alpha: 0.82),
                    borderRadius: BorderRadius.circular(999.w),
                    border: Border.all(color: AppColors.border),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.28),
                        blurRadius: 18.w,
                        offset: Offset(0, 8.h),
                      ),
                    ],
                  ),
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    children: [
                      for (var i = 0; i < feeds.length; i++)
                        _chip(i, feeds[i].label),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _chip(int index, String label) {
    final active = index == selected;
    return Material(
      color: active ? AppColors.accent.withValues(alpha: 0.22) : Colors.transparent,
      borderRadius: BorderRadius.circular(999.w),
      child: InkWell(
        onTap: active ? null : () => onSelect(index),
        borderRadius: BorderRadius.circular(999.w),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 12.w, vertical: 8.h),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13.sp,
              fontWeight: active ? FontWeight.w800 : FontWeight.w500,
              color: active ? AppColors.text : AppColors.textMuted,
            ),
          ),
        ),
      ),
    );
  }
}

class _Porn91Tile extends StatelessWidget {
  const _Porn91Tile({
    required this.video,
    required this.downloaded,
    required this.onDownload,
  });

  final Porn91Video video;
  final bool downloaded;
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.surfaceAlt,
      borderRadius: BorderRadius.circular(12.w),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(
                  color: AppColors.surface,
                  child: video.thumbnail.isEmpty
                      ? Icon(Icons.movie_outlined, size: 36.w, color: AppColors.textMuted)
                      : AppNetworkImage(
                          url: video.thumbnail,
                          fit: BoxFit.contain,
                          httpHeaders: Porn91Service.imageHeaders,
                          error: Center(
                            child: Icon(
                              Icons.broken_image_outlined,
                              color: AppColors.textMuted,
                              size: 32.w,
                            ),
                          ),
                        ),
                ),
                if (downloaded)
                  Positioned(
                    top: 8.h,
                    left: 8.w,
                    child: Container(
                      padding: EdgeInsets.symmetric(horizontal: 6.w, vertical: 2.h),
                      decoration: BoxDecoration(
                        color: AppColors.success,
                        borderRadius: BorderRadius.circular(6.w),
                      ),
                      child: Text(
                        '已下载',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 11.sp,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  top: 8.h,
                  right: 8.w,
                  child: Material(
                    color: const Color(0xCC000000),
                    borderRadius: BorderRadius.circular(999.w),
                    child: InkWell(
                      onTap: onDownload,
                      borderRadius: BorderRadius.circular(999.w),
                      child: Padding(
                        padding: EdgeInsets.all(6.w),
                        child: Icon(
                          downloaded ? Icons.check_rounded : Icons.download_rounded,
                          size: 16.w,
                          color: downloaded ? AppColors.success : Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
                if (video.duration.isNotEmpty)
                  Positioned(
                    left: 8.w,
                    right: 8.w,
                    bottom: 8.h,
                    child: Row(
                      children: [
                        const Spacer(),
                        if (video.duration.isNotEmpty)
                          Container(
                            padding: EdgeInsets.symmetric(horizontal: 6.w, vertical: 2.h),
                            decoration: BoxDecoration(
                              color: const Color(0xCC000000),
                              borderRadius: BorderRadius.circular(6.w),
                            ),
                            child: Text(
                              video.duration,
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 11.sp,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(10.w, 8.h, 10.w, 8.h),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  video.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AppColors.text,
                    fontSize: 12.sp,
                    fontWeight: FontWeight.w600,
                    height: 1.25,
                  ),
                ),
                if (video.heat > 0 || video.likes > 0 || video.publishedAt.isNotEmpty) ...[
                  SizedBox(height: 4.h),
                  Row(
                    children: [
                      if (video.heat > 0) ...[
                        Icon(Icons.local_fire_department, size: 12.w, color: AppColors.textMuted),
                        SizedBox(width: 2.w),
                        Text(
                          formatCount(video.heat),
                          style: TextStyle(
                            color: AppColors.textMuted,
                            fontSize: 11.sp,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        SizedBox(width: 8.w),
                      ],
                      if (video.likes > 0) ...[
                        Icon(Icons.favorite, size: 12.w, color: AppColors.textMuted),
                        SizedBox(width: 2.w),
                        Text(
                          formatCount(video.likes),
                          style: TextStyle(
                            color: AppColors.textMuted,
                            fontSize: 11.sp,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        SizedBox(width: 8.w),
                      ],
                      if (video.publishedAt.isNotEmpty)
                        Flexible(
                          child: Text(
                            video.publishedAt,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: video.heat > 0 || video.likes > 0
                                ? TextAlign.right
                                : TextAlign.left,
                            style: TextStyle(
                              color: AppColors.textMuted,
                              fontSize: 11.sp,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
