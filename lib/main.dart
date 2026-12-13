// CineVault v11.2.0 — Android Phone + TV (Fixed D-Pad Remote + Native Media3 OkHttp DoH+SNI HDR/DV) + Windows (Streamed curl.exe Bridge + Multi-Hop DoH)
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_displaymode/flutter_displaymode.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

// ================= CONFIG =================
const String WORKER_URL = 'https://cinevault-v10.bentenallseries.workers.dev';
const String APP_VERSION = '11.2.0';
// ==========================================

class DeviceEnv {
  static bool isTv = false;
  static bool get isDesktop => Platform.isWindows || Platform.isLinux || Platform.isMacOS;
  static bool get useFocusNav => isTv || isDesktop;
  static String get platformLabel {
    if (isTv) return 'Android TV';
    if (Platform.isWindows) return 'Windows PC';
    if (Platform.isAndroid) return 'Android';
    return Platform.operatingSystem;
  }

  static Future<void> detect() async {
    if (!Platform.isAndroid) {
      isTv = false;
      return;
    }
    try {
      const ch = MethodChannel('cinevault/media3_probe');
      final tv = await ch.invokeMethod<bool>('isAndroidTv').timeout(const Duration(milliseconds: 500));
      isTv = tv == true;
    } catch (_) {
      isTv = false;
    }
  }
}

class DesktopWindowBridge {
  static const MethodChannel _ch = MethodChannel('cinevault/desktop_window');
  static bool isFullscreen = false;

  static Future<void> setFullscreen(bool enable) async {
    if (!Platform.isWindows) return;
    isFullscreen = enable;
    try {
      await _ch.invokeMethod<void>('setFullscreen', {'fullscreen': enable});
    } catch (_) {}
  }

  static Future<void> toggleFullscreen() async {
    await setFullscreen(!isFullscreen);
  }
}

String generateDeviceId() {
  final rng = Random.secure();
  final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
  return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

int toIntSafe(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  return int.tryParse(v?.toString() ?? '') ?? fallback;
}

String toStrSafe(dynamic v, [String fallback = '']) {
  if (v == null) return fallback;
  return v.toString();
}

Map<String, dynamic> toMapSafe(dynamic v) {
  if (v is Map) return Map<String, dynamic>.from(v);
  return <String, dynamic>{};
}

List<Map<String, dynamic>> toMapListSafe(dynamic v) {
  if (v is List) {
    return v.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
  }
  return <Map<String, dynamic>>[];
}

bool isTruthyFlag(dynamic v) {
  if (v == true) return true;
  if (v is num) return v > 0;
  final s = v?.toString().trim().toLowerCase() ?? '';
  return s == 'true' || s == 'yes' || s == 'on' || (int.tryParse(s) ?? 0) > 0;
}

int parseTop10Rank(Map<String, dynamic> m) {
  for (final k in const [
    'top_10_rank',
    'top10_rank',
    'top10Rank',
    'top_rank',
    'topRank',
    'rank',
    'top10Order',
    'top10_order',
  ]) {
    final val = toIntSafe(m[k], 0);
    if (val > 0) return val;
  }
  for (final k in const ['top_10', 'top10', 'show_in_top10', 'showInTop10']) {
    final val = toIntSafe(m[k], 0);
    if (val >= 2 && val <= 10) return val;
  }
  return 0;
}

bool isTop10Item(Map<String, dynamic> m) {
  if (parseTop10Rank(m) > 0) return true;
  for (final k in const [
    'top_10',
    'top10',
    'show_in_top10',
    'show_in_top_10',
    'showInTop10',
    'isTop10',
    'is_top10',
    'inTop10',
    'in_top10',
    'topTen',
    'top_ten',
  ]) {
    if (isTruthyFlag(m[k])) return true;
  }
  final cat = toStrSafe(m['category'] ?? m['section']).toLowerCase();
  if (cat.contains('top 10') || cat.contains('top10')) return true;
  return false;
}

String fmtBytes(int b) {
  if (b >= 1073741824) return '${(b / 1073741824).toStringAsFixed(2)} GB';
  if (b >= 1048576) return '${(b / 1048576).toStringAsFixed(1)} MB';
  if (b >= 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
  return '$b B';
}

String fmtSpeed(double bps) {
  if (bps >= 1048576) return '${(bps / 1048576).toStringAsFixed(1)} MB/s';
  return '${(bps / 1024).toStringAsFixed(0)} KB/s';
}

String fmtEta(int remBytes, double bps) {
  if (bps <= 1024 || remBytes <= 0) return '';
  final sec = (remBytes / bps).round();
  if (sec < 60) return '~${sec}s left';
  return '~${sec ~/ 60}m ${sec % 60}s left';
}

String fmtDuration(Duration d) {
  final totalSec = d.inSeconds < 0 ? 0 : d.inSeconds;
  final h = totalSec ~/ 3600;
  final m = ((totalSec % 3600) ~/ 60).toString().padLeft(2, '0');
  final s = (totalSec % 60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

Future<T?> pushCinematic<T>(BuildContext context, Widget page) {
  return Navigator.push<T>(
    context,
    PageRouteBuilder<T>(
      transitionDuration: const Duration(milliseconds: 280),
      reverseTransitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (_, __, ___) => page,
      transitionsBuilder: (_, anim, secAnim, child) {
        final slideCurve = CurvedAnimation(
          parent: anim,
          curve: Curves.easeOutQuart,
          reverseCurve: Curves.easeInCubic,
        );
        final fadeCurve = CurvedAnimation(
          parent: anim,
          curve: Curves.easeOut,
        );
        return SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0.0, 0.05),
            end: Offset.zero,
          ).animate(slideCurve),
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.96, end: 1.0).animate(slideCurve),
            child: FadeTransition(
              opacity: fadeCurve,
              child: child,
            ),
          ),
        );
      },
    ),
  );
}

int _lastOpenActivityMs = 0;

Future<void> postViewerActivity({
  required String deviceId,
  required String userName,
  String deviceModel = 'Android',
  required String event,
  String title = '',
  String quality = '',
}) async {
  if (deviceId.isEmpty) return;
  if (event == 'open') {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastOpenActivityMs < 30 * 60 * 1000) return;
    _lastOpenActivityMs = now;
  }
  try {
    await http
        .post(
          Uri.parse('$WORKER_URL/activity'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'device_id': deviceId,
            'user_name': userName.isEmpty ? 'Viewer' : userName,
            'device_model': deviceModel,
            'app_version': APP_VERSION,
            'event': event,
            'title': title,
            'quality': quality,
          }),
        )
        .timeout(const Duration(seconds: 6));
  } catch (_) {}
}

// ================= CONTINUE WATCHING STORE =================

class ContinueWatchingStore {
  static List<Map<String, dynamic>>? _cache;

  static Future<List<Map<String, dynamic>>> loadAll() async {
    if (_cache != null) {
      return _cache!.map((e) => Map<String, dynamic>.from(e)).toList();
    }
    final p = await SharedPreferences.getInstance();
    final raw = p.getString('continue_watching');
    if (raw == null || raw.isEmpty) {
      _cache = <Map<String, dynamic>>[];
      return <Map<String, dynamic>>[];
    }
    try {
      _cache = toMapListSafe(jsonDecode(raw));
      return _cache!.map((e) => Map<String, dynamic>.from(e)).toList();
    } catch (_) {
      _cache = <Map<String, dynamic>>[];
      return <Map<String, dynamic>>[];
    }
  }

  static Map<String, dynamic>? findByIdSync(String itemId) {
    if (itemId.isEmpty || _cache == null) return null;
    for (final e in _cache!) {
      if (toStrSafe(e['id']) == itemId) return Map<String, dynamic>.from(e);
    }
    return null;
  }

  static Future<Map<String, dynamic>?> findById(String itemId) async {
    if (itemId.isEmpty) return null;
    final list = await loadAll();
    for (final e in list) {
      if (toStrSafe(e['id']) == itemId) return e;
    }
    return null;
  }

  static Future<void> saveEntry({
    required String itemId,
    required String title,
    required String subtitle,
    required String backdrop,
    required int posSec,
    required int durSec,
    required int epIdx,
    required int season,
    required int episode,
    required int varIdx,
    required String quality,
    required int serverSeasonIdx,
  }) async {
    if (itemId.isEmpty || durSec < 20 || posSec < 3) return;
    final bool finished = (durSec > 60 && posSec >= durSec - 20) || (posSec / max(1, durSec) >= 0.97);
    final entry = <String, dynamic>{
      'id': itemId,
      'title': title,
      'subtitle': subtitle,
      'backdrop': backdrop,
      'pos': posSec,
      'dur': durSec,
      'ep_idx': epIdx,
      'season': season,
      'episode': episode,
      'var_idx': varIdx,
      'quality': quality,
      'server_season_idx': serverSeasonIdx,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    };

    // Update in-memory cache SYNCHRONOUSLY before any await so exit/reopen never reads stale data
    final mem = _cache ?? <Map<String, dynamic>>[];
    mem.removeWhere((e) => toStrSafe(e['id']) == itemId);
    if (!finished) {
      mem.insert(0, entry);
    }
    _cache = mem.take(20).toList();

    final p = await SharedPreferences.getInstance();
    await p.setString('continue_watching', jsonEncode(_cache));
    CloudSyncEngine.instance.schedulePush();
  }

  static List<Map<String, dynamic>> snapshotSync() =>
      (_cache ?? const <Map<String, dynamic>>[]).map((e) => Map<String, dynamic>.from(e)).toList();

  static Future<bool> mergeFromCloud(List<Map<String, dynamic>> remote) async {
    if (remote.isEmpty) return false;
    final local = await loadAll();
    final byId = <String, Map<String, dynamic>>{};
    for (final e in local) {
      final id = toStrSafe(e['id']);
      if (id.isNotEmpty) byId[id] = Map<String, dynamic>.from(e);
    }
    bool changed = false;
    for (final r in remote) {
      final id = toStrSafe(r['id']);
      if (id.isEmpty) continue;
      final existing = byId[id];
      final rTs = toIntSafe(r['updated_at'], 0);
      final lTs = existing != null ? toIntSafe(existing['updated_at'], 0) : -1;
      if (existing == null || rTs > lTs) {
        byId[id] = Map<String, dynamic>.from(r);
        changed = true;
      }
    }
    if (!changed) return false;
    final merged = byId.values.toList()
      ..sort((a, b) => toIntSafe(b['updated_at'], 0).compareTo(toIntSafe(a['updated_at'], 0)));
    _cache = merged.take(20).toList();
    final p = await SharedPreferences.getInstance();
    await p.setString('continue_watching', jsonEncode(_cache));
    return true;
  }

  static Future<void> removeById(String itemId) async {
    final list = await loadAll();
    list.removeWhere((e) => toStrSafe(e['id']) == itemId);
    _cache = list;
    final p = await SharedPreferences.getInstance();
    await p.setString('continue_watching', jsonEncode(list));
    CloudSyncEngine.instance.schedulePush();
  }

  static Future<void> pruneMissing(Set<String> validIds) async {
    final list = await loadAll();
    final before = list.length;
    list.removeWhere((e) => !validIds.contains(toStrSafe(e['id'])));
    _cache = list;
    final p = await SharedPreferences.getInstance();
    if (list.length != before) {
      await p.setString('continue_watching', jsonEncode(list));
    }
    final myList = p.getStringList('my_list');
    if (myList != null) {
      final cleaned = myList.where((id) => validIds.contains(id)).toList();
      if (cleaned.length != myList.length) {
        await p.setStringList('my_list', cleaned);
      }
    }
  }
}

// ================= EPISODE-WISE PROGRESS & WATCHED STORE =================

class EpisodeProgressStore {
  static Map<String, Map<String, dynamic>>? _cache;

  static String epKey(String itemId, int season, int episode) =>
      '${itemId}_S${season}_E$episode';

  static Map<String, dynamic>? findSync(String itemId, int season, int episode) {
    if (itemId.isEmpty || episode <= 0 || _cache == null) return null;
    final entry = _cache![epKey(itemId, season, episode)];
    return entry != null ? Map<String, dynamic>.from(entry) : null;
  }

  static Future<Map<String, Map<String, dynamic>>> loadAll() async {
    if (_cache != null) return _cache!;
    final p = await SharedPreferences.getInstance();
    final raw = p.getString('episode_progress_v1');
    final map = <String, Map<String, dynamic>>{};
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = toMapSafe(jsonDecode(raw));
        decoded.forEach((k, v) {
          map[k] = toMapSafe(v);
        });
      } catch (_) {}
    }
    _cache = map;
    return map;
  }

  static Future<void> saveEpisode({
    required String itemId,
    required int season,
    required int episode,
    required int posSec,
    required int durSec,
    bool forceWatched = false,
  }) async {
    if (itemId.isEmpty || episode <= 0 || durSec < 15) return;
    final key = epKey(itemId, season, episode);
    final bool watched = forceWatched ||
        (durSec > 60 && posSec >= durSec - 30) ||
        (posSec / max(1, durSec) >= 0.90);
    final rec = <String, dynamic>{
      'pos': watched ? durSec : posSec,
      'dur': durSec,
      'watched': watched,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    // Update in-memory cache SYNCHRONOUSLY before any await!
    final map = _cache ?? <String, Map<String, dynamic>>{};
    map[key] = rec;
    _cache = map;
    final p = await SharedPreferences.getInstance();
    await p.setString('episode_progress_v1', jsonEncode(map));
    CloudSyncEngine.instance.schedulePush();
  }

  static Map<String, Map<String, dynamic>> snapshotSync() {
    final out = <String, Map<String, dynamic>>{};
    (_cache ?? const <String, Map<String, dynamic>>{}).forEach((k, v) {
      out[k] = Map<String, dynamic>.from(v);
    });
    return out;
  }

  static Future<bool> mergeFromCloud(Map<String, dynamic> remote) async {
    if (remote.isEmpty) return false;
    final local = await loadAll();
    bool changed = false;
    remote.forEach((k, v) {
      final rm = toMapSafe(v);
      if (rm.isEmpty) return;
      final existing = local[k];
      final rTs = toIntSafe(rm['ts'], 0);
      final lTs = existing != null ? toIntSafe(existing['ts'], 0) : -1;
      if (existing == null || rTs > lTs) {
        local[k] = rm;
        changed = true;
      }
    });
    if (!changed) return false;
    _cache = local;
    final p = await SharedPreferences.getInstance();
    await p.setString('episode_progress_v1', jsonEncode(local));
    return true;
  }
}

// ================= CROSS-DEVICE CLOUD SYNC (MOBILE <-> ANDROID TV <-> WINDOWS LAPTOP) =================

class CloudSyncEngine {
  static final CloudSyncEngine instance = CloudSyncEngine._();
  CloudSyncEngine._();

  String _syncCode = '';
  String _syncPin = '';
  String statusLabel = 'Ready';
  Timer? _debounceTimer;
  bool _pushing = false;
  bool _pulling = false;
  String _lastPushedSig = '';
  int _lastPullMs = 0;

  String get syncCode => _syncCode;
  String get syncPin => _syncPin;

  String _generatePin() {
    final rng = Random.secure();
    return (1000 + rng.nextInt(9000)).toString();
  }

  String _normalize(String raw) =>
      raw.trim().toUpperCase().replaceAll(RegExp(r'[^A-Z0-9_-]'), '');

  String _normalizePin(String raw) =>
      raw.trim().replaceAll(RegExp(r'[^0-9]'), '');

  String buildCodeFromNamePin(String name, String pin) {
    final cleanName = _normalize(name);
    final cleanPin = _normalizePin(pin);
    final safeName = cleanName.length > 16 ? cleanName.substring(0, 16) : (cleanName.isEmpty ? 'USER' : cleanName);
    return '${safeName}_$cleanPin';
  }

  Future<void> init() async {
    final p = await SharedPreferences.getInstance();
    final savedName = p.getString('user_name') ?? '';
    var savedPin = _normalizePin(p.getString('sync_pin') ?? '');
    var savedCode = _normalize(p.getString('sync_code') ?? '');
    if (savedPin.length < 4) {
      savedPin = _generatePin();
      await p.setString('sync_pin', savedPin);
    }
    if (savedCode.length < 4 && savedName.isNotEmpty) {
      savedCode = buildCodeFromNamePin(savedName, savedPin);
      await p.setString('sync_code', savedCode);
    }
    _syncPin = savedPin;
    _syncCode = savedCode;
  }

  Future<bool> linkNameAndPin(String name, String rawPin) async {
    final cleanName = name.trim();
    var pin = _normalizePin(rawPin);
    if (cleanName.isEmpty) return false;
    if (pin.length < 4) {
      pin = _syncPin.length >= 4 ? _syncPin : _generatePin();
    }
    if (pin.length > 8) pin = pin.substring(0, 8);
    final code = buildCodeFromNamePin(cleanName, pin);
    final p = await SharedPreferences.getInstance();
    await p.setString('user_name', cleanName);
    await p.setString('sync_pin', pin);
    await p.setString('sync_code', code);
    _syncPin = pin;
    _syncCode = code;
    _lastPushedSig = '';
    final pulled = await pullAndMerge(force: true);
    await pushNow(force: true);
    return pulled;
  }

  Future<bool> linkSyncCode(String rawCode) async {
    final clean = _normalize(rawCode);
    if (clean.length < 4 || clean.length > 28) return false;
    final p = await SharedPreferences.getInstance();
    _syncCode = clean;
    await p.setString('sync_code', clean);
    _lastPushedSig = '';
    final pulled = await pullAndMerge(force: true);
    await pushNow(force: true);
    return pulled;
  }

  void schedulePush() {
    if (_syncCode.isEmpty) return;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(seconds: 15), () {
      unawaited(pushNow());
    });
  }

  Future<bool> pushNow({bool force = false}) async {
    if (_syncCode.isEmpty || _pushing) return false;
    _debounceTimer?.cancel();
    _pushing = true;
    try {
      final p = await SharedPreferences.getInstance();
      final cw = ContinueWatchingStore.snapshotSync();
      final ep = EpisodeProgressStore.snapshotSync();
      final myList = p.getStringList('my_list') ?? <String>[];
      final sig = jsonEncode({'c': _syncCode, 'cw': cw, 'ep': ep, 'ml': myList});
      if (!force && sig == _lastPushedSig) {
        return true;
      }
      final res = await http
          .post(
            Uri.parse('$WORKER_URL/sync'),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({
              'code': _syncCode,
              'continue_watching': cw,
              'episode_progress': ep,
              'my_list': myList,
              'updated_at': DateTime.now().millisecondsSinceEpoch,
            }),
          )
          .timeout(const Duration(seconds: 7));
      if (res.statusCode == 200) {
        _lastPushedSig = sig;
        statusLabel = 'Synced';
        return true;
      }
      if (res.statusCode == 404) {
        statusLabel = 'Worker /sync not added yet';
      }
      return false;
    } catch (_) {
      return false;
    } finally {
      _pushing = false;
    }
  }

  Future<bool> pullAndMerge({bool force = false}) async {
    if (_syncCode.isEmpty || _pulling) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && (now - _lastPullMs) < 3 * 60 * 1000) return false;
    _pulling = true;
    _lastPullMs = now;
    try {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final res = await http
          .get(
            Uri.parse('$WORKER_URL/sync?code=${Uri.encodeComponent(_syncCode)}&_t=$ts'),
            headers: const {'Cache-Control': 'no-cache'},
          )
          .timeout(const Duration(seconds: 7));
      if (res.statusCode == 404) {
        statusLabel = 'Worker /sync not added yet';
        return false;
      }
      if (res.statusCode != 200) return false;
      final data = toMapSafe(jsonDecode(res.body));
      if (data['ok'] != true) return false;
      final payload = toMapSafe(data['data'] ?? data);
      bool changed = false;

      final remoteCw = toMapListSafe(payload['continue_watching']);
      if (await ContinueWatchingStore.mergeFromCloud(remoteCw)) changed = true;

      final remoteEp = toMapSafe(payload['episode_progress']);
      if (await EpisodeProgressStore.mergeFromCloud(remoteEp)) changed = true;

      final rawMyList = payload['my_list'];
      if (rawMyList is List && rawMyList.isNotEmpty) {
        final p = await SharedPreferences.getInstance();
        final merged = <String>{
          ...(p.getStringList('my_list') ?? const <String>[]),
          ...rawMyList.map((e) => toStrSafe(e)).where((s) => s.isNotEmpty),
        }.toList();
        await p.setStringList('my_list', merged);
        changed = true;
      }
      statusLabel = 'Synced';
      return changed;
    } catch (_) {
      return false;
    } finally {
      _pulling = false;
    }
  }
}

// ================= ORIGINAL EPISODE NAMES (TMDB + ZERO-KEY TVMAZE + FILENAME) =================

class EpisodeMeta {
  final int season;
  final int episode;
  final String name;
  final String stillUrl;
  final String overview;
  final int runtimeMin;

  EpisodeMeta({
    required this.season,
    required this.episode,
    required this.name,
    this.stillUrl = '',
    this.overview = '',
    this.runtimeMin = 0,
  });

  Map<String, dynamic> toJson() => {
        's': season,
        'e': episode,
        'n': name,
        'img': stillUrl,
        'ov': overview,
        'rt': runtimeMin,
      };

  static EpisodeMeta fromJson(Map<String, dynamic> m) => EpisodeMeta(
        season: toIntSafe(m['s'], 1),
        episode: toIntSafe(m['e'], 0),
        name: toStrSafe(m['n']),
        stillUrl: toStrSafe(m['img']),
        overview: toStrSafe(m['ov']),
        runtimeMin: toIntSafe(m['rt'], 0),
      );
}

class EpisodeMetaStore {
  static final EpisodeMetaStore instance = EpisodeMetaStore._();
  EpisodeMetaStore._();

  String serverTmdbKey = '';
  final Map<String, Map<int, EpisodeMeta>> _seasonCache = {};
  final Map<String, Future<Map<int, EpisodeMeta>>> _inflight = {};
  bool _diskLoaded = false;

  String _cacheKey(String itemId, int season) => '${itemId}_S$season';

  Future<void> loadFromDisk() async {
    if (_diskLoaded) return;
    _diskLoaded = true;
    try {
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}/ep_meta_cache.json');
      if (!await f.exists()) return;
      final decoded = toMapSafe(jsonDecode(await f.readAsString()));
      decoded.forEach((k, v) {
        final epMap = <int, EpisodeMeta>{};
        final inner = toMapSafe(v);
        inner.forEach((ek, ev) {
          final epNum = int.tryParse(ek) ?? 0;
          if (epNum > 0) {
            epMap[epNum] = EpisodeMeta.fromJson(toMapSafe(ev));
          }
        });
        if (epMap.isNotEmpty) _seasonCache[k] = epMap;
      });
    } catch (_) {}
  }

  Future<void> _saveToDisk() async {
    try {
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}/ep_meta_cache.json');
      final out = <String, dynamic>{};
      final keys = _seasonCache.keys.toList();
      final keep = keys.length > 80 ? keys.sublist(keys.length - 80) : keys;
      for (final k in keep) {
        final inner = <String, dynamic>{};
        _seasonCache[k]!.forEach((epNum, meta) {
          inner['$epNum'] = meta.toJson();
        });
        out[k] = inner;
      }
      await f.writeAsString(jsonEncode(out));
    } catch (_) {}
  }

  Map<int, EpisodeMeta>? getCachedSync(String itemId, int season) =>
      _seasonCache[_cacheKey(itemId, season)];

  Future<Map<int, EpisodeMeta>> fetchSeasonMeta({
    required Map<String, dynamic> item,
    required int seasonNumber,
  }) async {
    await loadFromDisk();
    final itemId = toStrSafe(item['id']);
    final key = _cacheKey(itemId, seasonNumber);
    final existing = _seasonCache[key];
    if (existing != null && existing.isNotEmpty) return existing;

    final running = _inflight[key];
    if (running != null) return running;

    final fut = _resolveSeasonMeta(item, seasonNumber, key);
    _inflight[key] = fut;
    try {
      return await fut;
    } finally {
      _inflight.remove(key);
    }
  }

  String _cleanShowTitle(String raw) {
    var t = raw.trim();
    t = t.replaceAll(RegExp(r'\(\d{4}\)'), '');
    t = t.replaceAll(RegExp(r'\bSeason\s*\d+\b', caseSensitive: false), '');
    t = t.replaceAll(RegExp(r'\bS\d{1,2}\b', caseSensitive: false), '');
    t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
    return t;
  }

  Future<Map<int, EpisodeMeta>> _resolveSeasonMeta(
    Map<String, dynamic> item,
    int seasonNumber,
    String cacheKey,
  ) async {
    final result = <int, EpisodeMeta>{};

    final rawServerEps = toMapListSafe(item['episodes']);
    for (final ep in rawServerEps) {
      final s = toIntSafe(ep['season'] ?? ep['season_number'], seasonNumber);
      final e = toIntSafe(ep['episode'] ?? ep['episode_number'], 0);
      final name = toStrSafe(ep['name'] ?? ep['title'] ?? ep['episode_name']);
      if (s == seasonNumber && e > 0 && name.isNotEmpty) {
        final still = toStrSafe(ep['still_url'] ?? ep['still']);
        final stillPath = toStrSafe(ep['still_path']);
        result[e] = EpisodeMeta(
          season: seasonNumber,
          episode: e,
          name: name,
          stillUrl: still.isNotEmpty
              ? still
              : (stillPath.isNotEmpty ? 'https://image.tmdb.org/t/p/w500$stillPath' : ''),
          overview: toStrSafe(ep['overview']),
          runtimeMin: toIntSafe(ep['runtime'], 0),
        );
      }
    }
    if (result.isNotEmpty) {
      _seasonCache[cacheKey] = result;
      _saveToDisk();
      return result;
    }

    final title = _cleanShowTitle(toStrSafe(item['title']));
    final tmdbId = toIntSafe(item['tmdb_id'] ?? item['tmdbId'], 0);

    if (serverTmdbKey.isNotEmpty) {
      final tmdbHit = await _fetchFromTmdbDirect(
        tmdbId: tmdbId,
        title: title,
        seasonNumber: seasonNumber,
        apiKey: serverTmdbKey,
      );
      if (tmdbHit.isNotEmpty) {
        _seasonCache[cacheKey] = tmdbHit;
        _saveToDisk();
        return tmdbHit;
      }
    } else if (tmdbId > 0) {
      final proxyHit = await _fetchFromWorkerTmdbProxy(tmdbId, seasonNumber);
      if (proxyHit.isNotEmpty) {
        _seasonCache[cacheKey] = proxyHit;
        _saveToDisk();
        return proxyHit;
      }
    }

    if (title.isNotEmpty) {
      final tvmazeHit = await _fetchFromTvMaze(title, seasonNumber);
      if (tvmazeHit.isNotEmpty) {
        _seasonCache[cacheKey] = tvmazeHit;
        _saveToDisk();
        return tvmazeHit;
      }
    }

    return result;
  }

  Future<Map<int, EpisodeMeta>> _fetchFromWorkerTmdbProxy(int tmdbId, int seasonNumber) async {
    final map = <int, EpisodeMeta>{};
    try {
      final res = await http
          .get(Uri.parse('$WORKER_URL/tmdb/tv/$tmdbId/season/$seasonNumber'))
          .timeout(const Duration(seconds: 5));
      if (res.statusCode == 200) {
        final data = toMapSafe(jsonDecode(res.body));
        final eps = toMapListSafe(data['episodes']);
        for (final ep in eps) {
          final e = toIntSafe(ep['episode_number'], 0);
          final name = toStrSafe(ep['name']);
          if (e > 0 && name.isNotEmpty) {
            final sp = toStrSafe(ep['still_path']);
            map[e] = EpisodeMeta(
              season: seasonNumber,
              episode: e,
              name: name,
              stillUrl: sp.isNotEmpty ? 'https://image.tmdb.org/t/p/w500$sp' : '',
              overview: toStrSafe(ep['overview']),
              runtimeMin: toIntSafe(ep['runtime'], 0),
            );
          }
        }
      }
    } catch (_) {}
    return map;
  }

  Future<Map<int, EpisodeMeta>> _fetchFromTmdbDirect({
    required int tmdbId,
    required String title,
    required int seasonNumber,
    required String apiKey,
  }) async {
    final map = <int, EpisodeMeta>{};
    try {
      final isBearer = apiKey.length > 40;
      final headers = isBearer ? {'Authorization': 'Bearer $apiKey'} : <String, String>{};
      int resolvedId = tmdbId;
      if (resolvedId <= 0 && title.isNotEmpty) {
        final sUri = isBearer
            ? Uri.parse('https://api.themoviedb.org/3/search/tv?query=${Uri.encodeComponent(title)}')
            : Uri.parse('https://api.themoviedb.org/3/search/tv?api_key=${Uri.encodeComponent(apiKey)}&query=${Uri.encodeComponent(title)}');
        final sRes = await http.get(sUri, headers: headers).timeout(const Duration(seconds: 7));
        if (sRes.statusCode == 200) {
          final results = toMapListSafe(toMapSafe(jsonDecode(sRes.body))['results']);
          if (results.isNotEmpty) resolvedId = toIntSafe(results.first['id'], 0);
        }
      }
      if (resolvedId <= 0) return map;
      final epUri = isBearer
          ? Uri.parse('https://api.themoviedb.org/3/tv/$resolvedId/season/$seasonNumber')
          : Uri.parse('https://api.themoviedb.org/3/tv/$resolvedId/season/$seasonNumber?api_key=${Uri.encodeComponent(apiKey)}');
      final res = await http.get(epUri, headers: headers).timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final eps = toMapListSafe(toMapSafe(jsonDecode(res.body))['episodes']);
        for (final ep in eps) {
          final e = toIntSafe(ep['episode_number'], 0);
          final name = toStrSafe(ep['name']);
          if (e > 0 && name.isNotEmpty) {
            final sp = toStrSafe(ep['still_path']);
            map[e] = EpisodeMeta(
              season: seasonNumber,
              episode: e,
              name: name,
              stillUrl: sp.isNotEmpty ? 'https://image.tmdb.org/t/p/w500$sp' : '',
              overview: toStrSafe(ep['overview']),
              runtimeMin: toIntSafe(ep['runtime'], 0),
            );
          }
        }
      }
    } catch (_) {}
    return map;
  }

  Future<Map<int, EpisodeMeta>> _fetchFromTvMaze(String title, int seasonNumber) async {
    final map = <int, EpisodeMeta>{};
    try {
      final uri = Uri.parse(
        'https://api.tvmaze.com/singlesearch/shows?q=${Uri.encodeComponent(title)}&embed=episodes',
      );
      final res = await http.get(uri).timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final data = toMapSafe(jsonDecode(res.body));
        final embedded = toMapSafe(data['_embedded']);
        final eps = toMapListSafe(embedded['episodes']);
        for (final ep in eps) {
          final s = toIntSafe(ep['season'], 0);
          final e = toIntSafe(ep['number'], 0);
          final name = toStrSafe(ep['name']);
          if (s == seasonNumber && e > 0 && name.isNotEmpty) {
            final img = toMapSafe(ep['image']);
            final still = toStrSafe(img['medium'] ?? img['original']);
            final rawSum = toStrSafe(ep['summary']).replaceAll(RegExp(r'<[^>]*>'), '').trim();
            map[e] = EpisodeMeta(
              season: seasonNumber,
              episode: e,
              name: name,
              stillUrl: still,
              overview: rawSum,
              runtimeMin: toIntSafe(ep['runtime'], 0),
            );
          }
        }
      }
    } catch (_) {}
    return map;
  }
}

// ================= QUALITY & EPISODE GROUPING ENGINE =================

class QualityVariant {
  final Map<String, dynamic> raw;
  final String qualityLabel;
  final int qualityRank;
  final String extraTags;
  final int sizeBytes;
  final String directUrl;
  final String fileName;

  QualityVariant({
    required this.raw,
    required this.qualityLabel,
    required this.qualityRank,
    required this.extraTags,
    required this.sizeBytes,
    required this.directUrl,
    required this.fileName,
  });
}

class EpisodeGroup {
  final int season;
  final int episode;
  final String title;
  final List<QualityVariant> variants;

  EpisodeGroup({
    required this.season,
    required this.episode,
    required this.title,
    required this.variants,
  });

  bool get isEpisode => episode > 0;

  /// Default quality is always 1080p (if available), else 720p, else first available.
  int get defaultVariantIndex {
    if (variants.isEmpty) return 0;
    final idx1080 = variants.indexWhere(
      (v) => v.qualityRank == 300 || v.qualityLabel.toLowerCase().contains('1080'),
    );
    if (idx1080 != -1) return idx1080;
    final idx720 = variants.indexWhere(
      (v) => v.qualityRank == 200 || v.qualityLabel.toLowerCase().contains('720'),
    );
    if (idx720 != -1) return idx720;
    return 0;
  }
}

class MediaGrouper {
  static QualityVariant parseVariant(Map<String, dynamic> f) {
    final name = toStrSafe(f['name']);
    final folder = toStrSafe(f['folder']);
    final qRaw = toStrSafe(f['quality']);
    final combined = '$qRaw $name $folder'.toLowerCase();

    String label = 'HD';
    int rank = 150;
    if (combined.contains('2160') || combined.contains('4k') || combined.contains('uhd')) {
      label = '4K UHD';
      rank = 400;
    } else if (combined.contains('1080')) {
      label = '1080p';
      rank = 300;
    } else if (combined.contains('720')) {
      label = '720p';
      rank = 200;
    } else if (combined.contains('480') || combined.contains('360')) {
      label = '480p';
      rank = 100;
    } else if (qRaw.isNotEmpty) {
      label = qRaw;
    }

    final tags = <String>[];
    if (combined.contains('imax')) tags.add('IMAX');
    final hasDv = RegExp(r'(?:^|[\s._\-\[\(])(dv|dovi)(?:$|[\s._\-\]\)])').hasMatch(combined) ||
        combined.contains('dolby vision') ||
        combined.contains('dolby.vision');
    if (hasDv) tags.add('DOLBY VISION');
    if (combined.contains('hdr10+') || combined.contains('hdr10plus')) {
      tags.add('HDR10+');
    } else if (combined.contains('hdr')) {
      tags.add('HDR');
    } else if (combined.contains('hlg')) {
      tags.add('HLG');
    }
    if (combined.contains('atmos')) tags.add('ATMOS');
    if (combined.contains('10bit') || combined.contains('10-bit')) tags.add('10-bit');
    if (combined.contains('av1')) {
      tags.add('AV1');
    } else if (combined.contains('hevc') || combined.contains('x265') || combined.contains('h265') || combined.contains('h.265')) {
      tags.add('HEVC');
    }

    String resolvedLink = toStrSafe(f['link'] ?? f['direct_url'] ?? f['url']);
    final provider = toStrSafe(f['provider']).toLowerCase();
    final bzId = toStrSafe(f['bz_id'] ?? f['buzz_id'] ?? f['buzzId']);
    if (bzId.isNotEmpty && (resolvedLink.isEmpty || !HybridEngine.isBuzzheavierUrl(resolvedLink))) {
      resolvedLink = 'https://buzzheavier.com/$bzId';
    } else if (provider == 'buzzheavier' && resolvedLink.isEmpty) {
      final fid = toStrSafe(f['id']);
      if (fid.isNotEmpty) {
        resolvedLink = 'https://buzzheavier.com/$fid';
      }
    }

    return QualityVariant(
      raw: f,
      qualityLabel: label,
      qualityRank: rank,
      extraTags: tags.take(3).join(' • '),
      sizeBytes: toIntSafe(f['size'], 0),
      directUrl: resolvedLink,
      fileName: name,
    );
  }

  static String extractFilenameEpisodeTitle(String fileName) {
    if (fileName.isEmpty) return '';
    var s = fileName.replaceAll(RegExp(r'\.[a-zA-Z0-9]{2,4}$'), '');
    final m = RegExp(
      r'(?:S\d{1,2}\s*[.\-_ ]*E\d{1,3}|\b\d{1,2}x\d{1,3}\b|\b(?:Ep|Episode)\s*[.\-_ ]*\d{1,3}\b)[.\-_ ]*(.*)$',
      caseSensitive: false,
    ).firstMatch(s);
    if (m == null) return '';
    var tail = (m.group(1) ?? '').trim();
    if (tail.isEmpty) return '';
    final cut = RegExp(
      r'[\.\-_ \(\[]+(?:2160p|1080p|720p|480p|4k|uhd|web[\.\-_ ]?dl|webrip|bluray|bdrip|hdrip|hevc|x265|x264|h\.?265|h\.?264|10bit|hdr|dv|dovi|imax|ddp|atmos|aac|ac3|eac3|dual|multi|tamil|telugu|hindi|english|malayalam)\b',
      caseSensitive: false,
    ).firstMatch(tail);
    if (cut != null) {
      tail = tail.substring(0, cut.start);
    }
    tail = tail.replaceAll(RegExp(r'[._]+'), ' ').replaceAll(RegExp(r'\s+-\s*$'), '').trim();
    if (tail.length < 2 || tail.length > 60) return '';
    if (RegExp(r'^\d+$').hasMatch(tail)) return '';
    return tail;
  }

  static List<int> extractSeasonEpisode(Map<String, dynamic> f) {
    final int s = toIntSafe(f['season'], 0);
    final int e = toIntSafe(f['episode'], 0);
    if (e > 0) {
      return [s > 0 ? s : 1, e];
    }
    final text = '${toStrSafe(f['folder'])} ${toStrSafe(f['name'])}';
    final seMatch = RegExp(r'S(\d{1,2})\s*[.\-_ ]*E(\d{1,3})', caseSensitive: false).firstMatch(text);
    if (seMatch != null) {
      return [
        int.tryParse(seMatch.group(1) ?? '1') ?? 1,
        int.tryParse(seMatch.group(2) ?? '0') ?? 0,
      ];
    }
    final xMatch = RegExp(r'\b(\d{1,2})x(\d{1,3})\b', caseSensitive: false).firstMatch(text);
    if (xMatch != null) {
      return [
        int.tryParse(xMatch.group(1) ?? '1') ?? 1,
        int.tryParse(xMatch.group(2) ?? '0') ?? 0,
      ];
    }
    final epMatch = RegExp(r'\b(?:Ep|Episode)\s*[.\-_ ]*(\d{1,3})\b', caseSensitive: false).firstMatch(text);
    if (epMatch != null) {
      final sMatch = RegExp(r'\bSeason\s*[.\-_ ]*(\d{1,2})\b', caseSensitive: false).firstMatch(text);
      final parsedS = sMatch != null ? (int.tryParse(sMatch.group(1) ?? '1') ?? 1) : (s > 0 ? s : 1);
      return [parsedS, int.tryParse(epMatch.group(1) ?? '0') ?? 0];
    }
    return [s, 0];
  }

  static List<EpisodeGroup> groupFiles(List<Map<String, dynamic>> files, String fallbackTitle) {
    final Map<String, List<QualityVariant>> bucket = {};
    final Map<String, List<int>> keyMeta = {};

    for (final f in files) {
      final se = extractSeasonEpisode(f);
      final key = '${se[0]}_${se[1]}';
      final variant = parseVariant(f);
      bucket.putIfAbsent(key, () => <QualityVariant>[]).add(variant);
      keyMeta[key] = se;
    }

    final groups = <EpisodeGroup>[];
    bucket.forEach((key, variants) {
      final se = keyMeta[key]!;
      variants.sort((a, b) {
        final cmp = b.qualityRank.compareTo(a.qualityRank);
        if (cmp != 0) return cmp;
        return b.sizeBytes.compareTo(a.sizeBytes);
      });
      final epNum = se[1];
      final parsedFromFile = epNum > 0 ? extractFilenameEpisodeTitle(variants.first.fileName) : '';
      final title = epNum > 0
          ? (parsedFromFile.isNotEmpty ? parsedFromFile : 'Episode $epNum')
          : fallbackTitle;
      groups.add(EpisodeGroup(
        season: se[0],
        episode: epNum,
        title: title,
        variants: variants,
      ));
    });

    groups.sort((a, b) {
      final sc = a.season.compareTo(b.season);
      if (sc != 0) return sc;
      return a.episode.compareTo(b.episode);
    });

    return groups;
  }
}

// ================= ZERO-LAG 1 GB DISK + RAM PRELOAD CACHE =================

class ResolvedEntry {
  final String token;
  final List<Map<String, dynamic>> rawFiles;
  final int savedAtMs;
  final String mirrorKey;
  final bool hasMoreMirrors;

  ResolvedEntry({
    required this.token,
    required this.rawFiles,
    required this.savedAtMs,
    this.mirrorKey = '',
    this.hasMoreMirrors = false,
  });

  bool get isFresh =>
      DateTime.now().millisecondsSinceEpoch - savedAtMs < 20 * 60 * 1000;

  Map<String, dynamic> toJson() => {
        'token': token,
        'files': rawFiles,
        'ts': savedAtMs,
        'm_key': mirrorKey,
        'has_more': hasMoreMirrors,
      };
}

class SilentFailoverResult {
  final ResolvedEntry? entry;
  final bool noMoreMirrors;

  const SilentFailoverResult({
    this.entry,
    this.noMoreMirrors = false,
  });
}

class DiskCacheHelper {
  static Directory? _cachedImgDir;
  static final Map<String, File> _memFileMap = {};
  static final Map<String, Future<File?>> _inflightImages = {};
  static final http.Client _sharedClient = http.Client();

  static Future<void> warmUpIndex() async {
    try {
      final dir = await imageCacheDir();
      await for (final e in dir.list(recursive: false, followLinks: false)) {
        if (e is File) {
          final name = e.path.split(Platform.pathSeparator).last;
          _memFileMap[name] = e;
        }
      }
    } catch (_) {}
  }

  static Future<Directory> imageCacheDir() async {
    if (_cachedImgDir != null) return _cachedImgDir!;
    final dir = await getTemporaryDirectory();
    final d = Directory('${dir.path}/img_cache');
    if (!await d.exists()) await d.create(recursive: true);
    _cachedImgDir = d;
    return d;
  }

  static String _cacheKey(String url) {
    int h1 = 5381;
    int h2 = 2166136261;
    for (int i = 0; i < url.length; i++) {
      final c = url.codeUnitAt(i);
      h1 = ((h1 << 5) + h1 + c) & 0x7fffffff;
      h2 = ((h2 ^ c) * 16777619) & 0x7fffffff;
    }
    return 'img_${h1.toRadixString(16)}_${h2.toRadixString(16)}.bin';
  }

  static File? getMemoryCachedSync(String url) {
    if (url.isEmpty) return null;
    return _memFileMap[_cacheKey(url)];
  }

  static Future<File?> getOrFetchImage(String url) async {
    if (url.isEmpty || (!url.startsWith('http://') && !url.startsWith('https://'))) {
      return null;
    }
    final key = _cacheKey(url);
    final memHit = _memFileMap[key];
    if (memHit != null) return memHit;

    final existing = _inflightImages[key];
    if (existing != null) return existing;

    final future = _fetchAndStore(url, key);
    _inflightImages[key] = future;
    try {
      return await future;
    } finally {
      _inflightImages.remove(key);
    }
  }

  static Future<File?> _fetchAndStore(String url, String key) async {
    try {
      final dir = await imageCacheDir();
      final file = File('${dir.path}/$key');
      if (await file.exists() && await file.length() > 0) {
        _memFileMap[key] = file;
        return file;
      }
      final res = await _sharedClient.get(Uri.parse(url)).timeout(const Duration(seconds: 10));
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        await file.writeAsBytes(res.bodyBytes, flush: false);
        _memFileMap[key] = file;
        return file;
      }
    } catch (_) {}
    return null;
  }

  static Future<void> preloadImageUrls(List<String> urls) async {
    final queue = urls
        .where((u) => u.startsWith('http') && !_memFileMap.containsKey(_cacheKey(u)))
        .toSet()
        .toList();
    if (queue.isEmpty) return;

    int cursor = 0;
    const int workers = 4;
    Future<void> runWorker() async {
      while (cursor < queue.length) {
        final u = queue[cursor++];
        await getOrFetchImage(u);
      }
    }

    await Future.wait(List.generate(min(workers, queue.length), (_) => runWorker()));
  }

  static Future<int> getCacheBytes() async {
    final dir = await getTemporaryDirectory();
    int total = 0;
    try {
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File) total += await e.length();
      }
    } catch (_) {}
    return total;
  }

  static Future<void> enforceLimit(int limitMb) async {
    final dir = await getTemporaryDirectory();
    final limitBytes = limitMb * 1024 * 1024;
    final files = <File>[];
    int total = 0;
    try {
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File &&
            !e.path.endsWith('catalog_cache.json') &&
            !e.path.endsWith('resolved_cache_v2.json')) {
          files.add(e);
          total += await e.length();
        }
      }
      if (total <= limitBytes) return;
      files.sort((a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()));
      for (final f in files) {
        if (total <= (limitBytes * 0.85)) break;
        try {
          final len = await f.length();
          await f.delete();
          final key = f.path.split(Platform.pathSeparator).last;
          _memFileMap.remove(key);
          total -= len;
        } catch (_) {}
      }
    } catch (_) {}
  }

  static Future<void> clearAllCache() async {
    _memFileMap.clear();
    ResolvePreloadCache.instance.clearMemory();
    unawaited(NativeMediaPreloader.clearDiskCache());
    final dir = await getTemporaryDirectory();
    try {
      await for (final e in dir.list(recursive: false)) {
        if (!e.path.endsWith('catalog_cache.json') && !e.path.endsWith('cinevault_media3_cache')) {
          try {
            await e.delete(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }
}

class NativeMediaPreloader {
  static const MethodChannel _ch = MethodChannel('cinevault/media3_probe');
  static String _lastPreloadedKey = '';
  static int _lastPreloadMs = 0;

  static Future<void> preloadStream({
    required String url,
    required Map<String, String> headers,
    required String cacheKey,
    int fileSize = 0,
    int headBytes = 6 * 1024 * 1024,
    bool sniSplit = false,
  }) async {
    if (!Platform.isAndroid || url.isEmpty || url.startsWith('/')) return;
    final key = cacheKey.isNotEmpty ? cacheKey : url;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (key == _lastPreloadedKey && (now - _lastPreloadMs) < 120000) {
      return;
    }
    _lastPreloadedKey = key;
    _lastPreloadMs = now;
    try {
      await _ch.invokeMethod<void>('preload', {
        'url': url,
        'headers': headers,
        'cacheKey': key,
        'headBytes': headBytes,
        'fileSize': fileSize,
        'sniSplit': sniSplit,
      });
    } catch (_) {}
  }

  static Future<void> cancelPreload() async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>('cancelPreload');
    } catch (_) {}
  }

  static Future<void> clearDiskCache() async {
    _lastPreloadedKey = '';
    _lastPreloadMs = 0;
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>('clearCache');
    } catch (_) {}
  }
}

class ResolvePreloadCache {
  static final ResolvePreloadCache instance = ResolvePreloadCache._();
  ResolvePreloadCache._();

  static const int _buzzWarmTtlMs = 25 * 60 * 1000; // 25 mins per-user Buzz CDN link cache
  final Map<String, ResolvedEntry> _entries = {};
  final Map<String, Future<ResolvedEntry?>> _inflight = {};
  final Map<String, StreamTarget> _warmTargets = {};
  final Map<String, int> _warmTargetSavedMs = {};
  final Map<String, Future<StreamTarget>> _warmInflight = {};
  final Map<String, int> _edgeWarmedMs = {};
  bool _loadedDisk = false;

  String makeKey(String folderId, String password, List<String> tfIds) {
    return '$folderId|$password|${tfIds.join(",")}';
  }

  Future<void> loadFromDisk() async {
    if (_loadedDisk) return;
    _loadedDisk = true;
    try {
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}/resolved_cache_v2.json');
      if (!await f.exists()) return;
      final map = toMapSafe(jsonDecode(await f.readAsString()));
      map.forEach((k, v) {
        final vm = toMapSafe(v);
        final files = toMapListSafe(vm['files']);
        if (files.isNotEmpty) {
          _entries[k] = ResolvedEntry(
            token: toStrSafe(vm['token']),
            rawFiles: files,
            savedAtMs: toIntSafe(vm['ts'], 0),
            mirrorKey: toStrSafe(vm['m_key']),
            hasMoreMirrors: vm['has_more'] == true,
          );
        }
      });
    } catch (_) {}
  }

  Future<void> _saveToDisk() async {
    try {
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}/resolved_cache_v2.json');
      final out = <String, dynamic>{};
      final keys = _entries.keys.toList();
      final keep = keys.length > 60 ? keys.sublist(keys.length - 60) : keys;
      for (final k in keep) {
        out[k] = _entries[k]!.toJson();
      }
      await f.writeAsString(jsonEncode(out));
    } catch (_) {}
  }

  void clearMemory() {
    _entries.clear();
    _warmTargets.clear();
    _warmTargetSavedMs.clear();
    _warmInflight.clear();
    _edgeWarmedMs.clear();
  }

  void invalidateWarmTarget(String directUrl) {
    final old = _warmTargets.remove(directUrl);
    _warmTargetSavedMs.remove(directUrl);
    if (old != null && old.url.isNotEmpty) {
      _edgeWarmedMs.remove(old.url);
    }
  }

  void _warmCdnEdge(StreamTarget target) {
    if (target.url.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _edgeWarmedMs[target.url] ?? 0;
    if (now - last < 10 * 60 * 1000) return;
    _edgeWarmedMs[target.url] = now;
    unawaited(() async {
      HttpClient? client;
      try {
        client = DohResolver.createHttpClient(
          timeout: const Duration(seconds: 6),
          autoUncompress: false,
          sniSplit: target.sniSplit,
        );
        final req = await client.getUrl(Uri.parse(target.url));
        target.headers.forEach((k, v) => req.headers.set(k, v));
        req.headers.set('Range', 'bytes=0-131071');
        final res = await req.close().timeout(const Duration(seconds: 6));
        int got = 0;
        await for (final chunk in res.timeout(const Duration(seconds: 5))) {
          got += chunk.length;
          if (got >= 65536) break;
        }
      } catch (_) {
      } finally {
        client?.close(force: true);
      }
    }());
  }

  Future<void> pruneForCatalog(List<Map<String, dynamic>> catalog) async {
    final validFolderIds = <String>{};
    for (final item in catalog) {
      final sUrl = toStrSafe(item['streamUrl']);
      if (sUrl.isNotEmpty) validFolderIds.add(sUrl);
      for (final s in toMapListSafe(item['seasons'])) {
        final fid = toStrSafe(s['folderId']);
        if (fid.isNotEmpty) validFolderIds.add(fid);
      }
    }
    final before = _entries.length;
    _entries.removeWhere((k, _) {
      final folderPart = k.split('|').first;
      return folderPart.isNotEmpty && !validFolderIds.contains(folderPart);
    });
    if (_entries.length != before) {
      await _saveToDisk();
    }
  }

  ResolvedEntry? getCached(String key) => _entries[key];

  bool _hasFreshWarmTarget(String directUrl) {
    final cached = _warmTargets[directUrl];
    if (cached == null || cached.url.isEmpty) return false;
    final savedMs = _warmTargetSavedMs[directUrl] ?? 0;
    return (DateTime.now().millisecondsSinceEpoch - savedMs) < _buzzWarmTtlMs;
  }

  Future<StreamTarget> warmOrPickTarget(
    String directUrl,
    String token,
    List<String> relays, {
    bool forceFresh = false,
  }) async {
    if (directUrl.isEmpty) {
      return StreamTarget('', const <String, String>{}, 'EMPTY');
    }
    if (forceFresh) {
      invalidateWarmTarget(directUrl);
    } else if (_hasFreshWarmTarget(directUrl)) {
      return _warmTargets[directUrl]!;
    }

    final inflight = _warmInflight[directUrl];
    if (inflight != null) {
      return inflight;
    }

    final fut = () async {
      final target = await HybridEngine.pickBestSource(directUrl, token, relays);
      if (target.url.isNotEmpty) {
        _warmTargets[directUrl] = target;
        _warmTargetSavedMs[directUrl] = DateTime.now().millisecondsSinceEpoch;
        _warmCdnEdge(target);
      }
      return target;
    }();

    _warmInflight[directUrl] = fut;
    try {
      return await fut;
    } finally {
      if (identical(_warmInflight[directUrl], fut)) {
        _warmInflight.remove(directUrl);
      }
    }
  }

  Future<void> prefetchVariantsForEpisode(
    EpisodeGroup ep,
    String token,
    List<String> relays, {
    int maxVariants = 6,
  }) async {
    if (ep.variants.isEmpty) return;
    final defIdx = ep.defaultVariantIndex.clamp(0, ep.variants.length - 1).toInt();
    final ordered = <QualityVariant>[
      ep.variants[defIdx],
      ...ep.variants.where((v) => !identical(v, ep.variants[defIdx])),
    ];
    final pending = ordered
        .take(maxVariants)
        .where((v) => v.directUrl.isNotEmpty && !_hasFreshWarmTarget(v.directUrl))
        .toList();
    if (pending.isEmpty) return;

    // If Cloudflare cookie is not warmed yet and any variant is Buzzheavier, warm the first one
    // to acquire cf_clearance ONCE, then resolve ALL remaining qualities (4K/1080p/720p/480p) in parallel!
    int startIdx = 0;
    if (!BuzzWebViewResolver.instance.hasFreshCookie &&
        pending.any((v) => HybridEngine.isBuzzheavierUrl(v.directUrl))) {
      await warmOrPickTarget(pending.first.directUrl, token, relays);
      startIdx = 1;
    }
    if (startIdx < pending.length) {
      if (Platform.isWindows) {
        for (final v in pending.sublist(startIdx).take(2)) {
          await warmOrPickTarget(v.directUrl, token, relays);
        }
      } else {
        await Future.wait(
          pending.sublist(startIdx).map((v) => warmOrPickTarget(v.directUrl, token, relays)),
        );
      }
    }
  }

  Future<ResolvedEntry?> resolveAndCache({
    required String folderId,
    required String password,
    required List<String> tfIds,
    required List<String> tfNames,
    bool forceRefresh = false,
  }) async {
    if (folderId.isEmpty) return null;
    final key = makeKey(folderId, password, tfIds);
    final existing = _entries[key];
    if (!forceRefresh && existing != null && existing.isFresh) {
      return existing;
    }
    final running = _inflight[key];
    if (running != null) return running;

    final fut = _doResolve(key, folderId, password, tfIds, tfNames);
    _inflight[key] = fut;
    try {
      return await fut;
    } finally {
      _inflight.remove(key);
    }
  }

  Future<ResolvedEntry?> _doResolve(
    String key,
    String folderId,
    String password,
    List<String> tfIds,
    List<String> tfNames,
  ) async {
    try {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final res = await http
          .post(
            Uri.parse('$WORKER_URL/resolve?_t=$ts'),
            headers: const {
              'Content-Type': 'application/json',
              'Cache-Control': 'no-cache, no-store',
              'Pragma': 'no-cache',
            },
            body: jsonEncode({
              'id': folderId,
              'password': password,
              'purpose': 'play',
              'recursive': true,
              'targetFileIds': tfIds,
              'targetFileNames': tfNames,
            }),
          )
          .timeout(const Duration(seconds: 12));
      if (res.statusCode != 200) return _entries[key];
      final data = toMapSafe(jsonDecode(res.body));
      if (data['ok'] != true) return _entries[key];
      final rootProvider = toStrSafe(data['provider']);
      final rawFiles = toMapListSafe(data['files']).map((f) {
        if (rootProvider.isNotEmpty && toStrSafe(f['provider']).isEmpty) {
          return <String, dynamic>{...f, 'provider': rootProvider};
        }
        return f;
      }).toList();
      final entry = ResolvedEntry(
        token: toStrSafe(data['token']),
        rawFiles: rawFiles,
        savedAtMs: DateTime.now().millisecondsSinceEpoch,
        mirrorKey: toStrSafe(data['mirrorKey']),
        hasMoreMirrors: data['hasMoreMirrors'] == true,
      );
      _entries[key] = entry;
      _saveToDisk();
      return entry;
    } catch (_) {
      return _entries[key];
    }
  }

  // Silent Round-Robin & Auto-Failover Resolver (Used by Player AND Download Vault)
  Future<SilentFailoverResult> resolveSilentRoundRobin({
    required String folderId,
    required String password,
    required List<String> tfIds,
    required List<String> tfNames,
    required List<String> excludeAccounts,
    String purpose = 'play',
    bool saveToCache = true,
  }) async {
    if (folderId.isEmpty) {
      return const SilentFailoverResult(noMoreMirrors: true);
    }
    try {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final res = await http
          .post(
            Uri.parse('$WORKER_URL/resolve?_t=$ts'),
            headers: const {
              'Content-Type': 'application/json',
              'Cache-Control': 'no-cache, no-store',
              'Pragma': 'no-cache',
            },
            body: jsonEncode({
              'id': folderId,
              'password': password,
              'purpose': purpose,
              'recursive': true,
              'targetFileIds': tfIds,
              'targetFileNames': tfNames,
              'excludeAccounts': excludeAccounts,
            }),
          )
          .timeout(const Duration(seconds: 12));

      final data = toMapSafe(jsonDecode(res.body));
      if (data['noMoreMirrors'] == true) {
        return const SilentFailoverResult(noMoreMirrors: true);
      }
      if (res.statusCode != 200 || data['ok'] != true) {
        return const SilentFailoverResult();
      }

      final rootProvider = toStrSafe(data['provider']);
      final rawFiles = toMapListSafe(data['files']).map((f) {
        if (rootProvider.isNotEmpty && toStrSafe(f['provider']).isEmpty) {
          return <String, dynamic>{...f, 'provider': rootProvider};
        }
        return f;
      }).toList();
      if (rawFiles.isEmpty) return const SilentFailoverResult();

      final entry = ResolvedEntry(
        token: toStrSafe(data['token']),
        rawFiles: rawFiles,
        savedAtMs: DateTime.now().millisecondsSinceEpoch,
        mirrorKey: toStrSafe(data['mirrorKey']),
        hasMoreMirrors: data['hasMoreMirrors'] == true,
      );
      if (saveToCache) {
        final key = makeKey(folderId, password, tfIds);
        _entries[key] = entry;
        _saveToDisk();
      }
      return SilentFailoverResult(entry: entry);
    } catch (_) {
      return const SilentFailoverResult();
    }
  }

  Future<void> preloadCatalogItems(List<Map<String, dynamic>> catalog, List<String> relays) async {
    await loadFromDisk();

    // Scale-safe preload (1,000+ users): pre-resolve ONLY the #1 Continue Watching title on Home!
    // Other titles resolve & 6MB-preload instantaneously the moment the user taps their Detail screen.
    final cwList = await ContinueWatchingStore.loadAll();
    if (cwList.isEmpty) return;

    Map<String, dynamic>? topItem;
    final topCid = toStrSafe(cwList.first['id']);
    if (topCid.isNotEmpty) {
      for (final item in catalog) {
        if (toStrSafe(item['id']) == topCid) {
          topItem = item;
          break;
        }
      }
    }
    if (topItem == null) return;

    final seasons = toMapListSafe(topItem['seasons']);
    final savedSeasonIdx = toIntSafe(cwList.first['server_season_idx'], 0);
    final useSeason = seasons.isNotEmpty && savedSeasonIdx >= 0 && savedSeasonIdx < seasons.length;
    final folderId = useSeason
        ? toStrSafe(seasons[savedSeasonIdx]['folderId'])
        : toStrSafe(topItem['streamUrl']);
    if (folderId.isEmpty) return;
    final password = useSeason
        ? toStrSafe(seasons[savedSeasonIdx]['password'] ?? topItem['password'])
        : toStrSafe(topItem['password']);
    final tfList = toMapListSafe(topItem['targetFiles']);
    final tfIds = useSeason
        ? <String>[]
        : tfList.map((e) => toStrSafe(e['id'])).where((s) => s.isNotEmpty).toList();
    final tfNames = useSeason
        ? <String>[]
        : tfList.map((e) => toStrSafe(e['name'])).where((s) => s.isNotEmpty).toList();

    final resolved = await resolveAndCache(
      folderId: folderId,
      password: password,
      tfIds: tfIds,
      tfNames: tfNames,
    );
    if (resolved == null || resolved.rawFiles.isEmpty) return;

    final groups = MediaGrouper.groupFiles(resolved.rawFiles, toStrSafe(topItem['title']));
    if (groups.isEmpty) return;

    final cw = cwList.first;
    EpisodeGroup targetEp = groups.first;
    final savedEp = toIntSafe(cw['episode'], 0);
    final savedSeason = toIntSafe(cw['season'], 0);
    if (savedEp > 0) {
      final m = groups.where(
        (g) => g.episode == savedEp && (savedSeason == 0 || g.season == savedSeason),
      );
      if (m.isNotEmpty) targetEp = m.first;
    }
    if (targetEp.variants.isEmpty) return;

    int vIdx = targetEp.defaultVariantIndex;
    final savedQ = toStrSafe(cw['quality']);
    if (savedQ.isNotEmpty) {
      final qm = targetEp.variants.indexWhere((v) => v.qualityLabel == savedQ);
      if (qm != -1) vIdx = qm;
    }
    final v = targetEp.variants[vIdx.clamp(0, targetEp.variants.length - 1).toInt()];
    if (v.directUrl.isEmpty) return;
    final warm = await warmOrPickTarget(v.directUrl, resolved.token, relays);
    if (warm.url.isNotEmpty) {
      unawaited(NativeMediaPreloader.preloadStream(
        url: warm.url,
        headers: warm.headers,
        cacheKey: v.directUrl,
        fileSize: v.sizeBytes,
        headBytes: 4 * 1024 * 1024,
        sniSplit: warm.sniSplit,
      ));
    }
  }
}

// ================= STUDIO HUB LOGOS =================

class StudioHubHelper {
  static const Map<String, String> _defaultTransparentLogos = {
    'marvel': 'https://image.tmdb.org/t/p/original/hUzeosd33nzE5MCNsZxCGEKTXaQ.png',
    'mcu': 'https://image.tmdb.org/t/p/original/hUzeosd33nzE5MCNsZxCGEKTXaQ.png',
    'dc': 'https://image.tmdb.org/t/p/original/2Tc1P3Ac8M479naPp1kYT3izLS5.png',
    'disney': 'https://image.tmdb.org/t/p/original/wdrCwmRnLFJhEoH8GSfymY85KHT.png',
    'pixar': 'https://image.tmdb.org/t/p/original/1TjvGVDMYsj6JBxOAkUHpPEwLf7.png',
    'star wars': 'https://image.tmdb.org/t/p/original/o86DbpburjxrqAzEDhXZcyE8pDb.png',
    'lucasfilm': 'https://image.tmdb.org/t/p/original/o86DbpburjxrqAzEDhXZcyE8pDb.png',
    'netflix': 'https://image.tmdb.org/t/p/original/wwemzKWzjKYJFfCeiB57q3r4Bcm.png',
    'warner': 'https://image.tmdb.org/t/p/original/ky0xOc5OrhzkZ1N6KyUxacfQsCk.png',
    'universal': 'https://image.tmdb.org/t/p/original/8lvHyhjr8oUKOOy2dKXoALWKdp0.png',
    'sony': 'https://image.tmdb.org/t/p/original/GagSvqWlyPdkFHMfQ3pNq6ix9P.png',
    'a24': 'https://image.tmdb.org/t/p/original/1UUnder21EXMJ9qrSzSmgpNn7Xk.png',
    'hbo': 'https://image.tmdb.org/t/p/original/tuomPhY2UtuPTqqFnKMVHvSb724.png',
    'apple': 'https://image.tmdb.org/t/p/original/4KAy34EHvRM25Ih8wb82AuGU7zJ.png',
    'paramount': 'https://image.tmdb.org/t/p/original/gz66EfNoYPqHTYI4q9UEN4CbHRc.png',
  };

  static String resolveLogoUrl(Map<String, dynamic> hub) {
    final fromServer = toStrSafe(
      hub['transparent_logo'] ?? hub['logo_url'] ?? hub['logoUrl'] ?? hub['logo'],
    );
    if (fromServer.isNotEmpty) return fromServer;
    final name = toStrSafe(hub['name']).toLowerCase();
    for (final entry in _defaultTransparentLogos.entries) {
      if (name.contains(entry.key)) return entry.value;
    }
    return '';
  }

  static Color accentColor(Map<String, dynamic> hub) {
    final hex = toStrSafe(hub['glow_color'] ?? hub['accent_color'] ?? hub['color']);
    if (hex.startsWith('#') && (hex.length == 7 || hex.length == 9)) {
      final clean = hex.replaceFirst('#', '');
      final val = int.tryParse(clean.length == 6 ? 'FF$clean' : clean, radix: 16);
      if (val != null) return Color(val);
    }
    final name = toStrSafe(hub['name']).toLowerCase();
    if (name.contains('marvel') || name.contains('mcu')) return const Color(0xFFE62429);
    if (name.contains('dc')) return const Color(0xFF0476F2);
    if (name.contains('disney')) return const Color(0xFF113CCF);
    if (name.contains('pixar')) return const Color(0xFF00B4D8);
    if (name.contains('star wars')) return const Color(0xFFFFD166);
    if (name.contains('netflix')) return const Color(0xFFE50914);
    if (name.contains('lcu') || name.contains('lokesh')) return const Color(0xFFF97316);
    return const Color(0xFF6366F1);
  }

  static dynamic _maybeDecodeJson(dynamic v) {
    if (v is String) {
      final t = v.trim();
      if ((t.startsWith('[') && t.endsWith(']')) || (t.startsWith('{') && t.endsWith('}'))) {
        try {
          return jsonDecode(t);
        } catch (_) {}
      }
    }
    return v;
  }

  static List<dynamic> _toFlexibleList(dynamic raw) {
    final decoded = _maybeDecodeJson(raw);
    if (decoded is List) return decoded;
    if (decoded is String && decoded.trim().isNotEmpty) {
      return decoded
          .split(RegExp(r'[,\n|]+'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }
    return const <dynamic>[];
  }

  static Map<String, dynamic>? _matchCatalogItem(
    dynamic token,
    List<Map<String, dynamic>> catalog,
  ) {
    if (token is Map) {
      final m = Map<String, dynamic>.from(token);
      final id = toStrSafe(m['id']).trim().toLowerCase();
      if (id.isNotEmpty) {
        for (final c in catalog) {
          if (toStrSafe(c['id']).trim().toLowerCase() == id) return c;
        }
      }
      final t = toStrSafe(m['title'] ?? m['name']).trim().toLowerCase();
      if (t.isNotEmpty) {
        for (final c in catalog) {
          if (toStrSafe(c['title']).trim().toLowerCase() == t) return c;
        }
      }
      if (toStrSafe(m['poster']).isNotEmpty || toStrSafe(m['title']).isNotEmpty) {
        return m;
      }
      return null;
    }

    final rawStr = token?.toString().trim() ?? '';
    if (rawStr.isEmpty) return null;
    final lower = rawStr.toLowerCase();

    for (final c in catalog) {
      if (toStrSafe(c['id']).trim().toLowerCase() == lower) return c;
    }
    for (final c in catalog) {
      final tid = toStrSafe(c['tmdb_id'] ?? c['tmdbId']).trim().toLowerCase();
      if (tid.isNotEmpty && tid == lower) return c;
    }
    for (final c in catalog) {
      if (toStrSafe(c['title']).trim().toLowerCase() == lower) return c;
    }
    if (lower.length >= 3) {
      for (final c in catalog) {
        final ct = toStrSafe(c['title']).trim().toLowerCase();
        if (ct.contains(lower) || (ct.length >= 4 && lower.contains(ct))) {
          return c;
        }
      }
    }
    return null;
  }

  static List<ResolvedHubRow> extractHubRows(
    Map<String, dynamic> hub,
    List<Map<String, dynamic>> catalog,
  ) {
    final result = <ResolvedHubRow>[];
    final hubId = toStrSafe(hub['id']);
    final hubName = toStrSafe(hub['name']);
    final rawRows = _maybeDecodeJson(
      hub['rows'] ?? hub['sections'] ?? hub['collections'] ?? hub['lists'] ?? hub['playlists'],
    );

    if (rawRows is List) {
      for (int idx = 0; idx < rawRows.length; idx++) {
        final r = rawRows[idx];
        if (r is! Map) continue;
        final rm = Map<String, dynamic>.from(r);
        final title = toStrSafe(
          rm['title'] ?? rm['name'] ?? rm['label'] ?? rm['heading'],
          '$hubName Collection',
        ).trim();
        final rawItems = _toFlexibleList(
          rm['item_ids'] ??
              rm['itemIds'] ??
              rm['items'] ??
              rm['movies'] ??
              rm['movie_ids'] ??
              rm['movieIds'] ??
              rm['titles'] ??
              rm['ids'] ??
              rm['list'],
        );
        final resolved = <Map<String, dynamic>>[];
        final seen = <String>{};
        for (final tok in rawItems) {
          final match = _matchCatalogItem(tok, catalog);
          if (match != null) {
            final mid = toStrSafe(match['id'], toStrSafe(match['title']));
            if (seen.add(mid)) resolved.add(match);
          }
        }
        if (resolved.isNotEmpty) {
          result.add(ResolvedHubRow(
            hub: hub,
            hubId: hubId,
            title: title,
            items: resolved,
            rowIndex: idx,
          ));
        }
      }
    }

    if (result.isEmpty) {
      final directTokens = _toFlexibleList(
        hub['item_ids'] ?? hub['itemIds'] ?? hub['items'] ?? hub['movies'] ?? hub['movie_ids'] ?? hub['titles'],
      );
      if (directTokens.isNotEmpty) {
        final resolved = <Map<String, dynamic>>[];
        final seen = <String>{};
        for (final tok in directTokens) {
          final match = _matchCatalogItem(tok, catalog);
          if (match != null) {
            final mid = toStrSafe(match['id'], toStrSafe(match['title']));
            if (seen.add(mid)) resolved.add(match);
          }
        }
        if (resolved.isNotEmpty) {
          result.add(ResolvedHubRow(
            hub: hub,
            hubId: hubId,
            title: toStrSafe(hub['row_title'] ?? hub['subtitle'], '$hubName Collection'),
            items: resolved,
            rowIndex: 0,
          ));
        }
      }
    }

    return result;
  }

  static List<Map<String, dynamic>> extractHubAllItems(
    Map<String, dynamic> hub,
    List<Map<String, dynamic>> catalog,
  ) {
    final hubId = toStrSafe(hub['id']).trim().toLowerCase();
    final hubName = toStrSafe(hub['name']).trim().toLowerCase();
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};

    final rows = extractHubRows(hub, catalog);
    for (final r in rows) {
      for (final it in r.items) {
        final id = toStrSafe(it['id'], toStrSafe(it['title']));
        if (seen.add(id)) out.add(it);
      }
    }

    for (final c in catalog) {
      final id = toStrSafe(c['id'], toStrSafe(c['title']));
      if (seen.contains(id)) continue;
      final hIds = _toFlexibleList(c['hub_ids'] ?? c['hubs'] ?? c['hub'] ?? c['studio'] ?? c['universe'])
          .map((e) => e.toString().trim().toLowerCase())
          .toList();
      final matched = (hubId.isNotEmpty && hIds.contains(hubId)) ||
          (hubName.isNotEmpty && hIds.contains(hubName));
      if (matched && seen.add(id)) {
        out.add(c);
      }
    }
    return out;
  }
}

class ResolvedHubRow {
  final Map<String, dynamic> hub;
  final String hubId;
  final String title;
  final List<Map<String, dynamic>> items;
  final int rowIndex;

  const ResolvedHubRow({
    required this.hub,
    required this.hubId,
    required this.title,
    required this.items,
    required this.rowIndex,
  });
}

// ================= ZERO-LAG 120Hz+ LIQUID GLASS PRIMITIVES =================

class FastLiquidGlass extends StatelessWidget {
  final Widget child;
  final double borderRadius;
  final Color? tintColor;
  final double tintAlpha;
  final EdgeInsetsGeometry? padding;
  final Color? borderColor;

  const FastLiquidGlass({
    super.key,
    required this.child,
    this.borderRadius = 18,
    this.tintColor,
    this.tintAlpha = 0.14,
    this.padding,
    this.borderColor,
  });

  @override
  Widget build(BuildContext context) {
    final base = tintColor ?? const Color(0xFF1B2438);
    final topA = ((tintAlpha + 0.14) * 255).round().clamp(0, 255).toInt();
    final midA = ((tintAlpha + 0.06) * 255).round().clamp(0, 255).toInt();
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(borderRadius),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            base.withAlpha(topA),
            base.withAlpha(midA),
            const Color(0xCC0A0E18),
          ],
        ),
        border: Border.all(
          color: borderColor ?? Colors.white.withAlpha(46),
          width: 0.9,
        ),
      ),
      child: child,
    );
  }
}

class FrostedGlassOverlay extends StatelessWidget {
  final Widget child;
  final double borderRadius;
  final double blur;
  final Color? tintColor;
  final double tintAlpha;
  final EdgeInsetsGeometry? padding;
  final Color? borderColor;

  const FrostedGlassOverlay({
    super.key,
    required this.child,
    this.borderRadius = 24,
    this.blur = 14,
    this.tintColor,
    this.tintAlpha = 0.18,
    this.padding,
    this.borderColor,
  });

  @override
  Widget build(BuildContext context) {
    final base = tintColor ?? const Color(0xFF171E30);
    final alphaInt = (tintAlpha * 255).round().clamp(0, 255).toInt();
    final topAlpha = ((tintAlpha + 0.10) * 255).round().clamp(0, 255).toInt();
    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(borderRadius),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(borderRadius),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  base.withAlpha(topAlpha),
                  base.withAlpha(alphaInt),
                  Colors.black.withAlpha(115),
                ],
              ),
              border: Border.all(
                color: borderColor ?? Colors.white.withAlpha(55),
                width: 1.0,
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

class LiquidTap extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  const LiquidTap({super.key, required this.child, this.onTap, this.onLongPress});
  @override
  State<LiquidTap> createState() => _LiquidTapState();
}

class _LiquidTapState extends State<LiquidTap> {
  bool _down = false;
  bool _focused = false;

  void _activate() {
    if (widget.onTap != null) {
      if (!DeviceEnv.isDesktop) HapticFeedback.lightImpact();
      widget.onTap!();
    }
  }

  @override
  Widget build(BuildContext context) {
    final core = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _down = true),
      onTapUp: (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      onTap: _activate,
      onLongPress: widget.onLongPress,
      child: AnimatedScale(
        scale: _down ? 0.94 : (_focused ? 1.04 : 1.0),
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
        child: _focused
            ? DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: Colors.white, width: 2.2),
                ),
                child: widget.child,
              )
            : widget.child,
      ),
    );

    if (widget.onTap == null) {
      return core;
    }

    final focusable = Focus(
      onFocusChange: (hasFocus) {
        if (mounted) setState(() => _focused = hasFocus);
        if (hasFocus) {
          Scrollable.ensureVisible(
            context,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          );
        }
      },
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent) {
          final k = event.logicalKey;
          if (k == LogicalKeyboardKey.select ||
              k == LogicalKeyboardKey.enter ||
              k == LogicalKeyboardKey.numpadEnter ||
              k == LogicalKeyboardKey.gameButtonA) {
            _activate();
            return KeyEventResult.handled;
          }
        }
        return KeyEventResult.ignored;
      },
      child: core,
    );

    if (!DeviceEnv.isDesktop) {
      return focusable;
    }

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: focusable,
    );
  }
}

/// Android TV D-Pad friendly TextField:
/// Prevents single-line TextField from swallowing D-Pad UP/DOWN as cursor left/right movement!
class TvTextField extends StatefulWidget {
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final InputDecoration? decoration;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final int? maxLength;
  final bool autofocus;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;

  const TvTextField({
    super.key,
    this.controller,
    this.focusNode,
    this.decoration,
    this.keyboardType,
    this.textInputAction,
    this.maxLength,
    this.autofocus = false,
    this.onChanged,
    this.onSubmitted,
    this.onMoveUp,
    this.onMoveDown,
  });

  @override
  State<TvTextField> createState() => _TvTextFieldState();
}

class _TvTextFieldState extends State<TvTextField> {
  FocusNode? _ownedNode;
  bool _focused = false;

  FocusNode get _effectiveNode => widget.focusNode ?? (_ownedNode ??= FocusNode());

  @override
  void initState() {
    super.initState();
    _effectiveNode.onKeyEvent = _handleKey;
    _effectiveNode.addListener(_onFocusChange);
  }

  @override
  void didUpdateWidget(covariant TvTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      (oldWidget.focusNode ?? _ownedNode)?.removeListener(_onFocusChange);
      _effectiveNode.onKeyEvent = _handleKey;
      _effectiveNode.addListener(_onFocusChange);
    }
  }

  void _onFocusChange() {
    if (!mounted) return;
    final hasFocus = _effectiveNode.hasFocus;
    if (hasFocus != _focused) {
      setState(() => _focused = hasFocus);
    }
    if (hasFocus) {
      Scrollable.ensureVisible(
        context,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    }
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.arrowDown) {
      if (widget.onMoveDown != null) {
        widget.onMoveDown!();
      } else {
        final scope = FocusScope.of(context);
        if (!scope.focusInDirection(TraversalDirection.down)) {
          scope.nextFocus();
        }
      }
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp) {
      if (widget.onMoveUp != null) {
        widget.onMoveUp!();
      } else {
        final scope = FocusScope.of(context);
        if (!scope.focusInDirection(TraversalDirection.up)) {
          scope.previousFocus();
        }
      }
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowLeft && DeviceEnv.isTv) {
      final ctrl = widget.controller;
      final atStart = ctrl == null || ctrl.text.isEmpty || ctrl.selection.baseOffset <= 0;
      if (atStart) {
        if (FocusScope.of(context).focusInDirection(TraversalDirection.left)) {
          return KeyEventResult.handled;
        }
      }
    }
    if (k == LogicalKeyboardKey.escape || k == LogicalKeyboardKey.goBack) {
      if (node.hasFocus) {
        node.unfocus();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    (widget.focusNode ?? _ownedNode)?.removeListener(_onFocusChange);
    if (widget.focusNode != null && widget.focusNode!.onKeyEvent == _handleKey) {
      widget.focusNode!.onKeyEvent = null;
    }
    _ownedNode?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tf = TextField(
      controller: widget.controller,
      focusNode: _effectiveNode,
      autofocus: widget.autofocus,
      keyboardType: widget.keyboardType,
      textInputAction: widget.textInputAction,
      maxLength: widget.maxLength,
      maxLines: 1,
      onChanged: widget.onChanged,
      onSubmitted: widget.onSubmitted,
      decoration: widget.decoration,
    );

    if (!_focused || (!DeviceEnv.isTv && !DeviceEnv.isDesktop)) {
      return tf;
    }

    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white, width: 2.0),
      ),
      child: tf,
    );
  }
}

class CineImage extends StatefulWidget {
  final String url;
  final double? width;
  final double? height;
  final int? decodeWidth;
  final BoxFit fit;
  final Alignment alignment;
  final Widget? fallback;

  const CineImage({
    super.key,
    required this.url,
    this.width,
    this.height,
    this.decodeWidth,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
    this.fallback,
  });

  @override
  State<CineImage> createState() => _CineImageState();
}

class _CineImageState extends State<CineImage> {
  File? _file;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _file = DiskCacheHelper.getMemoryCachedSync(widget.url);
    if (_file == null) _load();
  }

  @override
  void didUpdateWidget(covariant CineImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _failed = false;
      _file = DiskCacheHelper.getMemoryCachedSync(widget.url);
      if (_file == null) _load();
    }
  }

  Future<void> _load() async {
    if (widget.url.isEmpty) {
      if (mounted) setState(() => _failed = true);
      return;
    }
    final f = await DiskCacheHelper.getOrFetchImage(widget.url);
    if (!mounted) return;
    if (f != null) {
      setState(() => _file = f);
    } else {
      setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_file != null) {
      int? cw = widget.decodeWidth;
      if (cw == null && widget.width != null && widget.width!.isFinite && widget.width! > 0) {
        final dpr = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 2.5).toDouble();
        cw = (widget.width! * dpr).round().clamp(120, 1080).toInt();
      }
      return Image.file(
        _file!,
        width: widget.width,
        height: widget.height,
        cacheWidth: cw,
        fit: widget.fit,
        alignment: widget.alignment,
        gaplessPlayback: true,
        filterQuality: FilterQuality.low,
        errorBuilder: (_, __, ___) => _buildFallback(),
      );
    }
    if (_failed) return _buildFallback();
    return Container(
      width: widget.width,
      height: widget.height,
      color: const Color(0xFF121622),
    );
  }

  Widget _buildFallback() {
    return widget.fallback ??
        Container(
          width: widget.width,
          height: widget.height,
          color: const Color(0xFF121622),
        );
  }
}

// ================= APP ENTRY =================

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSize = 500;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 250 * 1024 * 1024;

  MediaKit.ensureInitialized();
  await DeviceEnv.detect();
  try {
    if (Platform.isAndroid) {
      await FlutterDisplayMode.setHighRefreshRate();
    }
  } catch (_) {}
  if (Platform.isAndroid || Platform.isIOS) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
    ));
    if (DeviceEnv.isTv) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
  }
  runApp(const CineVaultApp());
}

class CineVaultApp extends StatelessWidget {
  const CineVaultApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'CineVault',
      debugShowCheckedModeBanner: false,
      shortcuts: <ShortcutActivator, Intent>{
        ...WidgetsApp.defaultShortcuts,
        const SingleActivator(LogicalKeyboardKey.select): const ActivateIntent(),
        const SingleActivator(LogicalKeyboardKey.enter): const ActivateIntent(),
        const SingleActivator(LogicalKeyboardKey.numpadEnter): const ActivateIntent(),
        const SingleActivator(LogicalKeyboardKey.gameButtonA): const ActivateIntent(),
      },
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF06080D),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFE50914),
          secondary: Color(0xFF38BDF8),
          surface: Color(0xFF10141F),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ButtonStyle(
            side: WidgetStateProperty.resolveWith<BorderSide?>((states) {
              if (states.contains(WidgetState.focused)) {
                return const BorderSide(color: Colors.white, width: 2.5);
              }
              return null;
            }),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: ButtonStyle(
            side: WidgetStateProperty.resolveWith<BorderSide?>((states) {
              if (states.contains(WidgetState.focused)) {
                return const BorderSide(color: Colors.white, width: 2.2);
              }
              return null;
            }),
          ),
        ),
        textButtonTheme: TextButtonThemeData(
          style: ButtonStyle(
            side: WidgetStateProperty.resolveWith<BorderSide?>((states) {
              if (states.contains(WidgetState.focused)) {
                return const BorderSide(color: Colors.white, width: 2.0);
              }
              return null;
            }),
          ),
        ),
        splashFactory: InkSparkle.splashFactory,
      ),
      builder: (context, child) => BuzzWebViewHost(child: child ?? const SizedBox.shrink()),
      home: const RootGate(),
    );
  }
}

// ================= IN-APP MULTI-DoH + TLS SNI-SPLIT + LOCALHOST DIRECT BRIDGE =================
// Bypasses Jio/Airtel DNS + SNI/DPI blocks on Windows Laptop, Android TV & Phone WITHOUT changing OS DNS!

class DohResolvedUrl {
  final String finalUrl;
  final bool reachable;
  final bool usedSniSplit;
  const DohResolvedUrl(this.finalUrl, this.reachable, {this.usedSniSplit = false});
}

class _SniSplitTunnel {
  // Opens a 100% standard loopback TCP socket that splits ONLY the first TLS ClientHello (0x16)
  // into 3 TCP segments with TCP_NODELAY before forwarding to (target, port).
  static Future<ConnectionTask<Socket>> startConnect(Object target, int port) async {
    final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final localPort = srv.port;
    bool cancelled = false;
    Socket? acceptedLocal;
    Socket? remoteSock;

    final acceptTimer = Timer(const Duration(seconds: 12), () {
      try {
        srv.close();
      } catch (_) {}
    });

    unawaited(() async {
      try {
        final local = await srv.first;
        acceptTimer.cancel();
        try {
          await srv.close();
        } catch (_) {}
        if (cancelled) {
          local.destroy();
          return;
        }
        acceptedLocal = local;
        try {
          local.setOption(SocketOption.tcpNoDelay, true);
        } catch (_) {}

        final remote = await Socket.connect(
          target,
          port,
          timeout: const Duration(seconds: 10),
        );
        if (cancelled) {
          remote.destroy();
          local.destroy();
          return;
        }
        remoteSock = remote;
        try {
          remote.setOption(SocketOption.tcpNoDelay, true);
        } catch (_) {}

        bool firstPacket = true;
        late final StreamSubscription<Uint8List> upSub;
        upSub = local.listen(
          (Uint8List data) {
            if (firstPacket && data.length > 20 && data[0] == 0x16) {
              firstPacket = false;
              upSub.pause();
              unawaited(() async {
                try {
                  remote.add(data.sublist(0, 2));
                  await remote.flush();
                  await Future<void>.delayed(const Duration(milliseconds: 3));
                  final cut2 = min(20, data.length);
                  remote.add(data.sublist(2, cut2));
                  await remote.flush();
                  await Future<void>.delayed(const Duration(milliseconds: 3));
                  if (cut2 < data.length) {
                    remote.add(data.sublist(cut2));
                    await remote.flush();
                  }
                } catch (_) {
                  remote.destroy();
                  local.destroy();
                } finally {
                  try {
                    upSub.resume();
                  } catch (_) {}
                }
              }());
            } else {
              firstPacket = false;
              try {
                remote.add(data);
              } catch (_) {
                remote.destroy();
                local.destroy();
              }
            }
          },
          onDone: () {
            try {
              remote.close();
            } catch (_) {}
          },
          onError: (_) {
            remote.destroy();
            local.destroy();
          },
          cancelOnError: true,
        );

        remote.listen(
          (Uint8List data) {
            try {
              local.add(data);
            } catch (_) {
              remote.destroy();
              local.destroy();
            }
          },
          onDone: () {
            try {
              local.close();
            } catch (_) {}
            unawaited(upSub.cancel());
          },
          onError: (_) {
            local.destroy();
            remote.destroy();
            unawaited(upSub.cancel());
          },
          cancelOnError: true,
        );
      } catch (_) {
        acceptTimer.cancel();
        try {
          await srv.close();
        } catch (_) {}
        acceptedLocal?.destroy();
        remoteSock?.destroy();
      }
    }());

    final clientTask = await Socket.startConnect(InternetAddress.loopbackIPv4, localPort);
    return ConnectionTask.fromSocket<Socket>(clientTask.socket, () {
      cancelled = true;
      acceptTimer.cancel();
      clientTask.cancel();
      try {
        srv.close();
      } catch (_) {}
      acceptedLocal?.destroy();
      remoteSock?.destroy();
    });
  }
}

class DohResolver {
  static final Map<String, String> _ipCache = {};
  static final Map<String, int> _ipSavedMs = {};
  static final Map<String, Future<String?>> _inflight = {};
  static const int _ttlMs = 15 * 60 * 1000;

  static bool _isIpLiteral(String host) {
    return InternetAddress.tryParse(host) != null;
  }

  static bool _isBogusSinkholeIp(String ip) {
    final s = ip.trim();
    return s.isEmpty ||
        s == '0.0.0.0' ||
        s == '::' ||
        s == '::1' ||
        s.startsWith('127.') ||
        s == '49.44.79.236' ||
        s.startsWith('49.44.147.');
  }

  static Future<String?> resolveHost(String host) async {
    final clean = host.trim().toLowerCase();
    if (clean.isEmpty || clean == 'localhost' || clean == '127.0.0.1' || _isIpLiteral(clean)) {
      return clean;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final cached = _ipCache[clean];
    if (cached != null && (now - (_ipSavedMs[clean] ?? 0)) < _ttlMs) {
      return cached;
    }
    final running = _inflight[clean];
    if (running != null) return running;

    final fut = _queryDohEndpoints(clean);
    _inflight[clean] = fut;
    try {
      final ip = await fut;
      if (ip != null && ip.isNotEmpty) {
        _ipCache[clean] = ip;
        _ipSavedMs[clean] = DateTime.now().millisecondsSinceEpoch;
      }
      return ip;
    } finally {
      _inflight.remove(clean);
    }
  }

  static Future<String?> _querySingleDoh(String ep, {int wantType = 1}) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 3);
    try {
      final req = await client.getUrl(Uri.parse(ep)).timeout(const Duration(seconds: 3));
      req.headers.set('Accept', 'application/dns-json');
      final res = await req.close().timeout(const Duration(seconds: 3));
      if (res.statusCode == 200) {
        final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 3));
        final data = toMapSafe(jsonDecode(body));
        final answers = toMapListSafe(data['Answer']);
        for (final a in answers) {
          if (toIntSafe(a['type'], 0) == wantType) {
            final ip = toStrSafe(a['data']).trim();
            if (!_isBogusSinkholeIp(ip) && InternetAddress.tryParse(ip) != null) {
              return ip;
            }
          }
        }
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
    return null;
  }

  static Future<String?> _raceDohList(List<String> urls, {int wantType = 1}) async {
    if (urls.isEmpty) return null;
    final comp = Completer<String?>();
    int remaining = urls.length;
    for (final ep in urls) {
      _querySingleDoh(ep, wantType: wantType).then((ip) {
        if (!comp.isCompleted && ip != null && ip.isNotEmpty) {
          comp.complete(ip);
          return;
        }
        remaining--;
        if (remaining <= 0 && !comp.isCompleted) {
          comp.complete(null);
        }
      }).catchError((_) {
        remaining--;
        if (remaining <= 0 && !comp.isCompleted) {
          comp.complete(null);
        }
      });
    }
    return comp.future.timeout(const Duration(seconds: 4), onTimeout: () => null);
  }

  static Future<String?> _queryDohEndpoints(String host) async {
    final qHost = Uri.encodeComponent(host);
    // Wave 1: First-non-null-wins parallel race (1.1.1.1 + 8.8.8.8 + cloudflare-dns + Worker /doh -> ~150ms!)
    final hit1 = await _raceDohList([
      'https://1.1.1.1/dns-query?name=$qHost&type=A',
      'https://8.8.8.8/resolve?name=$qHost&type=A',
      'https://cloudflare-dns.com/dns-query?name=$qHost&type=A',
      '$WORKER_URL/doh?name=$qHost&type=A',
    ]);
    if (hit1 != null && hit1.isNotEmpty) return hit1;

    // Wave 2: Secondary IPv4 DoH race
    final hit2 = await _raceDohList([
      'https://1.0.0.1/dns-query?name=$qHost&type=A',
      'https://dns.google/resolve?name=$qHost&type=A',
    ]);
    if (hit2 != null && hit2.isNotEmpty) return hit2;

    // Wave 3: IPv6 AAAA fallback via Worker /doh (for IPv6-only networks)
    final ip6 = await _querySingleDoh('$WORKER_URL/doh?name=$qHost&type=AAAA', wantType: 28);
    if (ip6 != null && ip6.isNotEmpty) return ip6;

    return null;
  }

  static HttpClient createHttpClient({
    Duration timeout = const Duration(seconds: 10),
    bool autoUncompress = true,
    bool sniSplit = false,
  }) {
    final client = HttpClient();
    client.connectionTimeout = timeout;
    client.autoUncompress = autoUncompress;
    client.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) async {
      final host = uri.host;
      final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
      final dohIp = await resolveHost(host);
      final Object target = (dohIp != null && dohIp.isNotEmpty)
          ? (InternetAddress.tryParse(dohIp) ?? host)
          : host;
      final bool useSplit = sniSplit && uri.scheme == 'https' && port == 443 && host != '127.0.0.1';
      final task = useSplit
          ? await _SniSplitTunnel.startConnect(target, port)
          : await Socket.startConnect(target, port);
      if (uri.scheme == 'https') {
        final Future<Socket> secureFut = task.socket.then<Socket>((sock) {
          return SecureSocket.secure(sock, host: host);
        });
        return ConnectionTask.fromSocket<Socket>(secureFut, task.cancel);
      }
      return task;
    };
    return client;
  }

  static Future<DohResolvedUrl> _probeOnce(
    String url,
    Map<String, String> headers, {
    required bool sniSplit,
    required Duration timeout,
  }) async {
    String current = url;
    final client = createHttpClient(timeout: timeout, autoUncompress: false, sniSplit: sniSplit);
    try {
      for (int hop = 0; hop < 6; hop++) {
        final req = await client.getUrl(Uri.parse(current)).timeout(timeout);
        req.followRedirects = false;
        headers.forEach((k, v) => req.headers.set(k, v));
        req.headers.set('Range', 'bytes=0-1023');
        req.headers.set('Accept-Encoding', 'identity');
        final res = await req.close().timeout(timeout);
        final code = res.statusCode;
        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
          final loc = res.headers.value(HttpHeaders.locationHeader) ?? '';
          try {
            await res.drain<void>().timeout(const Duration(milliseconds: 800));
          } catch (_) {}
          if (loc.isEmpty) return DohResolvedUrl(current, false, usedSniSplit: sniSplit);
          current = Uri.parse(current).resolve(loc.trim()).toString();
          continue;
        }
        try {
          await res.drain<void>().timeout(const Duration(milliseconds: 900));
        } catch (_) {}
        if (code == 200 || code == 206 || code == 416) {
          return DohResolvedUrl(current, true, usedSniSplit: sniSplit);
        }
        return DohResolvedUrl(current, false, usedSniSplit: sniSplit);
      }
      return DohResolvedUrl(current, false, usedSniSplit: sniSplit);
    } catch (_) {
      return DohResolvedUrl(current, false, usedSniSplit: sniSplit);
    } finally {
      client.close(force: true);
    }
  }

  // Follows 301/302/303/307/308 redirects using DoH (plain first, then SNI-Split if ISP DPI blocks TLS!)
  static Future<DohResolvedUrl> resolveFinalAndProbeWithDoh(
    String url,
    Map<String, String> headers, {
    bool preferSniSplit = false,
    Duration timeout = const Duration(milliseconds: 5200),
  }) async {
    if (!preferSniSplit) {
      final plain = await _probeOnce(url, headers, sniSplit: false, timeout: timeout);
      if (plain.reachable) return plain;
    }
    return await _probeOnce(url, headers, sniSplit: true, timeout: timeout);
  }
}

class _BridgeEntry {
  final String url;
  final Map<String, String> headers;
  final bool sniSplit;
  final bool useCurl;
  final int createdMs;
  _BridgeEntry(this.url, this.headers, this.sniSplit, this.useCurl, this.createdMs);
}

class LocalDohStreamBridge {
  static final LocalDohStreamBridge instance = LocalDohStreamBridge._();
  LocalDohStreamBridge._();

  HttpServer? _server;
  int _port = 0;
  final Map<String, _BridgeEntry> _routes = {};
  int _seq = 0;

  Future<void> _ensureStarted() async {
    if (_server != null && _port > 0) return;
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = srv;
    _port = srv.port;
    srv.listen(_handleRequest, onError: (_) {});
  }

  Future<StreamTarget> wrapTarget(StreamTarget target) async {
    if (target.url.isEmpty ||
        target.url.startsWith('/') ||
        target.url.startsWith('file://') ||
        target.url.startsWith('http://127.0.0.1:')) {
      return target;
    }
    try {
      await _ensureStarted();
      if (_routes.length > 40) {
        final oldest = _routes.keys.first;
        _routes.remove(oldest);
      }
      final token = 't${++_seq}_${DateTime.now().millisecondsSinceEpoch}';
      _routes[token] = _BridgeEntry(
        target.url,
        Map<String, String>.from(target.headers),
        target.sniSplit,
        target.useCurl,
        DateTime.now().millisecondsSinceEpoch,
      );
      return StreamTarget(
        'http://127.0.0.1:$_port/s/$token',
        const <String, String>{},
        target.modeLabel,
        sniSplit: target.sniSplit,
        useCurl: target.useCurl,
      );
    } catch (_) {
      return target;
    }
  }

  static int _findHeaderEnd(List<int> buf) {
    for (int i = 0; i <= buf.length - 4; i++) {
      if (buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10) {
        return i + 4;
      }
    }
    for (int i = 0; i <= buf.length - 2; i++) {
      if (buf[i] == 10 && buf[i + 1] == 10) {
        return i + 2;
      }
    }
    return -1;
 
Preview shows the beginning of the file. Download it to see the rest.
