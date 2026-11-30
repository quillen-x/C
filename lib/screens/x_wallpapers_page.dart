import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../models.dart';
import '../services/io_helpers.dart';
import '../theme.dart';
import '../widgets/app_layout.dart';
import '../widgets/app_scope.dart';
import '../widgets/common.dart';
import '../widgets/media_viewer.dart';
import '../widgets/x_feed_widgets.dart';
import 'x_following_page.dart';

class XWallpapersPage extends StatefulWidget {
  const XWallpapersPage({super.key});

  @override
  State<XWallpapersPage> createState() => _XWallpapersPageState();
}

class _WallpaperItem {
  const _WallpaperItem({
    required this.post,
    required this.media,
  });

  final XPost post;
  final XMedia media;
}

class _XWallpapersPageState extends State<XWallpapersPage> {
  final ScrollController _scroll = ScrollController();
  List<_WallpaperItem> _items = <_WallpaperItem>[];
  bool _loading = false;
  bool _started = false;
  bool _autoLoadScheduled = false;
  bool _downloading = false;
  String? _error;
  int _loadId = 0;

  static const _categoryKey = '壁纸';
  static const _hours = 24;
  static const _perUser = 10;
  static const _minLikes = 30;
  static const _columns = 5;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_autoLoadScheduled) {
      return;
    }
    final app = AppScope.of(context);
    if (!app.ready) {
      return;
    }
    _autoLoadScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _load();
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading) {
      return;
    }
    final compact = AppLayout.isCompact(context);
    final id = ++_loadId;
    final app = AppScope.of(context);
    setState(() {
      _started = true;
      _loading = true;
      _error = null;
      if (!compact || _items.isEmpty) {
        _items = <_WallpaperItem>[];
      }
    });
    try {
      final followed = app.settings.xFollowing
          .map((name) => name.trim().toLowerCase())
          .where((name) => name.isNotEmpty)
          .toSet();
      final rows = await app.accountDb.loadAll();
      final accounts = rows.where((account) {
        if (account.categoryKey != _categoryKey) {
          return false;
        }
        return followed.contains(account.username.toLowerCase());
      }).toList();
      if (!mounted || id != _loadId) {
        return;
      }
      if (accounts.isEmpty) {
        setState(() => _items = <_WallpaperItem>[]);
        return;
      }
      final accountMap = <String, XAccount>{
        for (final account in accounts) account.username.toLowerCase(): account,
      };
      final posts = await app.xFollowingService.fetchRecentFeed(
        accounts.map((account) => account.username).toList(),
        media: true,
        keep: (post) => post.hasPhotos,
        hours: _hours,
        perUser: _perUser,
        minLikes: _minLikes,
        onProgress: (items, done, total) {
          if (!mounted || id != _loadId) {
            return;
          }
          setState(() => _items = _flatten(items, accountMap));
        },
      );
      if (!mounted || id != _loadId) {
        return;
      }
      setState(() => _items = _flatten(posts, accountMap));
    } catch (error) {
      if (!mounted || id != _loadId) {
        return;
      }
      setState(() => _error = error.toString());
    } finally {
      if (mounted && id == _loadId) {
        setState(() => _loading = false);
      }
    }
  }

  List<_WallpaperItem> _flatten(
    List<XPost> posts,
    Map<String, XAccount> accountMap,
  ) {
    final cutoff = DateTime.now().subtract(const Duration(hours: _hours));
    final items = <_WallpaperItem>[];
    final seen = <String>{};
    for (final raw in posts) {
      final account = accountMap[raw.username.toLowerCase()];
      var post = raw;
      if (account != null &&
          (post.avatarUrl.isEmpty || post.authorName.isEmpty)) {
        post = post.copyWith(
          avatarUrl: post.avatarUrl.isNotEmpty ? post.avatarUrl : account.avatarUrl,
          authorName: post.authorName.isNotEmpty ? post.authorName : account.name,
        );
      }
      final at = post.publishedAt;
      if (at != null && at.isBefore(cutoff)) {
        continue;
      }
      for (final media in post.media) {
        if (media.kind != XMediaKind.photo) {
          continue;
        }
        final url = _photoUrl(media);
        if (url.isEmpty || !seen.add(url)) {
          continue;
        }
        items.add(_WallpaperItem(post: post, media: media));
      }
    }
    items.sort((a, b) {
      final likes = b.post.likes.compareTo(a.post.likes);
      if (likes != 0) {
        return likes;
      }
      final at = a.post.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bt = b.post.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return bt.compareTo(at);
    });
    return items;
  }

  String _photoUrl(XMedia media) {
    final original = media.originalUrl.trim();
    if (original.isNotEmpty) {
      return original;
    }
    return media.url.trim();
  }

  Future<void> _download(_WallpaperItem item) async {
    final url = _photoUrl(item.media);
    if (url.isEmpty) {
      return;
    }
    final app = AppScope.of(context);
    if (app.activeTaskFor(url) != null) {
      showAppSnack(context, '已经在下载列表中');
      return;
    }
    if (await IoHelpers.hasWallpaperDownload(app.settings.downloadDir, url) ||
        app.findExistingDownload(url) != null) {
      if (!mounted) {
        return;
      }
      showAppSnack(context, '已经下载过，不用重复下载');
      return;
    }
    final name = item.post.displayName;
    showQuickSnack(context, '已加入下载：$name');
    try {
      final task = await app.downloadWallpaper(
        url: url,
        username: item.post.username,
        displayName: name,
      );
      if (!mounted) {
        return;
      }
      if (task.alreadyDownloaded) {
        showAppSnack(context, '已经下载过，不用重复下载');
      }
    } catch (error) {
      if (!mounted) {
        return;
      }
      showAppSnack(context, error.toString(), error: true);
    }
  }

  Future<void> _downloadAll() async {
    if (_downloading) {
      return;
    }
    final app = AppScope.of(context);
    final batch = <_WallpaperItem>[];
    final seen = <String>{};
    var skipped = 0;
    for (final item in _items) {
      final url = _photoUrl(item.media);
      if (url.isEmpty || !seen.add(url)) {
        continue;
      }
      if (app.activeTaskFor(url) != null) {
        continue;
      }
      if (await IoHelpers.hasWallpaperDownload(app.settings.downloadDir, url) ||
          app.findExistingDownload(url) != null) {
        skipped += 1;
        continue;
      }
      batch.add(item);
    }
    if (!mounted) {
      return;
    }
    if (batch.isEmpty) {
      showQuickSnack(
        context,
        skipped > 0 ? '这些壁纸都已经下载过，不用重复下载' : '没有可下载的壁纸',
      );
      return;
    }
    setState(() => _downloading = true);
    var done = 0;
    try {
      showQuickSnack(context, '开始下载 ${batch.length} 张壁纸');
      for (final item in batch) {
        if (!mounted) {
          return;
        }
        final task = await app.downloadWallpaper(
          url: _photoUrl(item.media),
          username: item.post.username,
          displayName: item.post.displayName,
        );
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
        setState(() => _downloading = false);
      }
    }
    if (!mounted) {
      return;
    }
    showQuickSnack(
      context,
      skipped > 0 ? '已下载 $done 张壁纸，跳过 $skipped 张重复' : '已下载 $done 张壁纸',
    );
  }

  Future<void> _openProfile(_WallpaperItem item) async {
    final app = AppScope.of(context);
    var account = await app.accountDb.get(item.post.username);
    account ??= XAccount(
      username: item.post.username,
      name: item.post.displayName,
      description: '',
      avatarUrl: item.post.avatarUrl,
      profileUrl: 'https://x.com/${item.post.username}',
      followers: 0,
      following: 0,
      tweets: 0,
    );
    if (!mounted) {
      return;
    }
    final removed = await showAccountHome(context, account);
    if (!removed || !mounted) {
      return;
    }
    setState(() {
      _items.removeWhere(
        (entry) => entry.post.username.toLowerCase() == item.post.username.toLowerCase(),
      );
    });
  }

  void _openPhoto(_WallpaperItem item) {
    showPostMedia(
      context,
      <XMedia>[item.media],
      0,
      username: item.post.username,
      displayName: item.post.displayName,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        _buildBody(),
        MediaHubFabs(
          onRefresh: _load,
          refreshBusy: _loading,
          onDownload: _downloadAll,
          downloadBusy: _downloading,
        ),
      ],
    );
  }

  Widget _buildBody() {
    final compact = AppLayout.isCompact(context);
    if (!_started || (_loading && _items.isEmpty)) {
      if (compact) {
        return const Center(child: CircularProgressIndicator());
      }
      return const SizedBox.expand();
    }
    if (_error != null && _items.isEmpty) {
      return EmptyHint(
        icon: Icons.wifi_off_rounded,
        title: '壁纸加载失败',
        detail: '$_error\n点右下角刷新。',
      );
    }
    if (_items.isEmpty) {
      return EmptyHint(
        icon: Icons.wallpaper_outlined,
        title: _loading ? '正在获取壁纸' : '暂时没有壁纸',
        detail: _loading
            ? '正在读取「壁纸」分类里最近 24 小时、点赞超过 $_minLikes 的图片。'
            : '「壁纸」分类的博主最近 24 小时还没有点赞超过 $_minLikes 的图片。',
      );
    }
    return CustomScrollView(
      controller: _scroll,
      slivers: [
        SliverPadding(
          padding: AppLayout.mediaHubPadding(context),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: _columns,
              mainAxisSpacing: 10.h,
              crossAxisSpacing: 10.w,
              childAspectRatio: 0.72,
            ),
            delegate: SliverChildBuilderDelegate(
              (context, index) {
                final item = _items[index];
                return _WallpaperTile(
                  item: item,
                  onOpen: () => _openPhoto(item),
                  onProfile: () => _openProfile(item),
                  onDownload: () => _download(item),
                );
              },
              childCount: _items.length,
            ),
          ),
        ),
      ],
    );
  }
}

class _WallpaperTile extends StatelessWidget {
  const _WallpaperTile({
    required this.item,
    required this.onOpen,
    required this.onProfile,
    required this.onDownload,
  });

  final _WallpaperItem item;
  final VoidCallback onOpen;
  final VoidCallback onProfile;
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) {
    final imageUrl = item.media.listUrl.trim().isNotEmpty
        ? item.media.listUrl
        : item.media.url;
    return Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(12.w),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          InkWell(
            onTap: onOpen,
            child: AppNetworkImage(
              url: imageUrl,
              fit: BoxFit.cover,
              error: Center(
                child: Icon(
                  Icons.broken_image_outlined,
                  color: AppColors.textMuted,
                  size: 28.w,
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
                  child: Icon(Icons.download_rounded, size: 16.w, color: Colors.white),
                ),
              ),
            ),
          ),
          Positioned(
            right: 8.w,
            bottom: 8.h,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 6.w, vertical: 3.h),
              decoration: BoxDecoration(
                color: const Color(0xCC000000),
                borderRadius: BorderRadius.circular(999.w),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.favorite, size: 12.w, color: Colors.white),
                  SizedBox(width: 3.w),
                  Text(
                    formatCount(item.post.likes),
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 11.sp,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
          ),
          Positioned(
            left: 8.w,
            bottom: 8.h,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: onProfile,
                customBorder: const CircleBorder(),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 1.5),
                    boxShadow: const <BoxShadow>[
                      BoxShadow(
                        color: Color(0x66000000),
                        blurRadius: 8,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  child: XAvatar(url: item.post.avatarUrl, size: 28),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
