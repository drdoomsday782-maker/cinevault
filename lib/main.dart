// CineVault v11.3.9 — TV-Only Single-Step D-Pad Lock (140ms TV Debounce + In-Flight Focus Step Guard) & Ultra-Smooth TV Playback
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
import 'package:flutter_foreground_task/flutter_foreground_task.dart' as fft;
import 'package:open_filex/open_filex.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

// ================= CONFIG =================
const String WORKER_URL = 'https://cinevault-v10.bentenallseries.workers.dev';
const String APP_VERSION = '11.3.9';
// ==========================================

class DeviceEnv {
  static bool isTv = false;
  static final ValueNotifier<bool> tvModeNotifier = ValueNotifier<bool>(false);
  static bool get isDesktop => Platform.isWindows || Platform.isLinux || Platform.isMacOS;
  static bool get useFocusNav => isTv || isDesktop;
  static String get platformLabel {
    if (isTv) return 'Android TV';
    if (Platform.isWindows) return 'Windows PC';
    if (Platform.isAndroid) return 'Android';
    return Platform.operatingSystem;
  }

  static void markTvDetected() {
    if (!isTv) {
      isTv = true;
      tvModeNotifier.value = true;
    }
  }

  static Future<void> detect() async {
    if (!Platform.isAndroid) {
      isTv = false;
      tvModeNotifier.value = false;
      return;
    }
    try {
      const ch = MethodChannel('cinevault/media3_probe');
      final tv = await ch.invokeMethod<bool>('isAndroidTv').timeout(const Duration(milliseconds: 500));
      isTv = tv == true;
    } catch (_) {
      isTv = false;
    }
    tvModeNotifier.value = isTv;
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
    if (url.isEmpty || url.startsWith('/')) return;
    final key = cacheKey.isNotEmpty ? cacheKey : url;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (key == _lastPreloadedKey && (now - _lastPreloadMs) < 120000) {
      return;
    }
    _lastPreloadedKey = key;
    _lastPreloadMs = now;

    if (Platform.isWindows) {
      await LocalDohStreamBridge.instance.preloadByBridgeUrl(
        url,
        headBytes: 512 * 1024,
        fileSize: fileSize,
      );
      return;
    }

    if (!Platform.isAndroid || DeviceEnv.isTv) return;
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
    if (Platform.isWindows) {
      LocalDohStreamBridge.instance.cancelPreload();
      return;
    }
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>('cancelPreload');
    } catch (_) {}
  }

  static Future<void> clearDiskCache() async {
    _lastPreloadedKey = '';
    _lastPreloadMs = 0;
    if (Platform.isWindows) {
      LocalDohStreamBridge.instance.clearPreloadCache();
      return;
    }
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
    if (target.url.isEmpty || target.url.startsWith('http://127.0.0.1:')) return;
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

    // Scale-safe preload: pre-resolve #1 Continue Watching (or #1 Featured Hero on fresh TV/Laptop)!
    // Other titles resolve & preload instantaneously the moment the user opens their Detail screen.
    if (catalog.isEmpty) return;
    final cwList = await ContinueWatchingStore.loadAll();
    final Map<String, dynamic>? cw = cwList.isNotEmpty ? cwList.first : null;

    Map<String, dynamic>? topItem;
    if (cw != null) {
      final topCid = toStrSafe(cw['id']);
      if (topCid.isNotEmpty) {
        for (final item in catalog) {
          if (toStrSafe(item['id']) == topCid) {
            topItem = item;
            break;
          }
        }
      }
    }
    topItem ??= catalog.firstWhere(
      (c) => c['for_you'] == true,
      orElse: () => catalog.first,
    );

    final seasons = toMapListSafe(topItem['seasons']);
    final savedSeasonIdx = cw != null ? toIntSafe(cw['server_season_idx'], 0) : 0;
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

    EpisodeGroup targetEp = groups.first;
    final savedEp = cw != null ? toIntSafe(cw['episode'], 0) : 0;
    final savedSeason = cw != null ? toIntSafe(cw['season'], 0) : 0;
    if (savedEp > 0) {
      final m = groups.where(
        (g) => g.episode == savedEp && (savedSeason == 0 || g.season == savedSeason),
      );
      if (m.isNotEmpty) targetEp = m.first;
    }
    if (targetEp.variants.isEmpty) return;

    int vIdx = targetEp.defaultVariantIndex;
    final savedQ = cw != null ? toStrSafe(cw['quality']) : '';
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

/// In-app updater: downloads the new APK inside the app and opens the Android installer.
class AppUpdater {
  static bool _busy = false;
  static bool promptShown = false;

  static bool isNewer(String latest, String current) {
    List<int> parse(String v) => v
        .split('+')
        .first
        .split('.')
        .map((e) => int.tryParse(e.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0)
        .toList();
    final List<int> a = parse(latest);
    final List<int> b = parse(current);
    final int n = max(a.length, b.length);
    for (int i = 0; i < n; i++) {
      final int x = i < a.length ? a[i] : 0;
      final int y = i < b.length ? b[i] : 0;
      if (x != y) return x > y;
    }
    return false;
  }

  static Future<void> install(BuildContext context, String apkUrl) async {
    if (!Platform.isAndroid) {
      await launchUrl(Uri.parse(apkUrl), mode: LaunchMode.externalApplication);
      return;
    }
    if (_busy) return;
    _busy = true;
    final ValueNotifier<double> progress = ValueNotifier<double>(0);
    final ValueNotifier<String> status = ValueNotifier<String>('Starting download...');
    bool dialogOpen = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          backgroundColor: const Color(0xFF141824),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
          title: const Text('Updating CineVault'),
          content: ValueListenableBuilder<double>(
            valueListenable: progress,
            builder: (_, v, __) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LinearProgressIndicator(value: v > 0 ? v : null, minHeight: 6),
                const SizedBox(height: 12),
                ValueListenableBuilder<String>(
                  valueListenable: status,
                  builder: (_, s, __) => Text(s, style: const TextStyle(fontSize: 13)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    void closeDialog() {
      if (dialogOpen && context.mounted) {
        dialogOpen = false;
        Navigator.of(context, rootNavigator: true).pop();
      }
    }

    HttpClient? client;
    try {
      final dir = await getTemporaryDirectory();
      final File file = File('${dir.path}/cinevault_update.apk');
      if (await file.exists()) await file.delete();
      client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
      final req = await client.getUrl(Uri.parse(apkUrl));
      req.headers.set(HttpHeaders.userAgentHeader, 'CineVault-Updater');
      final res = await req.close();
      final String ctype = res.headers.contentType?.mimeType ?? '';
      if (res.statusCode != 200 || ctype.contains('text/html')) {
        throw Exception('Link is not a direct APK download');
      }
      final int total = res.contentLength;
      final IOSink sink = file.openWrite();
      int got = 0;
      await for (final chunk in res.timeout(const Duration(seconds: 40))) {
        sink.add(chunk);
        got += chunk.length;
        if (total > 0) {
          progress.value = got / total;
          status.value = 'Downloading ${(got / 1048576).toStringAsFixed(1)} / ${(total / 1048576).toStringAsFixed(1)} MB';
        } else {
          status.value = 'Downloading ${(got / 1048576).toStringAsFixed(1)} MB';
        }
      }
      await sink.flush();
      await sink.close();
      client.close();
      if (got < 2 * 1024 * 1024) throw Exception('Downloaded file is too small');
      status.value = 'Opening installer...';
      closeDialog();
      await OpenFilex.open(file.path, type: 'application/vnd.android.package-archive');
    } catch (_) {
      client?.close(force: true);
      closeDialog();
      // Fallback: let the browser download it
      try {
        await launchUrl(Uri.parse(apkUrl), mode: LaunchMode.externalApplication);
      } catch (_) {}
    } finally {
      _busy = false;
    }
  }
}

/// Home screen rows configured in the admin panel ("6. Home Screen Rows"). Empty = built-in default order.
class HomeRowsConfig {
  static List<Map<String, dynamic>> rows = <Map<String, dynamic>>[];
}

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

  static int _releaseYear(Map<String, dynamic> m) {
    final y = toIntSafe(m['year'], 0);
    if (y > 0) return y;
    final rd = toStrSafe(m['release_date'] ?? m['releaseDate']);
    if (rd.length >= 4) return toIntSafe(rd.substring(0, 4), 0);
    return 0;
  }

  /// Release order (oldest -> newest). An explicit `hub_order` / `order` / `sequence` number set on a title wins.
  /// Titles without a year go last; equal years keep their original order.
  /// Order list written by the admin panel ("Order" button on a hub): ids in the exact display order.
  static List<String> orderList(Map<String, dynamic> hub) {
    return _toFlexibleList(hub['itemOrder'] ?? hub['item_order'])
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  static List<Map<String, dynamic>> sortInOrder(List<Map<String, dynamic>> items, [List<String> order = const <String>[]]) {
    final Map<String, int> pos = <String, int>{
      for (int i = 0; i < order.length; i++) order[i]: i,
    };
    int posOf(Map<String, dynamic> m) => pos[toStrSafe(m['id']).trim()] ?? -1;
    final indexed = <MapEntry<int, Map<String, dynamic>>>[
      for (int i = 0; i < items.length; i++) MapEntry<int, Map<String, dynamic>>(i, items[i]),
    ];
    int explicitOrder(Map<String, dynamic> m) => toIntSafe(m['hub_order'] ?? m['order'] ?? m['sequence'], 0);
    indexed.sort((a, b) {
      final int ap = posOf(a.value);
      final int bp = posOf(b.value);
      if (ap >= 0 && bp >= 0) return ap.compareTo(bp);
      if (ap >= 0) return -1;
      if (bp >= 0) return 1;
      final int ao = explicitOrder(a.value);
      final int bo = explicitOrder(b.value);
      if (ao > 0 && bo > 0 && ao != bo) return ao.compareTo(bo);
      if (ao > 0 && bo == 0) return -1;
      if (ao == 0 && bo > 0) return 1;
      final int ay = _releaseYear(a.value);
      final int by = _releaseYear(b.value);
      if (ay == 0 && by != 0) return 1;
      if (ay != 0 && by == 0) return -1;
      if (ay != by) return ay.compareTo(by);
      final String ad = toStrSafe(a.value['release_date'] ?? a.value['releaseDate']);
      final String bd = toStrSafe(b.value['release_date'] ?? b.value['releaseDate']);
      if (ad.isNotEmpty && bd.isNotEmpty && ad != bd) return ad.compareTo(bd);
      return a.key.compareTo(b.key);
    });
    return indexed.map((e) => e.value).toList();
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

class _TvFieldBinding {
  final TextEditingController? controller;
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;
  final bool isTile;
  const _TvFieldBinding({
    this.controller,
    this.onMoveUp,
    this.onMoveDown,
    this.isTile = false,
  });
}

/// Global Android TV D-Pad Remote Engine (HardwareKeyboard level).
/// Safe & non-blocking: NEVER intercepts Back/Home/Volume/Power, NEVER traps keys if nothing moved,
/// and works seamlessly with the Built-In TV Virtual Keyboard so Gboard TV NEVER freezes low-RAM TVs!
class TvRemoteController {
  static bool _installed = false;
  static bool inPlayer = false;
  static bool playerControlsVisible = false;
  static int _modalDepth = 0;
  static bool get sheetOpen => _modalDepth > 0;
  static final Map<FocusNode, _TvFieldBinding> _textFields = {};
  static LogicalKeyboardKey? _lastStepKey;
  static int _lastStepMs = 0;
  static int _lastFocusChangeMs = 0;

  static void enterModal() {
    _modalDepth++;
  }

  static void exitModal() {
    if (_modalDepth > 0) _modalDepth--;
  }

  static void resetModal() {
    _modalDepth = 0;
  }

  static void install() {
    if (_installed) return;
    _installed = true;
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
  }

  static void registerTextField(FocusNode node, _TvFieldBinding binding) {
    _textFields[node] = binding;
  }

  static void unregisterTextField(FocusNode node) {
    _textFields.remove(node);
  }

  static bool _focusFirstInActiveScope() {
    final primary = FocusManager.instance.primaryFocus;
    final FocusScopeNode scope =
        (primary is FocusScopeNode) ? primary : (primary?.enclosingScope ?? FocusManager.instance.rootScope);
    if (scope.nextFocus()) return true;
    return FocusManager.instance.rootScope.nextFocus();
  }

  static void _autoDetectUncertifiedTvBox() {
    if (DeviceEnv.isTv || !Platform.isAndroid) return;
    try {
      final views = WidgetsBinding.instance.platformDispatcher.views;
      if (views.isNotEmpty) {
        final logical = views.first.physicalSize / max(1.0, views.first.devicePixelRatio);
        if (logical.width >= 700 && logical.width > logical.height) {
          DeviceEnv.markTvDetected();
        }
      }
    } catch (_) {}
  }

  // Timestamp of the last arrow key this handler already consumed.
  // The app-level Shortcuts (DirectionalFocusIntent) must NOT move focus again for the same key press,
  // otherwise 1 press = 2 steps and the middle card gets skipped.
  static int _lastConsumedArrowMs = 0;
  static bool get arrowJustConsumed =>
      (DateTime.now().millisecondsSinceEpoch - _lastConsumedArrowMs) < 60;

  // A screen (e.g. the video player) can register a deterministic D-pad navigator.
  // It returns true if it handled (moved focus OR intentionally blocked) the key.
  static final List<bool Function(TraversalDirection, FocusNode)> _navOverrides =
      <bool Function(TraversalDirection, FocusNode)>[];
  static void pushNavOverride(bool Function(TraversalDirection, FocusNode) cb) => _navOverrides.add(cb);
  static void popNavOverride(bool Function(TraversalDirection, FocusNode) cb) => _navOverrides.remove(cb);

  static bool _onHardwareKey(KeyEvent event) {
    final bool handled = _onHardwareKeyImpl(event);
    if (handled && (event is KeyDownEvent || event is KeyRepeatEvent)) {
      final k = event.logicalKey;
      if (k == LogicalKeyboardKey.arrowUp ||
          k == LogicalKeyboardKey.arrowDown ||
          k == LogicalKeyboardKey.arrowLeft ||
          k == LogicalKeyboardKey.arrowRight) {
        _lastConsumedArrowMs = DateTime.now().millisecondsSinceEpoch;
      }
    }
    return handled;
  }

  static bool _onHardwareKeyImpl(KeyEvent event) {
    if (!Platform.isAndroid) return false;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;

    final k = event.logicalKey;
    final bool isUp = k == LogicalKeyboardKey.arrowUp;
    final bool isDown = k == LogicalKeyboardKey.arrowDown;
    final bool isLeft = k == LogicalKeyboardKey.arrowLeft;
    final bool isRight = k == LogicalKeyboardKey.arrowRight;
    final bool isSelect = k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.gameButtonA;

    // NEVER intercept Back, Escape, Home, Volume, Power, or Media keys globally!
    if (!isUp && !isDown && !isLeft && !isRight && !isSelect) {
      return false;
    }

    _autoDetectUncertifiedTvBox();

    // Debounce TV remote bounce/duplicate key events (145ms on TV, 75ms otherwise) so 1 press = strictly 1 step!
    if (!isSelect) {
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      final int debounceMs = DeviceEnv.isTv ? 145 : 75;
      if (k == _lastStepKey && (nowMs - _lastStepMs) < debounceMs) {
        return true;
      }
      if (DeviceEnv.isTv && (nowMs - _lastFocusChangeMs) < 95) {
        return true;
      }
      _lastStepKey = k;
      _lastStepMs = nowMs;
    }

    // Let _TvVirtualKeyboardDialog._handleGridKey step 1-by-1 when keypad modal is open
    if (sheetOpen) return false;

    // When video player is playing with controls hidden, let CinePlayerScreen handle playback shortcuts
    if (inPlayer && !playerControlsVisible) return false;

    // Ensure traditional focus highlight rings are active as soon as any remote button is pressed
    if (FocusManager.instance.highlightStrategy != FocusHighlightStrategy.alwaysTraditional) {
      FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    }

    final primary = FocusManager.instance.primaryFocus;

    // If no leaf widget is focused yet (e.g. right after Splash / tab change / dialog close), focus first item!
    if (primary == null || primary is FocusScopeNode || primary.context == null) {
      return _focusFirstInActiveScope();
    }

    // Always let focused LiquidTap / Button / Chip handle OK/Select/Enter normally!
    if (isSelect) {
      return false;
    }

    // Handle explicit TvTextField Up/Down/Left/Right movement cleanly
    final field = _textFields[primary];
    if (field != null) {
      final scope = primary.enclosingScope ?? FocusManager.instance.rootScope;
      if (isDown) {
        if (field.onMoveDown != null) {
          field.onMoveDown!();
          return true;
        }
        return primary.focusInDirection(TraversalDirection.down) || scope.nextFocus();
      }
      if (isUp) {
        if (field.onMoveUp != null) {
          field.onMoveUp!();
          return true;
        }
        return primary.focusInDirection(TraversalDirection.up) || scope.previousFocus();
      }
      if (isLeft) {
        if (!field.isTile) {
          final ctrl = field.controller;
          final atStart = ctrl == null || ctrl.text.isEmpty || ctrl.selection.baseOffset <= 0;
          if (!atStart) return false;
        }
        return primary.focusInDirection(TraversalDirection.left);
      }
      if (isRight) {
        if (!field.isTile) {
          final ctrl = field.controller;
          final atEnd = ctrl == null || ctrl.text.isEmpty || ctrl.selection.baseOffset >= ctrl.text.length;
          if (!atEnd) return false;
        }
        return primary.focusInDirection(TraversalDirection.right);
      }
      return false;
    }

    // Normal widget focused (Card, Button, Sidebar, Filter chip, Virtual Keyboard key, Player control):
    final dir = isUp
        ? TraversalDirection.up
        : (isDown
            ? TraversalDirection.down
            : (isLeft ? TraversalDirection.left : TraversalDirection.right));

    // Areas wrapped in TvDirectionLock swallow the blocked directions (focus never escapes sideways).
    final lock = primary.context?.findAncestorWidgetOfExactType<TvDirectionLock>();
    if (lock != null && lock.blocked.contains(dir)) {
      return true;
    }

    // Screen-specific deterministic navigation (player controls etc.)
    if (_navOverrides.isNotEmpty) {
      bool overridden = false;
      try {
        overridden = _navOverrides.last(dir, primary);
      } catch (_) {}
      if (overridden) {
        _lastFocusChangeMs = DateTime.now().millisecondsSinceEpoch;
        return true;
      }
    }

    if (primary.focusInDirection(dir)) {
      _lastFocusChangeMs = DateTime.now().millisecondsSinceEpoch;
      return true;
    }

    // Fallback if directional ray misses offscreen sliver item or inside player controls/sheets
    if (isDown || ((inPlayer || sheetOpen) && isRight)) {
      if (primary.nextFocus()) return true;
    }
    if (isUp || ((inPlayer || sheetOpen) && isLeft)) {
      if (primary.previousFocus()) return true;
    }

    // Never trap unhandled keys so TV remote & Android OS stay 100% responsive!
    return false;
  }
}

class LiquidTap extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool autofocus;
  final FocusNode? focusNode;
  const LiquidTap({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.autofocus = false,
    this.focusNode,
  });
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
        scale: _down ? 0.94 : (_focused ? 1.05 : 1.0),
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
        child: _focused
            ? DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: Colors.white, width: 2.8),
                  boxShadow: DeviceEnv.isTv
                      ? null
                      : const [
                          BoxShadow(color: Color(0x88FFFFFF), blurRadius: 12, spreadRadius: 1),
                        ],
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
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      onFocusChange: (hasFocus) {
        if (mounted) setState(() => _focused = hasFocus);
        if (hasFocus) {
          Scrollable.ensureVisible(
            context,
            duration: Duration(milliseconds: DeviceEnv.isTv ? 120 : 180),
            curve: Curves.easeOutCubic,
            alignment: 0.35,
            // keepVisibleAtEnd ignores `alignment` and never scrolls back UP. On TV the focused item
            // settles at a steady position (Netflix style) when moving in any direction.
            alignmentPolicy: DeviceEnv.isTv
                ? ScrollPositionAlignmentPolicy.explicit
                : ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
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

/// Lightweight Built-In Android TV D-Pad Virtual Keyboard & Numpad.
/// 100% Flutter focusable buttons — ZERO Android Gboard/IME popup, ZERO low-RAM TV freeze!
class _TvVirtualKeyboardDialog extends StatefulWidget {
  final String title;
  final String initialValue;
  final bool numericOnly;
  final int? maxLength;

  const _TvVirtualKeyboardDialog({
    required this.title,
    required this.initialValue,
    required this.numericOnly,
    this.maxLength,
  });

  @override
  State<_TvVirtualKeyboardDialog> createState() => _TvVirtualKeyboardDialogState();
}

class _TvVirtualKeyboardDialogState extends State<_TvVirtualKeyboardDialog> {
  late String _val;
  bool _upper = true;
  int _curRow = 0;
  int _curCol = 0;
  final FocusNode _gridFocus = FocusNode();

  static const List<List<String>> _numRows = [
    ['1', '2', '3'],
    ['4', '5', '6'],
    ['7', '8', '9'],
    ['CLR', '0', 'DEL'],
    ['CANCEL', 'DONE'],
  ];

  static const List<List<String>> _alphaRows = [
    ['A', 'B', 'C', 'D', 'E', 'F', 'G'],
    ['H', 'I', 'J', 'K', 'L', 'M', 'N'],
    ['O', 'P', 'Q', 'R', 'S', 'T', 'U'],
    ['V', 'W', 'X', 'Y', 'Z', '0', '1'],
    ['2', '3', '4', '5', '6', '7', '8'],
    ['9', ' ', '@', '_', '.', '-', 'Aa'],
    ['BACK', 'CLEAR', 'CANCEL', 'DONE'],
  ];

  List<List<String>> get _rows => widget.numericOnly ? _numRows : _alphaRows;

  @override
  void initState() {
    super.initState();
    _val = widget.initialValue;
    _upper = _val.isEmpty;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _gridFocus.canRequestFocus) {
        _gridFocus.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _gridFocus.dispose();
    super.dispose();
  }

  void _triggerKey(String rawKey) {
    if (rawKey == 'DONE') {
      Navigator.pop<String>(context, _val);
      return;
    }
    if (rawKey == 'CANCEL') {
      Navigator.pop(context);
      return;
    }
    if (rawKey == 'BACK' || rawKey == 'DEL') {
      if (_val.isEmpty) return;
      setState(() {
        _val = _val.substring(0, _val.length - 1);
        if (_val.isEmpty) _upper = true;
      });
      return;
    }
    if (rawKey == 'CLEAR' || rawKey == 'CLR') {
      setState(() {
        _val = '';
        _upper = true;
      });
      return;
    }
    if (rawKey == 'Aa') {
      setState(() => _upper = !_upper);
      return;
    }
    if (widget.maxLength != null && _val.length >= widget.maxLength!) return;
    final isLetter = RegExp(r'^[A-Z]$').hasMatch(rawKey);
    final ch = isLetter ? (_upper ? rawKey : rawKey.toLowerCase()) : rawKey;
    setState(() {
      _val += ch;
      if (!widget.numericOnly && _val.length == 1 && _upper) {
        _upper = false;
      }
    });
  }

  int _lastGridStepMs = 0;

  void _moveStep(int dRow, int dCol) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastGridStepMs < 75) return;
    _lastGridStepMs = nowMs;
    final rows = _rows;
    if (rows.isEmpty) return;
    int nextRow = (_curRow + dRow).clamp(0, rows.length - 1).toInt();
    final oldLen = max(1, rows[_curRow].length - 1);
    final newLen = max(1, rows[nextRow].length - 1);
    int nextCol;
    if (dRow != 0) {
      nextCol = ((_curCol / oldLen) * newLen).round().clamp(0, rows[nextRow].length - 1).toInt();
    } else {
      nextCol = (_curCol + dCol).clamp(0, rows[nextRow].length - 1).toInt();
    }
    if (nextRow != _curRow || nextCol != _curCol) {
      if (!DeviceEnv.isDesktop) HapticFeedback.selectionClick();
      setState(() {
        _curRow = nextRow;
        _curCol = nextCol;
      });
    }
  }

  KeyEventResult _handleGridKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.arrowUp) {
      _moveStep(-1, 0);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowDown) {
      _moveStep(1, 0);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowLeft) {
      _moveStep(0, -1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowRight) {
      _moveStep(0, 1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.gameButtonA) {
      final rows = _rows;
      final r = _curRow.clamp(0, rows.length - 1).toInt();
      final c = _curCol.clamp(0, rows[r].length - 1).toInt();
      _triggerKey(rows[r][c]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _displayLabel(String rawKey) {
    if (rawKey == 'BACK' || rawKey == 'DEL') return '⌫ Back';
    if (rawKey == 'CLEAR' || rawKey == 'CLR') return 'Clear';
    if (rawKey == 'CANCEL') return 'Cancel';
    if (rawKey == 'DONE') return '✓ DONE';
    if (rawKey == 'Aa') return _upper ? 'ABC' : 'abc';
    if (rawKey == ' ') return 'SPACE';
    if (RegExp(r'^[A-Z]$').hasMatch(rawKey)) {
      return _upper ? rawKey : rawKey.toLowerCase();
    }
    return rawKey;
  }

  Color _tileColor(String rawKey, bool selected) {
    if (selected) {
      if (rawKey == 'DONE') return const Color(0xFFEF4444);
      if (rawKey == 'BACK' || rawKey == 'DEL') return const Color(0xFFDC2626);
      return const Color(0xFF2563EB);
    }
    if (rawKey == 'DONE') return const Color(0xFFE50914);
    if (rawKey == 'BACK' || rawKey == 'DEL') return const Color(0x55B91C1C);
    if (rawKey == 'Aa') return const Color(0x4438BDF8);
    if (rawKey == ' ') return Colors.white.withAlpha(16);
    return Colors.white.withAlpha(22);
  }

  @override
  Widget build(BuildContext context) {
    final bool isNum = widget.numericOnly;
    final rows = _rows;
    return Focus(
      focusNode: _gridFocus,
      autofocus: true,
      onKeyEvent: _handleGridKey,
      child: Dialog(
        backgroundColor: const Color(0xFF0E1320),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: Colors.white.withAlpha(45), width: 1.2),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: isNum ? 340 : 520),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      isNum ? Icons.dialpad_rounded : Icons.keyboard_rounded,
                      size: 18,
                      color: const Color(0xFFE50914),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w900),
                      ),
                    ),
                    if (widget.maxLength != null)
                      Text(
                        '${_val.length}/${widget.maxLength}',
                        style: const TextStyle(fontSize: 11, color: Colors.white54),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    color: Colors.black.withAlpha(150),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: Colors.white.withAlpha(55), width: 1.2),
                  ),
                  child: Text(
                    _val.isEmpty ? (isNum ? 'Enter digits...' : 'Type using remote...') : '$_val|',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: isNum ? 24 : 18,
                      letterSpacing: isNum ? 6 : 0.8,
                      fontWeight: FontWeight.w800,
                      color: _val.isEmpty ? Colors.white38 : Colors.white,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                ...List.generate(rows.length, (r) {
                  final row = rows[r];
                  final bool isActionRow = r == rows.length - 1;
                  return Row(
                    children: List.generate(row.length, (c) {
                      final rawKey = row[c];
                      final bool selected = (r == _curRow && c == _curCol);
                      final disp = _displayLabel(rawKey);
                      final double h = isActionRow ? 44 : (isNum ? 48 : 40);
                      final double fs = rawKey == ' '
                          ? 10.5
                          : (isActionRow ? 13 : (isNum ? 19 : 14.5));
                      return Expanded(
                        child: Padding(
                          padding: const EdgeInsets.all(3),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () {
                              setState(() {
                                _curRow = r;
                                _curCol = c;
                              });
                              _triggerKey(rawKey);
                            },
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 80),
                              height: h,
                              decoration: BoxDecoration(
                                color: _tileColor(rawKey, selected),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: selected ? Colors.white : Colors.white.withAlpha(38),
                                  width: selected ? 2.6 : 1.0,
                                ),
                                boxShadow: selected
                                    ? const [
                                        BoxShadow(color: Color(0x88FFFFFF), blurRadius: 10, spreadRadius: 1),
                                      ]
                                    : null,
                              ),
                              child: Center(
                                child: Text(
                                  disp,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: fs,
                                    fontWeight: FontWeight.w800,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    }),
                  );
                }),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Android TV D-Pad friendly TextField:
/// - On Android TV: renders a Zero-IME focusable tile + Built-In TV Remote Keypad/Keyboard (0% Gboard freeze!)
/// - On Phone & Windows Laptop: renders native TextField with smooth cursor & keyboard input!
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
  TextEditingController? _ownedCtrl;
  bool _focused = false;
  bool _keyboardOpen = false;

  FocusNode get _effectiveNode => widget.focusNode ?? (_ownedNode ??= FocusNode());
  TextEditingController get _effectiveCtrl => widget.controller ?? (_ownedCtrl ??= TextEditingController());
  bool get _useTvTile => DeviceEnv.isTv;

  void _syncBinding() {
    TvRemoteController.registerTextField(
      _effectiveNode,
      _TvFieldBinding(
        controller: _effectiveCtrl,
        onMoveUp: widget.onMoveUp,
        onMoveDown: widget.onMoveDown,
        isTile: _useTvTile,
      ),
    );
  }

  void _onTvModeChanged() {
    if (!mounted) return;
    _syncBinding();
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _syncBinding();
    _effectiveNode.addListener(_onFocusChange);
    DeviceEnv.tvModeNotifier.addListener(_onTvModeChanged);
  }

  @override
  void didUpdateWidget(covariant TvTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      final oldNode = oldWidget.focusNode ?? _ownedNode;
      if (oldNode != null) {
        oldNode.removeListener(_onFocusChange);
        TvRemoteController.unregisterTextField(oldNode);
      }
      _effectiveNode.addListener(_onFocusChange);
    }
    _syncBinding();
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
        alignment: 0.35,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    }
  }

  Future<void> _openTvVirtualKeyboard() async {
    if (_keyboardOpen || !mounted) return;
    _keyboardOpen = true;
    TvRemoteController.enterModal();
    try {
      final title = widget.decoration?.labelText ??
          widget.decoration?.hintText ??
          'Enter Text';
      final isNum = widget.keyboardType == TextInputType.number ||
          widget.keyboardType == TextInputType.phone;
      final res = await showDialog<String>(
        context: context,
        barrierColor: Colors.black87,
        builder: (_) => _TvVirtualKeyboardDialog(
          title: title,
          initialValue: _effectiveCtrl.text,
          numericOnly: isNum,
          maxLength: widget.maxLength,
        ),
      );
      if (!mounted) return;
      if (res != null) {
        _effectiveCtrl.text = res;
        _effectiveCtrl.selection = TextSelection.collapsed(offset: res.length);
        setState(() {});
        widget.onChanged?.call(res);
        if (widget.onSubmitted != null) {
          widget.onSubmitted!(res);
        } else {
          _effectiveNode.requestFocus();
        }
      } else {
        _effectiveNode.requestFocus();
      }
    } finally {
      TvRemoteController.exitModal();
      _keyboardOpen = false;
    }
  }

  @override
  void dispose() {
    DeviceEnv.tvModeNotifier.removeListener(_onTvModeChanged);
    final node = widget.focusNode ?? _ownedNode;
    if (node != null) {
      node.removeListener(_onFocusChange);
      TvRemoteController.unregisterTextField(node);
    }
    _ownedNode?.dispose();
    _ownedCtrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_useTvTile) {
      final label = widget.decoration?.labelText ?? '';
      final hint = widget.decoration?.hintText ?? 'Press OK to type';
      final val = _effectiveCtrl.text;
      final isNum = widget.keyboardType == TextInputType.number ||
          widget.keyboardType == TextInputType.phone;
      return LiquidTap(
        focusNode: _effectiveNode,
        autofocus: widget.autofocus,
        onTap: _openTvVirtualKeyboard,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.white.withAlpha(_focused ? 26 : 14),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: _focused ? Colors.white : Colors.white.withAlpha(42),
              width: _focused ? 1.5 : 1.0,
            ),
          ),
          child: Row(
            children: [
              if (widget.decoration?.prefixIcon != null) ...[
                widget.decoration!.prefixIcon!,
                const SizedBox(width: 4),
              ],
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (label.isNotEmpty)
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: _focused ? const Color(0xFF38BDF8) : Colors.white60,
                        ),
                      ),
                    if (label.isNotEmpty) const SizedBox(height: 3),
                    Text(
                      val.isNotEmpty ? val : hint,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: val.isNotEmpty ? FontWeight.w800 : FontWeight.w500,
                        color: val.isNotEmpty ? Colors.white : Colors.white38,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: _focused ? const Color(0xFFE50914) : Colors.white.withAlpha(18),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isNum ? Icons.dialpad_rounded : Icons.keyboard_rounded,
                      size: 14,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 4),
                    const Text(
                      'OK',
                      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w900, color: Colors.white),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    final tf = TextField(
      controller: _effectiveCtrl,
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

    final bool showRing = _focused &&
        (DeviceEnv.isDesktop ||
            FocusManager.instance.highlightMode == FocusHighlightMode.traditional);
    if (!showRing) {
      return tf;
    }

    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white, width: 2.5),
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

/// Focus request used by directional traversal. On TV, widgets built with LiquidTap scroll themselves smoothly,
/// so we only request focus there; everything else keeps Flutter's default ensureVisible behaviour.
void tvRequestFocus(
  FocusNode node, {
  ScrollPositionAlignmentPolicy? alignmentPolicy,
  double? alignment,
  Duration? duration,
  Curve? curve,
}) {
  node.requestFocus();
  final BuildContext? ctx = node.context;
  if (ctx == null) return;
  if (DeviceEnv.isTv && ctx.findAncestorWidgetOfExactType<LiquidTap>() != null) return;
  Scrollable.ensureVisible(
    ctx,
    alignment: alignment ?? 1.0,
    alignmentPolicy: alignmentPolicy ?? ScrollPositionAlignmentPolicy.explicit,
    duration: duration ?? Duration.zero,
    curve: curve ?? Curves.ease,
  );
}

/// Wrap a widget: the D-pad directions in [blocked] can not move focus out of it (TV only effect).
class TvDirectionLock extends StatelessWidget {
  final Set<TraversalDirection> blocked;
  final Widget child;
  const TvDirectionLock({
    super.key,
    this.blocked = const {TraversalDirection.left, TraversalDirection.right},
    required this.child,
  });
  @override
  Widget build(BuildContext context) => child;
}

/// Directional focus action that skips the move if TvRemoteController already did it for this key press.
class DedupDirectionalFocusAction extends DirectionalFocusAction {
  @override
  void invoke(DirectionalFocusIntent intent) {
    if (TvRemoteController.arrowJustConsumed) return;
    super.invoke(intent);
  }
}

// ================= APP ENTRY =================

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSize = 500;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 250 * 1024 * 1024;

  MediaKit.ensureInitialized();
  await DeviceEnv.detect();
  TvRemoteController.install();
  if (DeviceEnv.isTv) {
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    // TV boxes have low RAM: a 250 MB decoded-image cache causes GC pauses = UI lag. Keep it smaller on TV.
    PaintingBinding.instance.imageCache.maximumSize = 300;
    PaintingBinding.instance.imageCache.maximumSizeBytes = 120 * 1024 * 1024;
  }
  if (Platform.isAndroid && !DeviceEnv.isTv) {
    try {
      await FlutterDisplayMode.setHighRefreshRate();
    } catch (_) {}
  }
  if ((Platform.isAndroid || Platform.isIOS) && !DeviceEnv.isTv) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
    ));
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
      actions: <Type, Action<Intent>>{
        ...WidgetsApp.defaultActions,
        DirectionalFocusIntent: DedupDirectionalFocusAction(),
      },
      shortcuts: <ShortcutActivator, Intent>{
        ...WidgetsApp.defaultShortcuts,
        const SingleActivator(LogicalKeyboardKey.arrowUp): const DirectionalFocusIntent(TraversalDirection.up),
        const SingleActivator(LogicalKeyboardKey.arrowDown): const DirectionalFocusIntent(TraversalDirection.down),
        const SingleActivator(LogicalKeyboardKey.arrowLeft): const DirectionalFocusIntent(TraversalDirection.left),
        const SingleActivator(LogicalKeyboardKey.arrowRight): const DirectionalFocusIntent(TraversalDirection.right),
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
        iconButtonTheme: IconButtonThemeData(
          style: ButtonStyle(
            side: WidgetStateProperty.resolveWith<BorderSide?>((states) {
              if (states.contains(WidgetState.focused)) {
                return const BorderSide(color: Colors.white, width: 2.2);
              }
              return null;
            }),
          ),
        ),
        chipTheme: ChipThemeData(
          side: WidgetStateBorderSide.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return const BorderSide(color: Colors.white, width: 2.4);
            }
            return BorderSide(color: Colors.white.withAlpha(35), width: 1.0);
          }),
        ),
        splashFactory: InkSparkle.splashFactory,
      ),
      builder: (context, child) => FocusTraversalGroup(
        // LiquidTap does ONE smooth scroll on TV; stop Flutter's competing instant scroll.
        policy: ReadingOrderTraversalPolicy(requestFocusCallback: tvRequestFocus),
        child: BuzzWebViewHost(child: child ?? const SizedBox.shrink()),
      ),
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

class _WinPreloadEntry {
  final String upstreamUrl;
  Uint8List headBytes;
  Uint8List? tailBytes;
  int tailStart;
  final int totalLength;
  final String contentType;
  final int savedAtMs;

  _WinPreloadEntry({
    required this.upstreamUrl,
    required this.headBytes,
    this.tailBytes,
    this.tailStart = 0,
    required this.totalLength,
    required this.contentType,
    required this.savedAtMs,
  });

  bool get isFresh => DateTime.now().millisecondsSinceEpoch - savedAtMs < 20 * 60 * 1000;
}

class _RangeFetchResult {
  final Uint8List bytes;
  final int totalLength;
  final String contentType;
  const _RangeFetchResult(this.bytes, this.totalLength, this.contentType);
}

class LocalDohStreamBridge {
  static final LocalDohStreamBridge instance = LocalDohStreamBridge._();
  LocalDohStreamBridge._();

  HttpServer? _server;
  int _port = 0;
  final Map<String, _BridgeEntry> _routes = {};
  final Map<String, _WinPreloadEntry> _preloadCache = {};
  int _seq = 0;
  int _preloadGen = 0;
  Process? _activePreloadProc;
  HttpClient? _activePreloadClient;

  void cancelPreload() {
    _preloadGen++;
    try {
      _activePreloadProc?.kill();
    } catch (_) {}
    _activePreloadProc = null;
    try {
      _activePreloadClient?.close(force: true);
    } catch (_) {}
    _activePreloadClient = null;
  }

  void clearPreloadCache() {
    cancelPreload();
    _preloadCache.clear();
  }

  static int _parseTotalFromContentRange(String? cr) {
    if (cr == null || cr.isEmpty) return -1;
    final slash = cr.lastIndexOf('/');
    if (slash < 0 || slash + 1 >= cr.length) return -1;
    final tail = cr.substring(slash + 1).trim();
    if (tail == '*') return -1;
    return int.tryParse(tail) ?? -1;
  }

  Future<_RangeFetchResult?> _fetchByteRange(
    _BridgeEntry entry,
    int start,
    int end,
    int myGen,
  ) async {
    if (myGen != _preloadGen || end < start) return null;

    if (entry.useCurl && Platform.isWindows) {
      Process? proc;
      try {
        final parsed = Uri.parse(entry.url);
        final host = parsed.host;
        final port = parsed.hasPort ? parsed.port : (parsed.scheme == 'https' ? 443 : 80);
        final dohIp = await DohResolver.resolveHost(host);
        if (myGen != _preloadGen) return null;
        final args = <String>[
          '-s',
          '-S',
          '-i',
          '-L',
          '--connect-timeout',
          '10',
          '--max-time',
          '18',
          if (dohIp != null && dohIp.isNotEmpty) ...['--resolve', _formatCurlResolve(host, port, dohIp)],
          '-H',
          'Range: bytes=$start-$end',
          '-H',
          'Accept-Encoding: identity',
        ];
        entry.headers.forEach((k, v) {
          if (k.toLowerCase() == 'user-agent') {
            args.addAll(['-A', v]);
          } else {
            args.addAll(['-H', '$k: $v']);
          }
        });
        args.add(entry.url);

        proc = await Process.start('curl.exe', args);
        _activePreloadProc = proc;
        unawaited(proc.stderr.drain<void>().catchError((_) {}));

        final headerBuf = <int>[];
        final body = BytesBuilder(copy: false);
        bool hdrDone = false;
        int statusCode = 0;
        int totalLen = -1;
        String cType = 'application/octet-stream';
        final maxExpected = (end - start + 1) + 4096;

        await for (final chunk in proc.stdout) {
          if (myGen != _preloadGen) {
            proc.kill();
            return null;
          }
          if (!hdrDone) {
            headerBuf.addAll(chunk);
            while (!hdrDone) {
              final endIdx = _findHeaderEnd(headerBuf);
              if (endIdx == -1) {
                if (headerBuf.length > 65536) {
                  proc.kill();
                  return null;
                }
                break;
              }
              final hdrText = latin1.decode(headerBuf.sublist(0, endIdx));
              final rest = headerBuf.sublist(endIdx);
              headerBuf
                ..clear()
                ..addAll(rest);
              final lines = hdrText.trim().split(RegExp(r'\r?\n'));
              statusCode = 0;
              if (lines.isNotEmpty) {
                final m = RegExp(r'^HTTP/\S+\s+(\d{3})').firstMatch(lines.first.trim());
                if (m != null) statusCode = int.tryParse(m.group(1) ?? '0') ?? 0;
              }
              if (statusCode == 100 || (statusCode >= 300 && statusCode < 400)) {
                continue;
              }
              for (int i = 1; i < lines.length; i++) {
                final idx = lines[i].indexOf(':');
                if (idx <= 0) continue;
                final k = lines[i].substring(0, idx).trim().toLowerCase();
                final v = lines[i].substring(idx + 1).trim();
                if (k == 'content-range') {
                  totalLen = _parseTotalFromContentRange(v);
                } else if (k == 'content-length' && statusCode == 200 && totalLen < 0) {
                  totalLen = int.tryParse(v) ?? -1;
                } else if (k == 'content-type' && v.isNotEmpty) {
                  cType = v;
                }
              }
              hdrDone = true;
              if (headerBuf.isNotEmpty) {
                body.add(headerBuf);
                headerBuf.clear();
              }
            }
          } else {
            body.add(chunk);
          }
          if (hdrDone && body.length >= maxExpected) {
            proc.kill();
            break;
          }
        }
        if (myGen != _preloadGen) return null;
        if ((statusCode == 206 || (statusCode == 200 && start == 0)) && body.length > 0) {
          final wantLen = end - start + 1;
          var bytes = body.takeBytes();
          if (bytes.length > wantLen) {
            bytes = Uint8List.sublistView(bytes, 0, wantLen);
          }
          return _RangeFetchResult(bytes, totalLen, cType);
        }
        return null;
      } catch (_) {
        return null;
      } finally {
        if (identical(_activePreloadProc, proc)) _activePreloadProc = null;
        try {
          proc?.kill();
        } catch (_) {}
      }
    }

    // Dart DoH HttpClient path
    HttpClient? client;
    try {
      client = DohResolver.createHttpClient(
        timeout: const Duration(seconds: 10),
        autoUncompress: false,
        sniSplit: entry.sniSplit,
      );
      _activePreloadClient = client;
      String currentUrl = entry.url;
      HttpClientResponse? res;
      for (int hop = 0; hop < 6; hop++) {
        if (myGen != _preloadGen) return null;
        final r = await client.getUrl(Uri.parse(currentUrl)).timeout(const Duration(seconds: 10));
        r.followRedirects = false;
        entry.headers.forEach((k, v) => r.headers.set(k, v));
        r.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
        r.headers.set('Accept-Encoding', 'identity');
        final resp = await r.close().timeout(const Duration(seconds: 12));
        final code = resp.statusCode;
        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
          final loc = resp.headers.value(HttpHeaders.locationHeader) ?? '';
          try {
            await resp.drain<void>().timeout(const Duration(milliseconds: 600));
          } catch (_) {}
          if (loc.isEmpty) {
            res = resp;
            break;
          }
          currentUrl = Uri.parse(currentUrl).resolve(loc.trim()).toString();
          continue;
        }
        res = resp;
        break;
      }
      if (res == null || myGen != _preloadGen) return null;
      final code = res.statusCode;
      if (code != 206 && !(code == 200 && start == 0)) return null;
      int totalLen = _parseTotalFromContentRange(res.headers.value('content-range'));
      if (totalLen < 0 && code == 200) {
        totalLen = int.tryParse(res.headers.value(HttpHeaders.contentLengthHeader) ?? '') ?? res.contentLength;
      }
      final cType = res.headers.value('content-type') ?? 'application/octet-stream';
      final wantLen = end - start + 1;
      final body = BytesBuilder(copy: false);
      await for (final chunk in res.timeout(const Duration(seconds: 15))) {
        if (myGen != _preloadGen) return null;
        body.add(chunk);
        if (body.length >= wantLen) break;
      }
      if (myGen != _preloadGen || body.length == 0) return null;
      var bytes = body.takeBytes();
      if (bytes.length > wantLen) {
        bytes = Uint8List.sublistView(bytes, 0, wantLen);
      }
      return _RangeFetchResult(bytes, totalLen, cType);
    } catch (_) {
      return null;
    } finally {
      if (identical(_activePreloadClient, client)) _activePreloadClient = null;
      client?.close(force: true);
    }
  }

  void _storePreload(_WinPreloadEntry item) {
    _preloadCache.remove(item.upstreamUrl);
    _preloadCache[item.upstreamUrl] = item;
    while (_preloadCache.length > 4) {
      _preloadCache.remove(_preloadCache.keys.first);
    }
  }

  Future<void> preloadByBridgeUrl(
    String bridgeUrl, {
    int headBytes = 4 * 1024 * 1024,
    int fileSize = 0,
  }) async {
    if (!bridgeUrl.startsWith('http://127.0.0.1:')) return;
    final uri = Uri.tryParse(bridgeUrl);
    if (uri == null || !uri.path.startsWith('/s/')) return;
    final token = uri.path.substring(3);
    final entry = _routes[token];
    if (entry == null) return;

    final existing = _preloadCache[entry.url];
    if (existing != null &&
        existing.isFresh &&
        existing.headBytes.length >= min(headBytes, max(524288, existing.totalLength))) {
      return;
    }

    cancelPreload();
    final int myGen = _preloadGen;
    final int targetHead = headBytes.clamp(512 * 1024, 4 * 1024 * 1024).toInt();

    // Phase 1: Ultra-fast first 512 KB (~120ms) -> instant 0ms container header even on rapid clicks!
    const int fastProbeLen = 512 * 1024;
    final first = await _fetchByteRange(entry, 0, fastProbeLen - 1, myGen);
    if (first == null || myGen != _preloadGen) return;

    final int totalLen = first.totalLength > 0 ? first.totalLength : fileSize;
    if (totalLen <= 0) return;

    final cached = _WinPreloadEntry(
      upstreamUrl: entry.url,
      headBytes: first.bytes,
      totalLength: totalLen,
      contentType: first.contentType,
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _storePreload(cached);

    // On Windows, keep RAM preload ultra-light (512 KB) so 4K video/iGPU/RAM never spikes on start!
    if (!Platform.isWindows) {
      const int tailLen = 512 * 1024;
      if (totalLen > targetHead + tailLen && myGen == _preloadGen) {
        final tailStart = totalLen - tailLen;
        final tailRes = await _fetchByteRange(entry, tailStart, totalLen - 1, myGen);
        if (tailRes != null && myGen == _preloadGen) {
          cached.tailBytes = tailRes.bytes;
          cached.tailStart = tailStart;
        }
      }
      final int fullEnd = min(targetHead - 1, totalLen - 1);
      if (fullEnd >= first.bytes.length && myGen == _preloadGen) {
        final more = await _fetchByteRange(entry, first.bytes.length, fullEnd, myGen);
        if (more != null && myGen == _preloadGen) {
          final merged = Uint8List(first.bytes.length + more.bytes.length);
          merged.setAll(0, first.bytes);
          merged.setAll(first.bytes.length, more.bytes);
          cached.headBytes = merged;
        }
      }
    }
  }

  Future<void> _pipeContinuation(
    HttpRequest req,
    _BridgeEntry entry,
    int startByte,
    int? endByte,
  ) async {
    final rangeStr = endByte != null ? 'bytes=$startByte-$endByte' : 'bytes=$startByte-';

    if (entry.useCurl && Platform.isWindows) {
      Process? proc;
      StreamSubscription<List<int>>? outSub;
      StreamController<List<int>>? bodyCtrl;
      try {
        final parsed = Uri.parse(entry.url);
        final host = parsed.host;
        final port = parsed.hasPort ? parsed.port : (parsed.scheme == 'https' ? 443 : 80);
        final dohIp = await DohResolver.resolveHost(host);
        final args = <String>[
          '-s',
          '-S',
          '-i',
          '-L',
          '--no-buffer',
          '--connect-timeout',
          '12',
          if (dohIp != null && dohIp.isNotEmpty) ...['--resolve', _formatCurlResolve(host, port, dohIp)],
          '-H',
          'Range: $rangeStr',
          '-H',
          'Accept-Encoding: identity',
        ];
        entry.headers.forEach((k, v) {
          if (k.toLowerCase() == 'user-agent') {
            args.addAll(['-A', v]);
          } else {
            args.addAll(['-H', '$k: $v']);
          }
        });
        args.add(entry.url);

        proc = await Process.start('curl.exe', args);
        unawaited(proc.stderr.drain<void>().catchError((_) {}));
        unawaited(req.response.done.whenComplete(() {
          try {
            outSub?.cancel();
          } catch (_) {}
          try {
            proc?.kill();
          } catch (_) {}
        }).catchError((_) {}));

        final ready = Completer<bool>();
        final hdrBuf = <int>[];
        bool hdrParsed = false;

        bodyCtrl = StreamController<List<int>>(
          onPause: () => outSub?.pause(),
          onResume: () => outSub?.resume(),
          onCancel: () {
            try {
              outSub?.cancel();
            } catch (_) {}
            try {
              proc?.kill();
            } catch (_) {}
          },
        );

        outSub = proc.stdout.listen(
          (List<int> chunk) {
            if (!hdrParsed) {
              hdrBuf.addAll(chunk);
              while (!hdrParsed) {
                final endIdx = _findHeaderEnd(hdrBuf);
                if (endIdx == -1) {
                  if (hdrBuf.length > 65536) {
                    if (!ready.isCompleted) ready.complete(false);
                    bodyCtrl?.close();
                  }
                  return;
                }
                final hdrText = latin1.decode(hdrBuf.sublist(0, endIdx));
                final rest = hdrBuf.sublist(endIdx);
                hdrBuf
                  ..clear()
                  ..addAll(rest);
                final lines = hdrText.trim().split(RegExp(r'\r?\n'));
                int st = 0;
                if (lines.isNotEmpty) {
                  final m = RegExp(r'^HTTP/\S+\s+(\d{3})').firstMatch(lines.first.trim());
                  if (m != null) st = int.tryParse(m.group(1) ?? '0') ?? 0;
                }
                if (st == 100 || (st >= 300 && st < 400)) continue;
                hdrParsed = true;
                if (st != 206) {
                  if (!ready.isCompleted) ready.complete(false);
                  bodyCtrl?.close();
                  return;
                }
                outSub?.pause();
                if (hdrBuf.isNotEmpty) {
                  bodyCtrl?.add(Uint8List.fromList(hdrBuf));
                  hdrBuf.clear();
                }
                if (!ready.isCompleted) ready.complete(true);
                return;
              }
            } else if (bodyCtrl != null && !bodyCtrl.isClosed) {
              bodyCtrl.add(chunk);
            }
          },
          onError: (_) {
            if (!ready.isCompleted) ready.complete(false);
            if (bodyCtrl != null && !bodyCtrl.isClosed) bodyCtrl.close();
          },
          onDone: () {
            if (!ready.isCompleted) ready.complete(hdrParsed);
            if (bodyCtrl != null && !bodyCtrl.isClosed) bodyCtrl.close();
          },
          cancelOnError: true,
        );

        final ok = await ready.future.timeout(const Duration(seconds: 15), onTimeout: () => false);
        if (ok) {
          outSub.resume();
          await req.response.addStream(bodyCtrl.stream);
        }
      } catch (_) {
      } finally {
        try {
          await outSub?.cancel();
        } catch (_) {}
        try {
          if (bodyCtrl != null && !bodyCtrl.isClosed) await bodyCtrl.close();
        } catch (_) {}
        try {
          proc?.kill();
        } catch (_) {}
      }
      return;
    }

    // Dart DoH HttpClient continuation
    final client = DohResolver.createHttpClient(
      timeout: const Duration(seconds: 15),
      autoUncompress: false,
      sniSplit: entry.sniSplit,
    );
    try {
      String currentUrl = entry.url;
      HttpClientResponse? res;
      for (int hop = 0; hop < 6; hop++) {
        final r = await client.getUrl(Uri.parse(currentUrl)).timeout(const Duration(seconds: 15));
        r.followRedirects = false;
        entry.headers.forEach((k, v) => r.headers.set(k, v));
        r.headers.set(HttpHeaders.rangeHeader, rangeStr);
        r.headers.set('Accept-Encoding', 'identity');
        final resp = await r.close().timeout(const Duration(seconds: 20));
        final code = resp.statusCode;
        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
          final loc = resp.headers.value(HttpHeaders.locationHeader) ?? '';
          try {
            await resp.drain<void>().timeout(const Duration(milliseconds: 600));
          } catch (_) {}
          if (loc.isEmpty) {
            res = resp;
            break;
          }
          currentUrl = Uri.parse(currentUrl).resolve(loc.trim()).toString();
          continue;
        }
        res = resp;
        break;
      }
      if (res != null && res.statusCode == 206) {
        unawaited(req.response.done.whenComplete(() {
          try {
            client.close(force: true);
          } catch (_) {}
        }).catchError((_) {}));
        await req.response.addStream(res);
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> _tryServeFromPreloadCache(HttpRequest req, _BridgeEntry entry) async {
    final cached = _preloadCache[entry.url];
    if (cached == null || !cached.isFresh || cached.totalLength <= 0) {
      return false;
    }
    final int total = cached.totalLength;
    final method = req.method == 'HEAD' ? 'HEAD' : 'GET';

    if (method == 'HEAD') {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.chunkedTransferEncoding = false;
      req.response.headers.set(HttpHeaders.contentLengthHeader, '$total');
      req.response.headers.set('accept-ranges', 'bytes');
      req.response.headers.set('content-type', cached.contentType);
      await req.response.close();
      return true;
    }

    final rangeHdr = req.headers.value(HttpHeaders.rangeHeader);
    int start = 0;
    int reqEnd = total - 1;
    bool hasRange = false;
    bool hasExplicitEnd = false;

    if (rangeHdr != null && rangeHdr.trim().isNotEmpty) {
      final m = RegExp(r'bytes=(\d*)-(\d*)', caseSensitive: false).firstMatch(rangeHdr);
      if (m == null) return false;
      final sStr = m.group(1) ?? '';
      final eStr = m.group(2) ?? '';
      hasRange = true;
      if (sStr.isEmpty && eStr.isNotEmpty) {
        final suffix = int.tryParse(eStr) ?? 0;
        if (suffix <= 0) return false;
        start = max(0, total - suffix);
        reqEnd = total - 1;
        hasExplicitEnd = true;
      } else {
        start = int.tryParse(sStr) ?? 0;
        if (eStr.isNotEmpty) {
          reqEnd = min(total - 1, int.tryParse(eStr) ?? (total - 1));
          hasExplicitEnd = true;
        }
      }
      if (start < 0 || start >= total || reqEnd < start) return false;
    }

    final int headLen = cached.headBytes.length;

    // 1. 100% RAM Hit in Head Cache (0ms!)
    if (start < headLen && reqEnd < headLen) {
      final slice = Uint8List.sublistView(cached.headBytes, start, reqEnd + 1);
      req.response.statusCode = hasRange ? HttpStatus.partialContent : HttpStatus.ok;
      req.response.bufferOutput = false;
      req.response.contentLength = slice.length;
      req.response.headers.chunkedTransferEncoding = false;
      req.response.headers.set('accept-ranges', 'bytes');
      req.response.headers.set('content-type', cached.contentType);
      if (hasRange) req.response.headers.set('content-range', 'bytes $start-$reqEnd/$total');
      req.response.add(slice);
      await req.response.close();
      return true;
    }

    // 2. 100% RAM Hit in Tail Cache (MKV Cues / MP4 moov -> 0ms instant seek!)
    final tail = cached.tailBytes;
    if (tail != null && start >= cached.tailStart && reqEnd < total) {
      final relStart = start - cached.tailStart;
      final relEnd = reqEnd - cached.tailStart;
      if (relStart >= 0 && relEnd < tail.length) {
        final slice = Uint8List.sublistView(tail, relStart, relEnd + 1);
        req.response.statusCode = hasRange ? HttpStatus.partialContent : HttpStatus.ok;
        req.response.bufferOutput = false;
        req.response.contentLength = slice.length;
        req.response.headers.chunkedTransferEncoding = false;
        req.response.headers.set('accept-ranges', 'bytes');
        req.response.headers.set('content-type', cached.contentType);
        if (hasRange) req.response.headers.set('content-range', 'bytes $start-$reqEnd/$total');
        req.response.add(slice);
        await req.response.close();
        return true;
      }
    }

    // 3. Starts in Head Cache & extends past it -> instant 0ms burst of cached head, then seamless upstream!
    if (start < headLen && reqEnd >= headLen) {
      bool clientClosed = false;
      unawaited(req.response.done.whenComplete(() => clientClosed = true).catchError((_) => clientClosed = true));
      try {
        final totalSend = reqEnd - start + 1;
        req.response.statusCode = hasRange ? HttpStatus.partialContent : HttpStatus.ok;
        req.response.bufferOutput = false;
        req.response.contentLength = totalSend;
        req.response.headers.chunkedTransferEncoding = false;
        req.response.headers.set('accept-ranges', 'bytes');
        req.response.headers.set('content-type', cached.contentType);
        if (hasRange) req.response.headers.set('content-range', 'bytes $start-$reqEnd/$total');

        // Stream head in 256 KB slices so mpv probe disconnects stop immediately without spawning upstream!
        int pos = start;
        while (pos < headLen && !clientClosed) {
          final nextEnd = min(headLen, pos + 262144);
          req.response.add(Uint8List.sublistView(cached.headBytes, pos, nextEnd));
          await req.response.flush();
          pos = nextEnd;
        }
        if (!clientClosed && headLen <= reqEnd) {
          await _pipeContinuation(req, entry, headLen, hasExplicitEnd ? reqEnd : null);
        }
        await req.response.close();
      } catch (_) {
        try {
          await req.response.close();
        } catch (_) {}
      }
      return true;
    }

    return false;
  }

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
  }

  static String _formatCurlResolve(String host, int port, String ip) {
    final safeIp = ip.contains(':') && !ip.startsWith('[') ? '[$ip]' : ip;
    return '$host:$port:$safeIp';
  }

  Future<void> _handleWithWindowsCurl(HttpRequest req, _BridgeEntry entry) async {
    Process? proc;
    StreamSubscription<List<int>>? outSub;
    StreamController<List<int>>? bodyCtrl;
    bool headersSent = false;
    try {
      final parsed = Uri.parse(entry.url);
      final host = parsed.host;
      final port = parsed.hasPort ? parsed.port : (parsed.scheme == 'https' ? 443 : 80);
      final dohIp = await DohResolver.resolveHost(host);
      final method = req.method == 'HEAD' ? 'HEAD' : 'GET';
      final range = req.headers.value(HttpHeaders.rangeHeader);

      final args = <String>[
        '-s',
        '-S',
        '-i',
        '-L',
        '--no-buffer',
        '--connect-timeout',
        '12',
        if (dohIp != null && dohIp.isNotEmpty) ...['--resolve', _formatCurlResolve(host, port, dohIp)],
        if (method == 'HEAD') '-I',
        if (range != null && range.isNotEmpty) ...['-H', 'Range: $range'],
        '-H',
        'Accept-Encoding: identity',
      ];
      entry.headers.forEach((k, v) {
        if (k.toLowerCase() == 'user-agent') {
          args.addAll(['-A', v]);
        } else {
          args.addAll(['-H', '$k: $v']);
        }
      });
      args.add(entry.url);

      proc = await Process.start('curl.exe', args);
      unawaited(proc.stderr.drain<void>().catchError((_) {}));

      // Kill curl immediately if mpv aborts/closes this Range connection (prevents RAM & process buildup!)
      unawaited(req.response.done.whenComplete(() {
        try {
          outSub?.cancel();
        } catch (_) {}
        try {
          proc?.kill();
        } catch (_) {}
      }).catchError((_) {}));

      final headersReady = Completer<bool>();
      final headerBuf = <int>[];

      // True backpressure pipe: addStream() pauses/resumes stdoutSub automatically so RAM stays < 2 MB!
      bodyCtrl = StreamController<List<int>>(
        onPause: () => outSub?.pause(),
        onResume: () => outSub?.resume(),
        onCancel: () {
          try {
            outSub?.cancel();
          } catch (_) {}
          try {
            proc?.kill();
          } catch (_) {}
        },
      );

      outSub = proc.stdout.listen(
        (List<int> chunk) {
          if (!headersSent) {
            headerBuf.addAll(chunk);
            while (!headersSent) {
              final endIdx = _findHeaderEnd(headerBuf);
              if (endIdx == -1) {
                if (headerBuf.length > 65536) {
                  if (!headersReady.isCompleted) headersReady.complete(false);
                  try {
                    outSub?.cancel();
                  } catch (_) {}
                  bodyCtrl?.close();
                }
                return;
              }
              final hdrText = latin1.decode(headerBuf.sublist(0, endIdx));
              final rest = headerBuf.sublist(endIdx);
              headerBuf
                ..clear()
                ..addAll(rest);

              final hdrLines = hdrText.trim().split(RegExp(r'\r?\n'));
              int statusCode = 200;
              if (hdrLines.isNotEmpty) {
                final m = RegExp(r'^HTTP/\S+\s+(\d{3})').firstMatch(hdrLines.first.trim());
                if (m != null) statusCode = int.tryParse(m.group(1) ?? '200') ?? 200;
              }

              // Skip intermediate 100 Continue or 3xx redirect header blocks from curl -i -L
              if (statusCode == 100 || (statusCode >= 300 && statusCode < 400)) {
                continue;
              }

              req.response.statusCode = statusCode;
              req.response.bufferOutput = false;
              int cl = -1;
              for (int i = 1; i < hdrLines.length; i++) {
                final idx = hdrLines[i].indexOf(':');
                if (idx <= 0) continue;
                final k = hdrLines[i].substring(0, idx).trim().toLowerCase();
                final v = hdrLines[i].substring(idx + 1).trim();
                if (k == 'content-length') {
                  cl = int.tryParse(v) ?? -1;
                } else if (k == 'content-type' || k == 'content-range' || k == 'accept-ranges' || k == 'etag') {
                  if (v.isNotEmpty) req.response.headers.set(k, v);
                }
              }
              if (req.response.headers.value('accept-ranges') == null) {
                req.response.headers.set('accept-ranges', 'bytes');
              }

              headersSent = true;
              if (method == 'HEAD') {
                req.response.headers.chunkedTransferEncoding = false;
                if (cl >= 0) req.response.headers.set(HttpHeaders.contentLengthHeader, '$cl');
                if (!headersReady.isCompleted) headersReady.complete(true);
                try {
                  outSub?.cancel();
                } catch (_) {}
                bodyCtrl?.close();
                return;
              } else {
                if (cl >= 0) {
                  req.response.contentLength = cl;
                  req.response.headers.chunkedTransferEncoding = false;
                }
                // Pause stdout until addStream() attaches so zero bytes accumulate unthrottled!
                outSub?.pause();
                if (headerBuf.isNotEmpty) {
                  bodyCtrl?.add(Uint8List.fromList(headerBuf));
                  headerBuf.clear();
                }
                if (!headersReady.isCompleted) headersReady.complete(true);
                return;
              }
            }
          } else {
            if (bodyCtrl != null && !bodyCtrl.isClosed) {
              bodyCtrl.add(chunk);
            }
          }
        },
        onError: (Object e) {
          if (!headersReady.isCompleted) headersReady.complete(false);
          if (bodyCtrl != null && !bodyCtrl.isClosed) {
            bodyCtrl.addError(e);
            bodyCtrl.close();
          }
        },
        onDone: () {
          if (!headersReady.isCompleted) headersReady.complete(headersSent);
          if (bodyCtrl != null && !bodyCtrl.isClosed) {
            bodyCtrl.close();
          }
        },
        cancelOnError: true,
      );

      final ok = await headersReady.future.timeout(const Duration(seconds: 15), onTimeout: () => false);
      if (!ok || !headersSent) {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
        return;
      }

      if (method == 'HEAD') {
        await req.response.close();
      } else {
        outSub.resume();
        await req.response.addStream(bodyCtrl.stream);
        await req.response.close();
      }
    } catch (_) {
      try {
        if (!headersSent) req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
    } finally {
      try {
        await outSub?.cancel();
      } catch (_) {}
      try {
        if (bodyCtrl != null && !bodyCtrl.isClosed) {
          await bodyCtrl.close();
        }
      } catch (_) {}
      try {
        proc?.kill();
      } catch (_) {}
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final path = req.uri.path;
    if (!path.startsWith('/s/')) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final token = path.substring(3);
    final entry = _routes[token];
    if (entry == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    if (await _tryServeFromPreloadCache(req, entry)) {
      return;
    }

    if (entry.useCurl && Platform.isWindows) {
      await _handleWithWindowsCurl(req, entry);
      return;
    }

    final client = DohResolver.createHttpClient(
      timeout: const Duration(seconds: 15),
      autoUncompress: false,
      sniSplit: entry.sniSplit,
    );
    bool headersSent = false;
    try {
      final method = req.method == 'HEAD' ? 'HEAD' : 'GET';
      final range = req.headers.value(HttpHeaders.rangeHeader);
      String currentUrl = entry.url;
      HttpClientResponse? upstreamRes;

      for (int hop = 0; hop < 6; hop++) {
        final upstreamReq = await client
            .openUrl(method, Uri.parse(currentUrl))
            .timeout(const Duration(seconds: 15));
        upstreamReq.followRedirects = false;
        entry.headers.forEach((k, v) => upstreamReq.headers.set(k, v));
        if (range != null && range.isNotEmpty) {
          upstreamReq.headers.set(HttpHeaders.rangeHeader, range);
        }
        upstreamReq.headers.set('Accept-Encoding', 'identity');
        final res = await upstreamReq.close().timeout(const Duration(seconds: 20));
        final code = res.statusCode;
        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
          final loc = res.headers.value(HttpHeaders.locationHeader) ?? '';
          try {
            await res.drain<void>().timeout(const Duration(milliseconds: 800));
          } catch (_) {}
          if (loc.isEmpty) {
            upstreamRes = res;
            break;
          }
          currentUrl = Uri.parse(currentUrl).resolve(loc.trim()).toString();
          continue;
        }
        upstreamRes = res;
        break;
      }

      if (upstreamRes == null) {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
        return;
      }

      req.response.statusCode = upstreamRes.statusCode;
      req.response.bufferOutput = false;

      for (final h in const [
        'content-type',
        'content-range',
        'accept-ranges',
        'etag',
      ]) {
        final val = upstreamRes.headers.value(h);
        if (val != null && val.isNotEmpty) {
          req.response.headers.set(h, val);
        }
      }
      if (req.response.headers.value('accept-ranges') == null) {
        req.response.headers.set('accept-ranges', 'bytes');
      }

      final clStr = upstreamRes.headers.value(HttpHeaders.contentLengthHeader);
      final cl = int.tryParse(clStr ?? '') ?? upstreamRes.contentLength;
      if (method == 'HEAD') {
        req.response.headers.chunkedTransferEncoding = false;
        if (cl >= 0) {
          req.response.headers.set(HttpHeaders.contentLengthHeader, '$cl');
        }
        headersSent = true;
        try {
          await upstreamRes.drain<void>();
        } catch (_) {}
        await req.response.close();
      } else {
        if (cl >= 0) {
          req.response.contentLength = cl;
          req.response.headers.chunkedTransferEncoding = false;
        }
        headersSent = true;
        unawaited(req.response.done.whenComplete(() {
          try {
            client.close(force: true);
          } catch (_) {}
        }).catchError((_) {}));
        await req.response.addStream(upstreamRes);
        await req.response.close();
      }
    } catch (_) {
      try {
        if (!headersSent) {
          req.response.statusCode = HttpStatus.badGateway;
        }
        await req.response.close();
      } catch (_) {}
    } finally {
      client.close(force: true);
    }
  }
}

// ================= STREAM ENGINE & OFFLINE VAULT =================

class StreamTarget {
  final String url;
  final Map<String, String> headers;
  final String modeLabel;
  final bool sniSplit;
  final bool useCurl;
  StreamTarget(
    this.url,
    this.headers,
    this.modeLabel, {
    this.sniSplit = false,
    this.useCurl = false,
  });
}

// ================= HIDDEN ANDROID WEBVIEW CLOUDFLARE BYPASS =================

class BuzzWebViewResult {
  final String url;
  final String cookie;
  final String userAgent;
  final String referer;

  const BuzzWebViewResult({
    required this.url,
    required this.cookie,
    required this.userAgent,
    required this.referer,
  });
}

class BuzzWebViewResolver extends ChangeNotifier {
  static final BuzzWebViewResolver instance = BuzzWebViewResolver._();
  BuzzWebViewResolver._();

  WebViewController? _controller;
  Completer<BuzzWebViewResult?>? _activeCompleter;
  String _activeBzId = '';
  Timer? _pollTimer;
  Timer? _timeoutTimer;
  Future<void> _queue = Future<void>.value();

  String cachedCookie = '';
  String cachedUa = '';
  int cookieSavedAtMs = 0;

  WebViewController? get controller => _controller;
  bool get isBusy => _activeCompleter != null && !_activeCompleter!.isCompleted;
  bool get hasFreshCookie =>
      cachedCookie.isNotEmpty &&
      DateTime.now().millisecondsSinceEpoch - cookieSavedAtMs < 25 * 60 * 1000;

  Future<void> loadCachedCookie() async {
    try {
      final p = await SharedPreferences.getInstance();
      final ts = p.getInt('buzz_cf_ts') ?? 0;
      final ck = p.getString('buzz_cf_cookie') ?? '';
      final ua = p.getString('buzz_cf_ua') ?? '';
      if (ck.isNotEmpty && DateTime.now().millisecondsSinceEpoch - ts < 25 * 60 * 1000) {
        cachedCookie = ck;
        cachedUa = ua;
        cookieSavedAtMs = ts;
      }
    } catch (_) {}
  }

  void _saveCachedCookieAsync() {
    final ck = cachedCookie;
    final ua = cachedUa;
    final ts = cookieSavedAtMs;
    unawaited(() async {
      try {
        final p = await SharedPreferences.getInstance();
        await p.setString('buzz_cf_cookie', ck);
        await p.setString('buzz_cf_ua', ua);
        await p.setInt('buzz_cf_ts', ts);
      } catch (_) {}
    }());
  }

  void _ensureController() {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    if (_controller != null) return;
    final ctrl = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..addJavaScriptChannel(
        'BuzzBridge',
        onMessageReceived: (JavaScriptMessage msg) {
          _handleBridgeMessage(msg.message);
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (NavigationRequest req) {
            final u = req.url.toLowerCase();
            if (u == 'about:blank' ||
                u.contains('buzzheavier.com') ||
                u.contains('bzzhr.co') ||
                u.contains('bzzhr.to') ||
                u.contains('fuckingfast.net') ||
                u.contains('trashbytes.net') ||
                u.contains('cloudflare.com')) {
              return NavigationDecision.navigate;
            }
            // Block popup/ad redirects from hijacking the hidden WebView
            return req.isMainFrame ? NavigationDecision.prevent : NavigationDecision.navigate;
          },
          onPageFinished: (String url) {
            if (_activeBzId.isNotEmpty && url != 'about:blank') {
              _injectProbe(_activeBzId);
            }
          },
        ),
      );
    _controller = ctrl;
    notifyListeners();
  }

  void _handleBridgeMessage(String raw) {
    final comp = _activeCompleter;
    if (comp == null || comp.isCompleted) return;
    try {
      final data = toMapSafe(jsonDecode(raw));
      if (data['ok'] != true) return;
      final resolvedUrl = toStrSafe(data['url']).trim();
      if (resolvedUrl.isEmpty || HybridEngine.isInvalidBuzzRedirect(resolvedUrl, _activeBzId)) {
        return;
      }
      final cookie = toStrSafe(data['cookie']).trim();
      final ua = toStrSafe(data['ua']).trim();
      final referer = toStrSafe(data['referer']).trim();
      if (cookie.isNotEmpty) {
        cachedCookie = cookie;
        cookieSavedAtMs = DateTime.now().millisecondsSinceEpoch;
        if (ua.isNotEmpty) cachedUa = ua;
        _saveCachedCookieAsync();
      } else if (ua.isNotEmpty) {
        cachedUa = ua;
      }
      _finishActive(BuzzWebViewResult(
        url: resolvedUrl,
        cookie: cookie,
        userAgent: ua,
        referer: referer,
      ));
    } catch (_) {}
  }

  void _finishActive(BuzzWebViewResult? result) {
    _pollTimer?.cancel();
    _pollTimer = null;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    final comp = _activeCompleter;
    _activeCompleter = null;
    _activeBzId = '';
    if (comp != null && !comp.isCompleted) {
      comp.complete(result);
    }
    try {
      _controller?.loadRequest(Uri.parse('about:blank'));
    } catch (_) {}
  }

  void _injectProbe(String bzId) {
    final ctrl = _controller;
    if (ctrl == null || _activeCompleter == null || _activeCompleter!.isCompleted) return;
    final safeId = bzId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    final js = r'''
(async function() {
  try {
    if (window.__cvBusy || window.__cvDone) return;
    var title = (document.title || '').toLowerCase();
    var bodyText = (document.body ? (document.body.innerText || '') : '').toLowerCase();
    if (title.indexOf('just a moment') !== -1 ||
        title.indexOf('attention required') !== -1 ||
        bodyText.indexOf('checking your browser') !== -1 ||
        bodyText.indexOf('verify you are human') !== -1 ||
        document.querySelector('#challenge-running, #challenge-stage, .cf-turnstile')) {
      return;
    }

    var bzId = '__BZ_ID__';
    var el = document.querySelector('[hx-get*="download"], a[href*="/download"], a.link-button[hx-get], button[hx-get]');
    var dlPath = '';
    if (el) {
      dlPath = el.getAttribute('hx-get') || el.getAttribute('href') || '';
    }
    if (!dlPath) {
      if (!document.body || (document.body.innerHTML || '').length < 100) return;
      dlPath = '/' + bzId + '/download';
    }

    window.__cvBusy = true;
    var dlUrl = dlPath.trim();
    if (dlUrl.startsWith('//')) dlUrl = 'https:' + dlUrl;
    else if (dlUrl.startsWith('/')) dlUrl = location.origin + dlUrl;

    var resp = await fetch(dlUrl, {
      method: 'GET',
      credentials: 'include',
      redirect: 'manual',
      headers: {
        'hx-request': 'true',
        'hx-current-url': location.href,
        'X-Requested-With': 'XMLHttpRequest'
      }
    });

    if (resp.type === 'opaqueredirect') {
      window.__cvDone = true;
      BuzzBridge.postMessage(JSON.stringify({
        ok: true,
        url: dlUrl,
        cookie: document.cookie || '',
        ua: navigator.userAgent || '',
        referer: location.href
      }));
      return;
    }

    var redir = resp.headers.get('hx-redirect') ||
                resp.headers.get('HX-Redirect') ||
                resp.headers.get('hx-location') ||
                resp.headers.get('location') || '';
    if (!redir && (resp.status === 200 || resp.status === 201)) {
      var txt = await resp.text();
      var m = txt.match(/href=["']([^"']+)["']/i);
      if (m && m[1]) redir = m[1];
    }

    if (redir) {
      redir = redir.trim();
      if (redir.startsWith('//')) redir = 'https:' + redir;
      else if (redir.startsWith('/')) redir = location.origin + redir;

      var cleanRedir = redir.split('?')[0].replace(/\/+$/, '').toLowerCase();
      var cleanPage = location.href.split('?')[0].replace(/\/+$/, '').toLowerCase();
      var isSelf = (cleanRedir === cleanPage) ||
                   (cleanRedir.endsWith('/' + bzId.toLowerCase()) && cleanRedir.indexOf('buzzheavier.com/' + bzId.toLowerCase()) !== -1);

      if (!isSelf && (redir.startsWith('http://') || redir.startsWith('https://'))) {
        window.__cvDone = true;
        BuzzBridge.postMessage(JSON.stringify({
          ok: true,
          url: redir,
          cookie: document.cookie || '',
          ua: navigator.userAgent || '',
          referer: location.href
        }));
        return;
      }
    }
    window.__cvBusy = false;
  } catch (e) {
    window.__cvBusy = false;
  }
})();
'''.replaceAll('__BZ_ID__', safeId);
    ctrl.runJavaScript(js).catchError((_) {});
  }

  Future<BuzzWebViewResult?> resolve(String bzId) {
    final completer = Completer<BuzzWebViewResult?>();
    _queue = _queue.then((_) async {
      // If an earlier queued call just obtained a fresh cf_clearance cookie, skip WebView!
      if (hasFreshCookie) {
        final fastUrl = await HybridEngine._tryFastHttpWithCachedCookie(bzId);
        if (fastUrl != null && fastUrl.isNotEmpty) {
          if (!completer.isCompleted) {
            completer.complete(BuzzWebViewResult(
              url: fastUrl,
              cookie: cachedCookie,
              userAgent: cachedUa,
              referer: 'https://buzzheavier.com/$bzId',
            ));
          }
          return;
        }
      }
      final res = await _runSingleResolve(bzId);
      if (!completer.isCompleted) completer.complete(res);
    }).catchError((_) {
      if (!completer.isCompleted) completer.complete(null);
    });
    return completer.future;
  }

  Future<BuzzWebViewResult?> _runSingleResolve(String bzId) async {
    _ensureController();
    // Give Flutter one frame to mount the hidden WebViewWidget if it was just created
    await Future<void>.delayed(const Duration(milliseconds: 80));

    // Try bzzhr.co FIRST (official mirror rarely blocked by Jio/Airtel System DNS!), then buzzheavier.com
    for (final host in const ['bzzhr.co', 'buzzheavier.com']) {
      final comp = Completer<BuzzWebViewResult?>();
      _activeCompleter = comp;
      _activeBzId = bzId;

      final pageUrl = 'https://$host/$bzId';
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(const Duration(milliseconds: 350), (_) {
        _injectProbe(bzId);
      });
      _timeoutTimer?.cancel();
      _timeoutTimer = Timer(const Duration(seconds: 9), () {
        _finishActive(null);
      });

      try {
        await _controller!.loadRequest(Uri.parse(pageUrl));
      } catch (_) {
        _finishActive(null);
      }

      final res = await comp.future;
      if (res != null && res.url.isNotEmpty) return res;
    }
    return null;
  }
}

class BuzzWebViewHost extends StatefulWidget {
  final Widget child;
  const BuzzWebViewHost({super.key, required this.child});

  @override
  State<BuzzWebViewHost> createState() => _BuzzWebViewHostState();
}

class _BuzzWebViewHostState extends State<BuzzWebViewHost> {
  @override
  void initState() {
    super.initState();
    BuzzWebViewResolver.instance.addListener(_onChanged);
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    BuzzWebViewResolver.instance.removeListener(_onChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isAndroid && !Platform.isIOS) return widget.child;
    final ctrl = BuzzWebViewResolver.instance.controller;
    if (ctrl == null) return widget.child;
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned(
          left: 0,
          top: 0,
          width: 360,
          height: 640,
          child: ExcludeFocus(
            excluding: true,
            child: IgnorePointer(
              child: Opacity(
                opacity: 0.01,
                child: WebViewWidget(controller: ctrl),
              ),
            ),
          ),
        ),
        Positioned.fill(child: widget.child),
      ],
    );
  }
}

class HybridEngine {
  static const String _ua =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';
  static const String _desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  static const List<String> _buzzMirrors = ['bzzhr.co', 'buzzheavier.com', 'fuckingfast.net'];
  static const MethodChannel _nativeProbe = MethodChannel('cinevault/media3_probe');
  static Future<void> _winCdpQueue = Future<void>.value();
  static bool _winPreferCurlCdn = false;
  static String lastDiag = '';

  static bool isBuzzheavierUrl(String url) {
    final low = url.toLowerCase();
    return low.contains('buzzheavier.com/') ||
        low.contains('bzzhr.co/') ||
        low.contains('bzzhr.to/') ||
        low.contains('fuckingfast.net/') ||
        low.contains('trashbytes.net/') ||
        low.startsWith('bz://');
  }

  static String extractBuzzId(String url) {
    if (url.startsWith('bz://')) {
      return url.substring(5).split('/').first.split('?').first.trim();
    }
    final m = RegExp(
      r'(?:buzzheavier\.com|bzzhr\.co|bzzhr\.to|fuckingfast\.net|trashbytes\.net)/(?:f/)?([a-zA-Z0-9_-]+)',
      caseSensitive: false,
    ).firstMatch(url);
    return m?.group(1) ?? '';
  }

  static bool isInvalidBuzzRedirect(String redirectUrl, String bzId) {
    final u = redirectUrl.trim();
    if (u.isEmpty || (!u.startsWith('http://') && !u.startsWith('https://'))) {
      return true;
    }
    final parsed = Uri.tryParse(u);
    if (parsed == null) return true;
    final host = parsed.host.toLowerCase();
    final path = parsed.path.replaceAll(RegExp(r'/+$'), '').toLowerCase();
    if (host == 'buzzheavier.com' ||
        host == 'www.buzzheavier.com' ||
        host == 'bzzhr.co' ||
        host == 'bzzhr.to' ||
        host == 'fuckingfast.net') {
      if (path.isEmpty ||
          path == '/${bzId.toLowerCase()}' ||
          path == '/f/${bzId.toLowerCase()}' ||
          path == '/login' ||
          path == '/register' ||
          path == '/terms' ||
          path == '/privacy' ||
          path == '/dmca' ||
          path == '/faq') {
        return true;
      }
    }
    return false;
  }

  static String? _extractRedirectFromRaw(String? raw, String bzId, String baseHost) {
    if (raw == null || raw.trim().isEmpty) return null;
    var r = raw.trim();
    if (r.startsWith('//')) {
      r = 'https:$r';
    } else if (r.startsWith('/')) {
      r = 'https://$baseHost$r';
    }
    return isInvalidBuzzRedirect(r, bzId) ? null : r;
  }

  // Android Native OkHttp Multi-DoH + TLS ClientHello SNI-Split resolver (100% OS-DNS-free!)
  static Future<StreamTarget?> _tryAndroidNativeOkHttpResolve(String bzId) async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _nativeProbe.invokeMethod<dynamic>('resolveBuzzDirect', {
        'bzId': bzId,
        'userAgent': _ua,
      }).timeout(const Duration(seconds: 22));
      final data = toMapSafe(raw);
      if (data['ok'] != true) return null;
      final url = toStrSafe(data['url']).trim();
      if (url.isEmpty) return null;
      final referer = toStrSafe(data['referer'], 'https://bzzhr.co/$bzId');
      final cookie = toStrSafe(data['cookie']).trim();
      final ua = toStrSafe(data['ua'], _ua);
      final sniSplit = data['sniSplit'] == true;
      return StreamTarget(
        url,
        {
          'User-Agent': ua,
          'Referer': referer,
          if (cookie.isNotEmpty) 'Cookie': cookie,
        },
        'BUZZ DIRECT',
        sniSplit: sniSplit,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _tryFastHttpWithCachedCookie(String bzId) async {
    final resolver = BuzzWebViewResolver.instance;
    if (!resolver.hasFreshCookie) return null;

    final ua = resolver.cachedUa.isNotEmpty ? resolver.cachedUa : (Platform.isWindows ? _desktopUa : _ua);
    final cookie = resolver.cachedCookie;

    for (final host in const ['bzzhr.co', 'buzzheavier.com']) {
      final pageUrl = 'https://$host/$bzId';
      final client = DohResolver.createHttpClient(timeout: const Duration(seconds: 6));
      try {
        final pageReq = await client.getUrl(Uri.parse(pageUrl));
        pageReq.headers.set('User-Agent', ua);
        pageReq.headers.set('Cookie', cookie);
        final pageRes = await pageReq.close().timeout(const Duration(seconds: 6));
        if (pageRes.statusCode != 200) {
          try {
            await pageRes.drain<void>().timeout(const Duration(seconds: 1));
          } catch (_) {}
          continue;
        }
        final html = await pageRes.transform(utf8.decoder).join().timeout(const Duration(seconds: 4));
        if (html.toLowerCase().contains('just a moment') || html.toLowerCase().contains('cf-challenge')) {
          continue;
        }

        String dlPath = '/$bzId/download';
        final hxMatch = RegExp('''hx-get=["']([^"']*download[^"']*)["']''', caseSensitive: false).firstMatch(html);
        if (hxMatch != null && (hxMatch.group(1) ?? '').isNotEmpty) {
          dlPath = hxMatch.group(1)!;
        }
        String dlUrl = dlPath.trim();
        if (dlUrl.startsWith('//')) {
          dlUrl = 'https:$dlUrl';
        } else if (dlUrl.startsWith('/')) {
          dlUrl = 'https://$host$dlUrl';
        }

        final dlReq = await client.getUrl(Uri.parse(dlUrl));
        dlReq.followRedirects = false;
        dlReq.headers.set('User-Agent', ua);
        dlReq.headers.set('Cookie', cookie);
        dlReq.headers.set('Referer', pageUrl);
        dlReq.headers.set('HX-Request', 'true');
        dlReq.headers.set('HX-Current-URL', pageUrl);
        final dlRes = await dlReq.close().timeout(const Duration(seconds: 6));
        String body = '';
        try {
          body = await dlRes.transform(utf8.decoder).join().timeout(const Duration(seconds: 2));
        } catch (_) {}

        String? redirect = dlRes.headers.value('hx-redirect') ??
            dlRes.headers.value('hx-location') ??
            dlRes.headers.value('location');
        if ((redirect == null || redirect.trim().isEmpty) && body.isNotEmpty) {
          final hrefMatch = RegExp('''href=["']([^"']+)["']''', caseSensitive: false).firstMatch(body);
          if (hrefMatch != null) redirect = hrefMatch.group(1);
        }
        final clean = _extractRedirectFromRaw(redirect, bzId, host);
        if (clean != null) return clean;
      } catch (_) {
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  // Layer 1 (Dart Multi-DoH + Optional SNI-Split): Fast Direct HTMX /download + Page HTML fallback
  static Future<StreamTarget?> _tryDirectDohBuzzHttp(String bzId, {bool sniSplit = false}) async {
    final activeUa = Platform.isWindows ? _desktopUa : _ua;
    for (final host in _buzzMirrors) {
      final pageUrl = 'https://$host/$bzId';
      final directDlUrl = '$pageUrl/download';
      final client = DohResolver.createHttpClient(timeout: const Duration(seconds: 6), sniSplit: sniSplit);
      try {
        // Fast Shot A: Call /download directly with HX-Request headers
        try {
          final fastReq = await client.getUrl(Uri.parse(directDlUrl));
          fastReq.followRedirects = false;
          fastReq.headers.set('User-Agent', activeUa, preserveHeaderCase: true);
          fastReq.headers.set('Accept', '*/*', preserveHeaderCase: true);
          fastReq.headers.set('Referer', pageUrl, preserveHeaderCase: true);
          fastReq.headers.set('HX-Request', 'true', preserveHeaderCase: true);
          fastReq.headers.set('HX-Current-URL', pageUrl, preserveHeaderCase: true);
          final fastRes = await fastReq.close().timeout(const Duration(seconds: 5));
          final fastCookie = fastRes.cookies.map((c) => '${c.name}=${c.value}').join('; ');
          String fastBody = '';
          try {
            fastBody = await fastRes.transform(utf8.decoder).join().timeout(const Duration(seconds: 2));
          } catch (_) {}
          String? fastRedir = fastRes.headers.value('hx-redirect') ??
              fastRes.headers.value('hx-location') ??
              fastRes.headers.value('location');
          if ((fastRedir == null || fastRedir.trim().isEmpty) && fastBody.isNotEmpty) {
            final m = RegExp('''href=["']([^"']+)["']''', caseSensitive: false).firstMatch(fastBody);
            if (m != null) fastRedir = m.group(1);
          }
          final cleanFast = _extractRedirectFromRaw(fastRedir, bzId, host);
          if (cleanFast != null) {
            return StreamTarget(
              cleanFast,
              {
                'User-Agent': activeUa,
                'Referer': pageUrl,
                if (fastCookie.isNotEmpty) 'Cookie': fastCookie,
              },
              'BUZZ DIRECT',
              sniSplit: sniSplit,
            );
          }
        } catch (_) {}

        // Fast Shot B: Load file page first, extract cookies + exact hx-get path, then request /download
        final pageReq = await client.getUrl(Uri.parse(pageUrl));
        pageReq.headers.set('User-Agent', activeUa);
        pageReq.headers.set('Accept', 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8');
        pageReq.headers.set('Accept-Language', 'en-US,en;q=0.9');
        final pageRes = await pageReq.close().timeout(const Duration(seconds: 6));
        if (pageRes.statusCode != 200) {
          try {
            await pageRes.drain<void>().timeout(const Duration(seconds: 1));
          } catch (_) {}
          continue;
        }
        final cookieStr = pageRes.cookies.map((c) => '${c.name}=${c.value}').join('; ');
        final html = await pageRes.transform(utf8.decoder).join().timeout(const Duration(seconds: 4));
        final lowHtml = html.toLowerCase();
        if (lowHtml.contains('just a moment') || lowHtml.contains('cf-challenge') || lowHtml.contains('cf-turnstile')) {
          continue;
        }

        String dlPath = '/$bzId/download';
        final hxMatch = RegExp('''hx-get=["']([^"']*download[^"']*)["']''', caseSensitive: false).firstMatch(html);
        if (hxMatch != null && (hxMatch.group(1) ?? '').isNotEmpty) {
          dlPath = hxMatch.group(1)!;
        }
        String dlUrl = dlPath.trim();
        if (dlUrl.startsWith('//')) {
          dlUrl = 'https:$dlUrl';
        } else if (dlUrl.startsWith('/')) {
          dlUrl = 'https://$host$dlUrl';
        }

        final dlReq = await client.getUrl(Uri.parse(dlUrl));
        dlReq.followRedirects = false;
        dlReq.headers.set('User-Agent', activeUa);
        if (cookieStr.isNotEmpty) dlReq.headers.set('Cookie', cookieStr);
        dlReq.headers.set('Referer', pageUrl, preserveHeaderCase: true);
        dlReq.headers.set('HX-Request', 'true', preserveHeaderCase: true);
        dlReq.headers.set('HX-Current-URL', pageUrl, preserveHeaderCase: true);
        dlReq.headers.set('X-Requested-With', 'XMLHttpRequest', preserveHeaderCase: true);
        final dlRes = await dlReq.close().timeout(const Duration(seconds: 6));
        String body = '';
        try {
          body = await dlRes.transform(utf8.decoder).join().timeout(const Duration(seconds: 2));
        } catch (_) {}

        String? redirect = dlRes.headers.value('hx-redirect') ??
            dlRes.headers.value('hx-location') ??
            dlRes.headers.value('location');
        if ((redirect == null || redirect.trim().isEmpty) && body.isNotEmpty) {
          final hrefMatch = RegExp('''href=["']([^"']+)["']''', caseSensitive: false).firstMatch(body);
          if (hrefMatch != null) redirect = hrefMatch.group(1);
        }
        final clean = _extractRedirectFromRaw(redirect, bzId, host);
        if (clean != null) {
          return StreamTarget(
            clean,
            {
              'User-Agent': activeUa,
              'Referer': pageUrl,
              if (cookieStr.isNotEmpty) 'Cookie': cookieStr,
            },
            'BUZZ DIRECT',
            sniSplit: sniSplit,
          );
        }
      } catch (_) {
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  // Layer 1/2 (Windows): Built-in Windows System32 curl.exe (Microsoft Schannel TLS + HTTP/2 + DoH --resolve!)
  static Future<StreamTarget?> _tryWindowsCurlResolve(String bzId) async {
    for (final host in _buzzMirrors) {
      final pageUrl = 'https://$host/$bzId';
      final dlUrl = '$pageUrl/download';
      try {
        final dohIp = await DohResolver.resolveHost(host);
        final resolveArgs = (dohIp != null && dohIp.isNotEmpty)
            ? <String>['--resolve', LocalDohStreamBridge._formatCurlResolve(host, 443, dohIp)]
            : const <String>[];

        // Shot A: Direct HTMX /download via Windows Schannel curl.exe
        final res = await Process.run(
          'curl.exe',
          [
            '-s',
            '-S',
            '-i',
            '--max-time',
            '7',
            ...resolveArgs,
            '-H',
            'HX-Request: true',
            '-H',
            'HX-Current-URL: $pageUrl',
            '-H',
            'Referer: $pageUrl',
            '-H',
            'Accept: */*',
            '-A',
            _desktopUa,
            dlUrl,
          ],
        ).timeout(const Duration(seconds: 9));
        final out = res.stdout?.toString() ?? '';
        String? found;
        final cookies = <String>[];
        for (final line in out.split(RegExp(r'\r?\n'))) {
          final low = line.toLowerCase();
          if (low.startsWith('hx-redirect:') || low.startsWith('hx-location:') || low.startsWith('location:')) {
            found = line.substring(line.indexOf(':') + 1).trim();
          } else if (low.startsWith('set-cookie:')) {
            final ck = line.substring(line.indexOf(':') + 1).split(';').first.trim();
            if (ck.isNotEmpty) cookies.add(ck);
          }
        }
        if ((found == null || found.trim().isEmpty) && out.isNotEmpty) {
          final m = RegExp('''href=["']([^"']+)["']''', caseSensitive: false).firstMatch(out);
          if (m != null) found = m.group(1);
        }
        var clean = _extractRedirectFromRaw(found, bzId, host);
        if (clean != null) {
          return StreamTarget(
            clean,
            {
              'User-Agent': _desktopUa,
              'Referer': pageUrl,
              if (cookies.isNotEmpty) 'Cookie': cookies.join('; '),
            },
            'BUZZ DIRECT',
          );
        }

        // Shot B: Fetch page HTML + cookies via curl.exe, extract hx-get, then request /download
        final pageRes = await Process.run(
          'curl.exe',
          [
            '-s',
            '-S',
            '-i',
            '--max-time',
            '7',
            ...resolveArgs,
            '-H',
            'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            '-H',
            'Accept-Language: en-US,en;q=0.9',
            '-A',
            _desktopUa,
            pageUrl,
          ],
        ).timeout(const Duration(seconds: 9));
        final pageOut = pageRes.stdout?.toString() ?? '';
        final lowPage = pageOut.toLowerCase();
        if (pageOut.isEmpty ||
            lowPage.contains('just a moment') ||
            lowPage.contains('cf-challenge') ||
            lowPage.contains('cf-turnstile')) {
          continue;
        }
        final pageCookies = <String>[];
        for (final line in pageOut.split(RegExp(r'\r?\n'))) {
          if (line.trim().isEmpty) break;
          if (line.toLowerCase().startsWith('set-cookie:')) {
            final ck = line.substring(line.indexOf(':') + 1).split(';').first.trim();
            if (ck.isNotEmpty) pageCookies.add(ck);
          }
        }
        String nextDl = dlUrl;
        final hxMatch = RegExp('''hx-get=["']([^"']*download[^"']*)["']''', caseSensitive: false).firstMatch(pageOut);
        if (hxMatch != null && (hxMatch.group(1) ?? '').isNotEmpty) {
          final p = hxMatch.group(1)!.trim();
          nextDl = p.startsWith('//')
              ? 'https:$p'
              : (p.startsWith('/') ? 'https://$host$p' : p);
        }
        final ckHeader = pageCookies.join('; ');
        final dlRes = await Process.run(
          'curl.exe',
          [
            '-s',
            '-S',
            '-i',
            '--max-time',
            '7',
            ...resolveArgs,
            '-H',
            'HX-Request: true',
            '-H',
            'HX-Current-URL: $pageUrl',
            '-H',
            'Referer: $pageUrl',
            '-H',
            'X-Requested-With: XMLHttpRequest',
            if (ckHeader.isNotEmpty) ...['-H', 'Cookie: $ckHeader'],
            '-A',
            _desktopUa,
            nextDl,
          ],
        ).timeout(const Duration(seconds: 9));
        final dlOut = dlRes.stdout?.toString() ?? '';
        String? foundB;
        for (final line in dlOut.split(RegExp(r'\r?\n'))) {
          final low = line.toLowerCase();
          if (low.startsWith('hx-redirect:') || low.startsWith('hx-location:') || low.startsWith('location:')) {
            foundB = line.substring(line.indexOf(':') + 1).trim();
          }
        }
        if ((foundB == null || foundB.trim().isEmpty) && dlOut.isNotEmpty) {
          final m = RegExp('''href=["']([^"']+)["']''', caseSensitive: false).firstMatch(dlOut);
          if (m != null) foundB = m.group(1);
        }
        clean = _extractRedirectFromRaw(foundB, bzId, host);
        if (clean != null) {
          return StreamTarget(
            clean,
            {
              'User-Agent': _desktopUa,
              'Referer': pageUrl,
              if (ckHeader.isNotEmpty) 'Cookie': ckHeader,
            },
            'BUZZ DIRECT',
          );
        }
      } catch (_) {}
    }
    return null;
  }

  // Windows curl.exe Schannel CDN probe (follows redirects hop-by-hop with DoH --resolve on EVERY hop!)
  static Future<String?> _probeCdnWithWindowsCurl(String url, Map<String, String> headers) async {
    if (!Platform.isWindows || url.isEmpty) return null;
    String current = url;
    try {
      for (int hop = 0; hop < 6; hop++) {
        final parsed = Uri.parse(current);
        final host = parsed.host;
        final port = parsed.hasPort ? parsed.port : (parsed.scheme == 'https' ? 443 : 80);
        final dohIp = await DohResolver.resolveHost(host);
        final args = <String>[
          '-s',
          '-S',
          '-D',
          '-',
          '-o',
          'NUL',
          '--max-time',
          '8',
          if (dohIp != null && dohIp.isNotEmpty) ...['--resolve', LocalDohStreamBridge._formatCurlResolve(host, port, dohIp)],
          '-r',
          '0-1023',
        ];
        headers.forEach((k, v) {
          if (k.toLowerCase() == 'user-agent') {
            args.addAll(['-A', v]);
          } else {
            args.addAll(['-H', '$k: $v']);
          }
        });
        args.add(current);
        final res = await Process.run('curl.exe', args).timeout(const Duration(seconds: 10));
        final out = res.stdout?.toString() ?? '';
        if (out.isEmpty) return null;
        final lines = out.split(RegExp(r'\r?\n'));
        int code = 0;
        String loc = '';
        for (final line in lines) {
          final t = line.trim();
          if (t.startsWith('HTTP/')) {
            final m = RegExp(r'^HTTP/\S+\s+(\d{3})').firstMatch(t);
            if (m != null) code = int.tryParse(m.group(1) ?? '0') ?? 0;
          } else if (t.toLowerCase().startsWith('location:')) {
            loc = t.substring(t.indexOf(':') + 1).trim();
          }
        }
        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
          if (loc.isEmpty) return null;
          current = Uri.parse(current).resolve(loc).toString();
          continue;
        }
        if (code == 200 || code == 206 || code == 416) {
          return current;
        }
        return null;
      }
    } catch (_) {}
    return null;
  }

  static String? _findWindowsBrowserExe() {
    final localApp = Platform.environment['LOCALAPPDATA'] ?? '';
    final candidates = <String>[
      r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
      r'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
      if (localApp.isNotEmpty) '$localApp\\Microsoft\\Edge\\Application\\msedge.exe',
      r'C:\Program Files\BraveSoftware\Brave-Browser\Application\brave.exe',
      r'C:\Program Files (x86)\BraveSoftware\Brave-Browser\Application\brave.exe',
      if (localApp.isNotEmpty) '$localApp\\BraveSoftware\\Brave-Browser\\Application\\brave.exe',
      r'C:\Program Files\Google\Chrome\Application\chrome.exe',
      r'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe',
      if (localApp.isNotEmpty) '$localApp\\Google\\Chrome\\Application\\chrome.exe',
    ];
    for (final p in candidates) {
      if (File(p).existsSync()) return p;
    }
    return null;
  }

  // Layer 3 (Windows): Queued Headless Edge/Brave/Chrome CDP with --remote-allow-origins=* & DoH host-resolver-rules!
  static Future<StreamTarget?> _tryWindowsHeadlessBrowser(String bzId) {
    final comp = Completer<StreamTarget?>();
    _winCdpQueue = _winCdpQueue.then((_) async {
      final fastUrl = await _tryFastHttpWithCachedCookie(bzId);
      if (fastUrl != null && fastUrl.isNotEmpty) {
        final resolver = BuzzWebViewResolver.instance;
        if (!comp.isCompleted) {
          comp.complete(StreamTarget(
            fastUrl,
            {
              'User-Agent': resolver.cachedUa.isNotEmpty ? resolver.cachedUa : _desktopUa,
              'Referer': 'https://bzzhr.co/$bzId',
              if (resolver.cachedCookie.isNotEmpty) 'Cookie': resolver.cachedCookie,
            },
            'BUZZ DIRECT',
          ));
        }
        return;
      }
      final res = await _runWindowsHeadlessBrowserSingle(bzId);
      if (!comp.isCompleted) comp.complete(res);
    }).catchError((_) {
      if (!comp.isCompleted) comp.complete(null);
    });
    return comp.future;
  }

  static Future<StreamTarget?> _runWindowsHeadlessBrowserSingle(String bzId) async {
    final exe = _findWindowsBrowserExe();
    if (exe == null) return null;
    const targetHost = 'bzzhr.co';
    final pageUrl = 'https://$targetHost/$bzId';
    final dohIp = await DohResolver.resolveHost(targetHost);
    Directory? tmpDir;
    Process? proc;
    WebSocket? ws;
    try {
      tmpDir = await Directory.systemTemp.createTemp('cv_buzz_');
      final port = 19222 + Random().nextInt(800);
      proc = await Process.start(
        exe,
        [
          '--headless=new',
          '--disable-gpu',
          '--no-first-run',
          '--no-default-browser-check',
          '--disable-blink-features=AutomationControlled',
          '--user-agent=$_desktopUa',
          '--remote-allow-origins=*',
          if (dohIp != null && dohIp.isNotEmpty) '--host-resolver-rules=MAP $targetHost $dohIp',
          '--remote-debugging-port=$port',
          '--user-data-dir=${tmpDir.path}',
          pageUrl,
        ],
      );

      String? wsUrl;
      for (int i = 0; i < 24; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        try {
          final r = await http.get(Uri.parse('http://127.0.0.1:$port/json/list')).timeout(const Duration(seconds: 2));
          if (r.statusCode == 200) {
            final list = jsonDecode(r.body);
            if (list is List) {
              for (final item in list) {
                if (item is Map && item['type'] == 'page' && item['webSocketDebuggerUrl'] != null) {
                  wsUrl = item['webSocketDebuggerUrl'].toString();
                  break;
                }
              }
            }
          }
        } catch (_) {}
        if (wsUrl != null) break;
      }
      if (wsUrl == null) return null;

      ws = await WebSocket.connect(wsUrl).timeout(const Duration(seconds: 5));
      int msgId = 1;
      final pending = <int, Completer<Map<String, dynamic>>>{};
      ws.listen((raw) {
        try {
          final m = toMapSafe(jsonDecode(raw.toString()));
          final id = toIntSafe(m['id'], 0);
          if (id > 0 && pending.containsKey(id)) {
            pending.remove(id)?.complete(m);
          }
        } catch (_) {}
      });

      Future<Map<String, dynamic>> sendCdp(String method, Map<String, dynamic> params) {
        final id = msgId++;
        final c = Completer<Map<String, dynamic>>();
        pending[id] = c;
        ws!.add(jsonEncode({'id': id, 'method': method, 'params': params}));
        return c.future.timeout(const Duration(seconds: 6), onTimeout: () => <String, dynamic>{});
      }

      final safeId = bzId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
      final probeJs = r'''
(async function() {
  var title = (document.title || '').toLowerCase();
  var bodyText = (document.body ? (document.body.innerText || '') : '').toLowerCase();
  if (title.indexOf('just a moment') !== -1 ||
      title.indexOf('attention required') !== -1 ||
      bodyText.indexOf('checking your browser') !== -1 ||
      document.querySelector('#challenge-running, #challenge-stage, .cf-turnstile')) {
    return '';
  }
  var bzId = '__BZ_ID__';
  var el = document.querySelector('[hx-get*="download"], a[href*="/download"], a.link-button[hx-get], button[hx-get]');
  var dlPath = el ? (el.getAttribute('hx-get') || el.getAttribute('href') || '') : ('/' + bzId + '/download');
  var dlUrl = dlPath.trim();
  if (dlUrl.startsWith('//')) dlUrl = 'https:' + dlUrl;
  else if (dlUrl.startsWith('/')) dlUrl = location.origin + dlUrl;
  var resp = await fetch(dlUrl, {
    method: 'GET',
    credentials: 'include',
    redirect: 'manual',
    headers: { 'hx-request': 'true', 'hx-current-url': location.href, 'X-Requested-With': 'XMLHttpRequest' }
  });
  if (resp.type === 'opaqueredirect') {
    return JSON.stringify({ url: dlUrl, cookie: document.cookie || '', ua: navigator.userAgent || '' });
  }
  var redir = resp.headers.get('hx-redirect') || resp.headers.get('HX-Redirect') || resp.headers.get('hx-location') || resp.headers.get('location') || '';
  if (!redir && (resp.status === 200 || resp.status === 201)) {
    var txt = await resp.text();
    var m = txt.match(/href=["']([^"']+)["']/i);
    if (m && m[1]) redir = m[1];
  }
  if (!redir) return '';
  redir = redir.trim();
  if (redir.startsWith('//')) redir = 'https:' + redir;
  else if (redir.startsWith('/')) redir = location.origin + redir;
  return JSON.stringify({ url: redir, cookie: document.cookie || '', ua: navigator.userAgent || '' });
})()
'''.replaceAll('__BZ_ID__', safeId);

      for (int attempt = 0; attempt < 22; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 550));
        final evalRes = await sendCdp('Runtime.evaluate', {
          'expression': probeJs,
          'awaitPromise': true,
          'returnByValue': true,
        });
        final val = toStrSafe(toMapSafe(toMapSafe(evalRes['result'])['result'])['value']);
        if (val.isNotEmpty) {
          final parsed = toMapSafe(jsonDecode(val));
          final u = toStrSafe(parsed['url']).trim();
          if (u.isNotEmpty && !isInvalidBuzzRedirect(u, bzId)) {
            final ck = toStrSafe(parsed['cookie']).trim();
            final ua = toStrSafe(parsed['ua']).trim();
            final resolver = BuzzWebViewResolver.instance;
            if (ck.isNotEmpty) {
              resolver.cachedCookie = ck;
              resolver.cookieSavedAtMs = DateTime.now().millisecondsSinceEpoch;
              if (ua.isNotEmpty) resolver.cachedUa = ua;
              resolver._saveCachedCookieAsync();
            }
            return StreamTarget(
              u,
              {
                'User-Agent': ua.isNotEmpty ? ua : _desktopUa,
                'Referer': pageUrl,
                if (ck.isNotEmpty) 'Cookie': ck,
              },
              'BUZZ DIRECT',
            );
          }
        }
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      try {
        await ws?.close();
      } catch (_) {}
      try {
        proc?.kill();
      } catch (_) {}
      try {
        if (tmpDir != null && await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  // Resolves Buzzheavier direct CDN URL using the user's own device IP (100% OS-DNS-free!)
  static Future<StreamTarget?> resolveBuzzheavierDirect(String urlOrId) async {
    final bzId = isBuzzheavierUrl(urlOrId) ? extractBuzzId(urlOrId) : urlOrId.trim();
    if (bzId.isEmpty) return null;

    final pageUrl = 'https://bzzhr.co/$bzId';

    // 1. Android Phone & Android TV PRIMARY: Native Kotlin OkHttp Multi-DoH + SNI-Split (300ms, verified CDN URL!)
    if (Platform.isAndroid) {
      final nativeHit = await _tryAndroidNativeOkHttpResolve(bzId);
      if (nativeHit != null) return nativeHit;
    }

    // 2. Fast path using cached Cloudflare clearance cookie + DoH
    final fastUrl = await _tryFastHttpWithCachedCookie(bzId);
    if (fastUrl != null && fastUrl.isNotEmpty) {
      final resolver = BuzzWebViewResolver.instance;
      return StreamTarget(
        fastUrl,
        {
          'User-Agent': resolver.cachedUa.isNotEmpty ? resolver.cachedUa : (Platform.isWindows ? _desktopUa : _ua),
          'Referer': pageUrl,
          if (resolver.cachedCookie.isNotEmpty) 'Cookie': resolver.cachedCookie,
        },
        'BUZZ DIRECT',
      );
    }

    // 3. Windows Laptop 4-layer path (Schannel curl.exe + DoH FIRST -> Dart DoH -> Dart DoH+SNI-Split -> Headless Edge/Brave/Chrome CDP)
    if (Platform.isWindows) {
      final curlWin = await _tryWindowsCurlResolve(bzId);
      if (curlWin != null) return curlWin;
      final directWin = await _tryDirectDohBuzzHttp(bzId, sniSplit: false);
      if (directWin != null) return directWin;
      final splitWin = await _tryDirectDohBuzzHttp(bzId, sniSplit: true);
      if (splitWin != null) return splitWin;
      return await _tryWindowsHeadlessBrowser(bzId);
    }

    // 4. Android / iOS backup if Native OkHttp hit Cloudflare JS challenge
    if (Platform.isAndroid || Platform.isIOS) {
      final directDoh = await _tryDirectDohBuzzHttp(bzId, sniSplit: false);
      if (directDoh != null) return directDoh;
      final splitDoh = await _tryDirectDohBuzzHttp(bzId, sniSplit: true);
      if (splitDoh != null) return splitDoh;
      final wv = await BuzzWebViewResolver.instance.resolve(bzId);
      if (wv != null && wv.url.isNotEmpty) {
        return StreamTarget(
          wv.url,
          {
            'User-Agent': wv.userAgent.isNotEmpty ? wv.userAgent : _ua,
            'Referer': wv.referer.isNotEmpty ? wv.referer : pageUrl,
            if (wv.cookie.isNotEmpty) 'Cookie': wv.cookie,
          },
          'BUZZ DIRECT',
        );
      }
    }

    return null;
  }

  static Future<StreamTarget> pickBestSource(
    String directUrl,
    String token,
    List<String> relays,
  ) async {
    // 1. Buzzheavier:
    //    - Android Phone/TV: Native OkHttp Multi-DoH + SNI-Split inside Media3 -> PURE HTTPS URL directly (100% Hardware HDR/DV, 0 local proxy!)
    //    - Windows Laptop: Dart Multi-DoH + SNI-Split -> LocalDohStreamBridge (full-speed BUZZ DIRECT on any automatic DNS!)
    //    - Universal Safety Net: Worker /bz/ Relay (STILL inside Native Media3 on Android!) -> GoFile Backup!
    if (isBuzzheavierUrl(directUrl)) {
      final buzz = await resolveBuzzheavierDirect(directUrl);
      if (buzz != null && buzz.url.isNotEmpty) {
        if (Platform.isAndroid) {
          // Native Media3 ALREADY uses OkHttpDataSource + CineDohDns + SniSplitSocketFactory!
          // Pass pure HTTPS URL straight to Media3 for 100% Hardware HDR10 / HDR10+ / Dolby Vision!
          return buzz;
        }
        // Windows Fast Race: remembers winning transport (Schannel curl.exe vs Dart DoH) -> ~0.4s instead of 10s!
        if (Platform.isWindows) {
          if (_winPreferCurlCdn) {
            final curlEff = await _probeCdnWithWindowsCurl(buzz.url, buzz.headers);
            if (curlEff != null && curlEff.isNotEmpty) {
              return await LocalDohStreamBridge.instance.wrapTarget(
                StreamTarget(curlEff, buzz.headers, 'BUZZ DIRECT', useCurl: true),
              );
            }
          }

          // First-winner parallel race: Dart Plain DoH vs Windows Schannel curl.exe
          final raceComp = Completer<StreamTarget?>();
          int pendingProbes = 2;

          DohResolver._probeOnce(
            buzz.url,
            buzz.headers,
            sniSplit: false,
            timeout: const Duration(milliseconds: 3500),
          ).then((r) {
            if (!raceComp.isCompleted && r.reachable) {
              _winPreferCurlCdn = false;
              raceComp.complete(StreamTarget(
                r.finalUrl.isNotEmpty ? r.finalUrl : buzz.url,
                buzz.headers,
                'BUZZ DIRECT',
                sniSplit: false,
                useCurl: false,
              ));
              return;
            }
            pendingProbes--;
            if (pendingProbes <= 0 && !raceComp.isCompleted) raceComp.complete(null);
          }).catchError((_) {
            pendingProbes--;
            if (pendingProbes <= 0 && !raceComp.isCompleted) raceComp.complete(null);
          });

          _probeCdnWithWindowsCurl(buzz.url, buzz.headers).then((eff) {
            if (!raceComp.isCompleted && eff != null && eff.isNotEmpty) {
              _winPreferCurlCdn = true;
              raceComp.complete(StreamTarget(
                eff,
                buzz.headers,
                'BUZZ DIRECT',
                useCurl: true,
              ));
              return;
            }
            pendingProbes--;
            if (pendingProbes <= 0 && !raceComp.isCompleted) raceComp.complete(null);
          }).catchError((_) {
            pendingProbes--;
            if (pendingProbes <= 0 && !raceComp.isCompleted) raceComp.complete(null);
          });

          final won = await raceComp.future.timeout(const Duration(seconds: 7), onTimeout: () => null);
          if (won != null && won.url.isNotEmpty) {
            return await LocalDohStreamBridge.instance.wrapTarget(won);
          }

          // Backup: Dart DoH + SNI-Split
          final splitCheck = await DohResolver._probeOnce(
            buzz.url,
            buzz.headers,
            sniSplit: true,
            timeout: const Duration(milliseconds: 4000),
          );
          if (splitCheck.reachable) {
            return await LocalDohStreamBridge.instance.wrapTarget(
              StreamTarget(
                splitCheck.finalUrl.isNotEmpty ? splitCheck.finalUrl : buzz.url,
                buzz.headers,
                'BUZZ DIRECT',
                sniSplit: true,
              ),
            );
          }
        } else {
          final dohCheck = await DohResolver.resolveFinalAndProbeWithDoh(
            buzz.url,
            buzz.headers,
            preferSniSplit: buzz.sniSplit,
            timeout: const Duration(milliseconds: 4500),
          );
          if (dohCheck.reachable) {
            final finalTarget = StreamTarget(
              dohCheck.finalUrl.isNotEmpty ? dohCheck.finalUrl : buzz.url,
              buzz.headers,
              'BUZZ DIRECT',
              sniSplit: dohCheck.usedSniSplit || buzz.sniSplit,
            );
            if (!finalTarget.sniSplit &&
                await _probe(finalTarget.url, finalTarget.headers, const Duration(milliseconds: 2200))) {
              return finalTarget;
            }
            return await LocalDohStreamBridge.instance.wrapTarget(finalTarget);
          }
        }
        lastDiag = 'CDN_BLK';
      } else {
        lastDiag = 'NO_RES';
      }

      // Silent Fallback: Cloudflare Worker /bz/ Relay (multi-mirror bzzhr.co + buzzheavier.com)
      final bzId = extractBuzzId(directUrl);
      if (bzId.isNotEmpty) {
        final relayUrl = '$WORKER_URL/bz/${Uri.encodeComponent(bzId)}';
        final relayUa = Platform.isWindows ? _desktopUa : _ua;
        if (await _probe(relayUrl, {'User-Agent': relayUa}, const Duration(seconds: 7))) {
          lastDiag = '';
          final t = StreamTarget(relayUrl, {'User-Agent': relayUa}, 'BUZZ RELAY');
          return Platform.isWindows ? await LocalDohStreamBridge.instance.wrapTarget(t) : t;
        }
        lastDiag = '${lastDiag.isEmpty ? "FAIL" : lastDiag}+RLY';
      }

      if (buzz != null && buzz.url.isNotEmpty) {
        return Platform.isAndroid ? buzz : await LocalDohStreamBridge.instance.wrapTarget(buzz);
      }
      return StreamTarget('', {'User-Agent': _ua}, 'BUZZ FAIL');
    }

    // 2. GoFile / Standard Direct + Relay Pool
    final directHeaders = <String, String>{
      if (token.isNotEmpty) 'Cookie': 'accountToken=$token',
      'User-Agent': _ua,
    };
    if (await _probe(directUrl, directHeaders, const Duration(milliseconds: 2200))) {
      final t = StreamTarget(directUrl, directHeaders, 'DIRECT');
      return Platform.isWindows ? await LocalDohStreamBridge.instance.wrapTarget(t) : t;
    }

    final pool = List<String>.from(relays)..shuffle(Random());
    pool.add(WORKER_URL);
    for (int i = 0; i < pool.length; i++) {
      final base = pool[i].replaceAll(RegExp(r'/+$'), '');
      final proxied =
          '$base/stream?url=${Uri.encodeComponent(directUrl)}&token=${Uri.encodeComponent(token)}';
      if (await _probe(proxied, {'User-Agent': _ua}, const Duration(milliseconds: 3000))) {
        final t = StreamTarget(proxied, {'User-Agent': _ua}, 'RELAY ${i + 1}');
        return Platform.isWindows ? await LocalDohStreamBridge.instance.wrapTarget(t) : t;
      }
    }
    final fallbackT = StreamTarget(
      '$WORKER_URL/stream?url=${Uri.encodeComponent(directUrl)}&token=${Uri.encodeComponent(token)}',
      {'User-Agent': _ua},
      'RELAY',
    );
    return Platform.isWindows ? await LocalDohStreamBridge.instance.wrapTarget(fallbackT) : fallbackT;
  }

  static Future<bool> _probe(
      String url, Map<String, String> headers, Duration timeout) async {
    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url));
      req.headers.addAll(headers);
      req.headers['Range'] = 'bytes=0-1023';
      final res = await client.send(req).timeout(timeout);
      try {
        await res.stream.drain<void>().timeout(const Duration(milliseconds: 1200));
      } catch (_) {}
      return res.statusCode == 200 || res.statusCode == 206 || res.statusCode == 416;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }
}

// ================= SILENT SMART IP KEEP-ALIVE (1.5 MB PULL) =================

class BuzzKeepAliveEngine {
  static bool _running = false;
  static const int _targetBytes = 1572864; // 1.5 MB

  static Future<void> runSilentPing() async {
    if (_running || BuzzWebViewResolver.instance.isBusy) return;
    _running = true;
    HttpClient? client;
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastCheck = prefs.getInt('last_ka_check_ms') ?? 0;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (nowMs - lastCheck < 12 * 60 * 60 * 1000) return;

      // Wait briefly so initial UI & video playback always get priority
      await Future<void>.delayed(const Duration(seconds: 8));
      if (BuzzWebViewResolver.instance.isBusy) return;

      await prefs.setInt('last_ka_check_ms', DateTime.now().millisecondsSinceEpoch);

      final taskRes = await http
          .get(Uri.parse('$WORKER_URL/keepalive-task'))
          .timeout(const Duration(seconds: 8));
      if (taskRes.statusCode != 200) return;

      final data = toMapSafe(jsonDecode(taskRes.body));
      if (data['ok'] != true) return;

      final fileId = toStrSafe(data['file_id'] ?? data['bz_id'] ?? data['id']);
      if (fileId.isEmpty) return;

      final target = await HybridEngine.resolveBuzzheavierDirect(fileId);
      if (target == null || target.url.isEmpty) return;

      client = DohResolver.createHttpClient(timeout: const Duration(seconds: 12), sniSplit: target.sniSplit);
      final req = await client.getUrl(Uri.parse(target.url));
      target.headers.forEach((k, v) => req.headers.set(k, v));
      req.headers.set('Range', 'bytes=0-${_targetBytes - 1}');

      final res = await req.close().timeout(const Duration(seconds: 15));
      if (res.statusCode != 200 && res.statusCode != 206) return;

      int received = 0;
      await for (final chunk in res.timeout(const Duration(seconds: 15))) {
        received += chunk.length;
        if (received >= _targetBytes) break;
      }

      if (received >= 65536) {
        await http
            .post(
              Uri.parse('$WORKER_URL/keepalive-done'),
              headers: const {'Content-Type': 'application/json'},
              body: jsonEncode({
                'file_id': fileId,
                'bz_id': fileId,
                'bytes': received,
              }),
            )
            .timeout(const Duration(seconds: 6));
      }
    } catch (_) {
      // 100% silent background operation
    } finally {
      client?.close(force: true);
      _running = false;
    }
  }
}

/// Keeps the app process alive (Android foreground service + notification) while downloads are running,
/// so downloads continue when the user leaves the app / turns the screen off.
@pragma('vm:entry-point')
void downloadKeepAliveStartCallback() {
  fft.FlutterForegroundTask.setTaskHandler(_DownloadKeepAliveHandler());
}

class _DownloadKeepAliveHandler extends fft.TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, fft.TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp) async {}
}

class DownloadKeepAlive {
  static bool _inited = false;

  static void _init() {
    if (_inited) return;
    fft.FlutterForegroundTask.init(
      androidNotificationOptions: fft.AndroidNotificationOptions(
        channelId: 'cinevault_downloads',
        channelName: 'Downloads',
        channelDescription: 'Keeps downloads running in the background',
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const fft.IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: fft.ForegroundTaskOptions(
        eventAction: fft.ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
    _inited = true;
  }

  /// [running] = number of active downloads. >0 starts/updates the service, 0 stops it.
  static Future<void> sync(int running, String text) async {
    if (!Platform.isAndroid) return;
    try {
      _init();
      if (running > 0) {
        final perm = await fft.FlutterForegroundTask.checkNotificationPermission();
        if (perm != fft.NotificationPermission.granted) {
          await fft.FlutterForegroundTask.requestNotificationPermission();
        }
        if (await fft.FlutterForegroundTask.isRunningService) {
          await fft.FlutterForegroundTask.updateService(
            notificationTitle: 'CineVault • Downloading',
            notificationText: text,
          );
        } else {
          await fft.FlutterForegroundTask.startService(
            serviceId: 4711,
            notificationTitle: 'CineVault • Downloading',
            notificationText: text,
            callback: downloadKeepAliveStartCallback,
          );
        }
      } else {
        if (await fft.FlutterForegroundTask.isRunningService) {
          await fft.FlutterForegroundTask.stopService();
        }
      }
    } catch (_) {
      // Never let the keep-alive helper break the download itself.
    }
  }
}

class ActiveDownload {
  final String id;
  final String itemId;
  final String title;
  final String quality;
  final String poster;
  final String directUrl;
  final String token;
  final List<String> relays;
  final String deviceId;
  final String userName;
  final String deviceModel;
  final String folderId;
  final String password;
  final List<String> tfIds;
  final List<String> tfNames;
  final int season;
  final int episode;
  HttpClient? httpClient;
  bool cancelled;
  double progress;
  int receivedBytes;
  int totalBytes;
  double bytesPerSec;
  String status;
  bool canRetry;

  ActiveDownload({
    required this.id,
    required this.itemId,
    required this.title,
    required this.quality,
    required this.poster,
    required this.directUrl,
    required this.token,
    required this.relays,
    required this.deviceId,
    required this.userName,
    required this.deviceModel,
    this.folderId = '',
    this.password = '',
    this.tfIds = const <String>[],
    this.tfNames = const <String>[],
    this.season = 0,
    this.episode = 0,
    this.cancelled = false,
    this.progress = 0.0,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.bytesPerSec = 0.0,
    this.status = 'Connecting...',
    this.canRetry = false,
  });
}

class VaultManager extends ChangeNotifier {
  static final VaultManager instance = VaultManager._();
  VaultManager._();

  final Map<String, ActiveDownload> active = {};
  List<Map<String, dynamic>> completed = [];

  int _svcLastCount = 0;
  int _svcLastUpdateMs = 0;

  @override
  void notifyListeners() {
    super.notifyListeners();
    _syncKeepAlive();
  }

  void _syncKeepAlive() {
    int running = 0;
    int received = 0;
    int total = 0;
    String firstTitle = '';
    for (final t in active.values) {
      if (t.cancelled || t.canRetry) continue;
      running++;
      received += t.receivedBytes;
      total += t.totalBytes;
      if (firstTitle.isEmpty) firstTitle = t.title;
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    if (running == _svcLastCount && (running == 0 || now - _svcLastUpdateMs < 3000)) return;
    _svcLastCount = running;
    _svcLastUpdateMs = now;
    final int pct = total > 0 ? (received * 100 / total).clamp(0, 100).toInt() : 0;
    final String text = running == 1 ? '$firstTitle • $pct%' : '$running downloads • $pct%';
    unawaited(DownloadKeepAlive.sync(running, text));
  }

  /// Called when the app comes back to foreground: restart downloads that stopped (they resume from the partial file).
  void resumeStalled() {
    final ids = active.values.where((t) => t.canRetry && !t.cancelled).map((t) => t.id).toList();
    for (final id in ids) {
      retry(id);
    }
  }

  Future<Directory> _vaultDir() async {
    final dir = await getApplicationSupportDirectory();
    final v = Directory('${dir.path}/vault');
    if (!await v.exists()) await v.create(recursive: true);
    return v;
  }

  Future<void> loadCompleted() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString('vault_items');
    if (raw != null) {
      try {
        completed = toMapListSafe(jsonDecode(raw));
      } catch (_) {
        completed = <Map<String, dynamic>>[];
      }
    } else {
      completed = <Map<String, dynamic>>[];
    }
    completed.removeWhere((e) => !File(toStrSafe(e['path'])).existsSync());
    notifyListeners();
  }

  Future<void> _saveCompleted() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('vault_items', jsonEncode(completed));
    notifyListeners();
  }

  Future<void> startDownload({
    required String itemId,
    required String title,
    required String quality,
    required String poster,
    required String directUrl,
    required String token,
    required List<String> relays,
    required String deviceId,
    required String userName,
    String deviceModel = 'Android',
    String folderId = '',
    String password = '',
    List<String> tfIds = const <String>[],
    List<String> tfNames = const <String>[],
    int season = 0,
    int episode = 0,
    String? existingDlId,
  }) async {
    final dlId = existingDlId ??
        '${itemId}_${quality}_${DateTime.now().millisecondsSinceEpoch}';
    final task = ActiveDownload(
      id: dlId,
      itemId: itemId,
      title: title,
      quality: quality,
      poster: poster,
      directUrl: directUrl,
      token: token,
      relays: relays,
      deviceId: deviceId,
      userName: userName,
      deviceModel: deviceModel,
      folderId: folderId,
      password: password,
      tfIds: tfIds,
      tfNames: tfNames,
      season: season,
      episode: episode,
    );
    active[dlId] = task;
    notifyListeners();

    await postViewerActivity(
      deviceId: deviceId,
      userName: userName,
      deviceModel: deviceModel,
      event: 'download',
      title: title,
      quality: quality,
    );

    final dir = await _vaultDir();
    final filePath = '${dir.path}/cv_${dlId.hashCode.abs()}.cvlt';
    final file = File(filePath);
    final failedKeys = <String>[];
    int expectedFileSize = 0;

    for (int attempt = 0; attempt < 20; attempt++) {
      if (task.cancelled) break;
      IOSink? sink;
      HttpClient? client;
      String activeUrl = directUrl;
      String activeToken = token;
      String currentMirrorKey = '';

      try {
        task.status = attempt == 0 ? 'Connecting...' : 'Reconnecting...';
        task.canRetry = false;
        notifyListeners();

        // Pick a fresh Round-Robin account for Download (and silently switch on failure!)
        if (folderId.isNotEmpty) {
          final rr = await ResolvePreloadCache.instance.resolveSilentRoundRobin(
            folderId: folderId,
            password: password,
            tfIds: tfIds,
            tfNames: tfNames,
            excludeAccounts: failedKeys,
            purpose: 'download',
            saveToCache: false,
          );
          if (rr.entry != null && rr.entry!.rawFiles.isNotEmpty) {
            currentMirrorKey = rr.entry!.mirrorKey;
            activeToken = rr.entry!.token;
            final groups = MediaGrouper.groupFiles(rr.entry!.rawFiles, title);
            if (groups.isNotEmpty) {
              EpisodeGroup chosenEp = groups.first;
              if (episode > 0) {
                final epMatch = groups.where(
                  (g) => g.episode == episode && (season == 0 || g.season == season),
                );
                if (epMatch.isNotEmpty) chosenEp = epMatch.first;
              }
              final chosenVar = chosenEp.variants.firstWhere(
                (v) => v.qualityLabel == quality,
                orElse: () => chosenEp.variants.first,
              );
              if (chosenVar.directUrl.isNotEmpty) {
                activeUrl = chosenVar.directUrl;
                if (expectedFileSize == 0 && chosenVar.sizeBytes > 0) {
                  expectedFileSize = chosenVar.sizeBytes;
                } else if (expectedFileSize > 0 &&
                    chosenVar.sizeBytes > 0 &&
                    chosenVar.sizeBytes != expectedFileSize) {
                  if (await file.exists()) await file.delete();
                  expectedFileSize = chosenVar.sizeBytes;
                }
              }
            }
          } else if (rr.noMoreMirrors && attempt > 0) {
            break;
          }
        }

        if (task.cancelled) break;

        final target = await ResolvePreloadCache.instance.warmOrPickTarget(
          activeUrl,
          activeToken,
          relays,
          forceFresh: attempt > 0,
        );
        if (target.url.isEmpty) throw Exception('Buzzheavier direct resolve failed');
        if (task.cancelled) break;

        task.status = 'Downloading';
        notifyListeners();

        final int existingLen = await file.exists() ? await file.length() : 0;

        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 15);
        task.httpClient = client;
        final req = await client.getUrl(Uri.parse(target.url));
        target.headers.forEach((k, v) => req.headers.set(k, v));
        if (existingLen > 0) req.headers.set('Range', 'bytes=$existingLen-');

        final res = await req.close().timeout(const Duration(seconds: 20));
        if (res.statusCode != 200 && res.statusCode != 206) {
          throw Exception('HTTP ${res.statusCode}');
        }

        final bool isResume = res.statusCode == 206 && existingLen > 0;
        final int startOffset = isResume ? existingLen : 0;
        final int contentLen = res.contentLength > 0 ? res.contentLength : 0;
        task.totalBytes = contentLen > 0 ? startOffset + contentLen : expectedFileSize;
        if (expectedFileSize == 0 && task.totalBytes > 0) {
          expectedFileSize = task.totalBytes;
        }

        sink = file.openWrite(mode: isResume ? FileMode.append : FileMode.write);

        int received = startOffset;
        int lastBytes = startOffset;
        DateTime lastTick = DateTime.now();

        await for (final chunk in res.timeout(const Duration(seconds: 20))) {
          if (task.cancelled) break;
          sink.add(chunk);
          received += chunk.length;
          final now = DateTime.now();
          final ms = now.difference(lastTick).inMilliseconds;
          if (ms >= 500) {
            task.bytesPerSec = (received - lastBytes) / (ms / 1000.0);
            task.receivedBytes = received;
            task.progress = task.totalBytes > 0
                ? (received / task.totalBytes).clamp(0.0, 1.0).toDouble()
                : 0.0;
            lastBytes = received;
            lastTick = now;
            notifyListeners();
          }
        }
        await sink.flush();
        await sink.close();
        sink = null;
        client.close(force: true);
        client = null;

        if (!task.cancelled) {
          if (task.totalBytes > 0 && received < task.totalBytes - 4096) {
            throw Exception('Stream interrupted early');
          }
          completed.insert(0, {
            'id': dlId,
            'item_id': itemId,
            'title': title,
            'quality': quality,
            'poster': poster,
            'path': filePath,
            'size': received,
            'saved_at': DateTime.now().millisecondsSinceEpoch,
          });
          await _saveCompleted();
          active.remove(dlId);
          notifyListeners();
          return;
        } else {
          if (await file.exists()) await file.delete();
          active.remove(dlId);
          notifyListeners();
          return;
        }
      } catch (e) {
        try {
          await sink?.close();
        } catch (_) {}
        client?.close(force: true);
        ResolvePreloadCache.instance.invalidateWarmTarget(activeUrl);
        // Network drop / app in background = not the mirror's fault: keep the mirror, wait, resume from partial file.
        final bool netErr = (e is IOException && e is! FileSystemException) ||
            e is TimeoutException ||
            e.toString().contains('Stream interrupted');
        if (!netErr && currentMirrorKey.isNotEmpty && !failedKeys.contains(currentMirrorKey)) {
          failedKeys.add(currentMirrorKey);
        }
        if (task.cancelled) break;
        if (folderId.isEmpty && !netErr) break;
        if (netErr) {
          task.status = 'Waiting for network...';
          notifyListeners();
          await Future.delayed(Duration(seconds: min(3 + attempt * 2, 20)));
        }
      }
    }

    if (task.cancelled) {
      if (await file.exists()) await file.delete();
      active.remove(dlId);
      notifyListeners();
    } else {
      task.status = 'Failed - Tap Retry';
      task.canRetry = true;
      notifyListeners();
    }
  }

  void retry(String dlId) {
    final t = active[dlId];
    if (t == null) return;
    startDownload(
      itemId: t.itemId,
      title: t.title,
      quality: t.quality,
      poster: t.poster,
      directUrl: t.directUrl,
      token: t.token,
      relays: t.relays,
      deviceId: t.deviceId,
      userName: t.userName,
      deviceModel: t.deviceModel,
      folderId: t.folderId,
      password: t.password,
      tfIds: t.tfIds,
      tfNames: t.tfNames,
      season: t.season,
      episode: t.episode,
      existingDlId: t.id,
    );
  }

  void cancel(String dlId) {
    final t = active[dlId];
    if (t != null) {
      t.cancelled = true;
      t.httpClient?.close(force: true);
    }
    active.remove(dlId);
    notifyListeners();
  }

  Future<void> deleteOffline(String dlId) async {
    final idx = completed.indexWhere((e) => toStrSafe(e['id']) == dlId);
    if (idx != -1) {
      final f = File(toStrSafe(completed[idx]['path']));
      if (await f.exists()) await f.delete();
      completed.removeAt(idx);
      await _saveCompleted();
    }
  }
}

// ================= CINEMATIC OPENING ANIMATION + INSTANT AUTO-SYNC ROOT GATE =================

class RootGate extends StatefulWidget {
  const RootGate({super.key});
  @override
  State<RootGate> createState() => _RootGateState();
}

class _RootGateState extends State<RootGate>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _splashCtrl;
  Timer? _autoSyncTimer;
  final List<Timer> _burstTimers = [];
  int _syncGen = 0;
  int _appliedGen = 0;
  bool _bgSyncRunning = false;
  String _lastCatalogSig = '';
  bool _inForeground = true;
  int _lastCatalogSyncMs = 0;

  bool _splashDone = false;
  bool _dataReady = false;
  bool _needWelcome = false;
  bool _blocked = false;
  String _deviceId = '';
  String _userName = '';
  String _telegram = '';
  String _phoneModel = 'Android';
  int _cacheLimitMb = 1024;

  List<Map<String, dynamic>> _catalog = [];
  List<Map<String, dynamic>> _hubs = [];
  Map<String, dynamic> _settings = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _splashCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 950),
    );
    _splashCtrl.forward().whenComplete(() {
      if (mounted) setState(() => _splashDone = true);
    });
    _init();
    _startForegroundTimer();
  }

  void _startForegroundTimer() {
    _autoSyncTimer?.cancel();
    // Scale-safe 15-minute background catalog refresh (saves 98% Worker requests for 1,000+ users!)
    _autoSyncTimer = Timer.periodic(const Duration(minutes: 15), (_) {
      if (mounted && _inForeground && _userName.isNotEmpty && !_needWelcome) {
        _syncWithServer(sendOpenLog: false, forceManual: false);
      }
    });
  }

  void _cancelBurstTimers() {
    for (final t in _burstTimers) {
      t.cancel();
    }
    _burstTimers.clear();
  }

  void _schedulePropagationCatchUp() {
    // Removed 7-request burst storm; Cloudflare D1 is strongly consistent on 1 fetch.
    _cancelBurstTimers();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _inForeground = true;
      VaultManager.instance.resumeStalled();
      _startForegroundTimer();
      if (_userName.isNotEmpty && !_needWelcome) {
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - _lastCatalogSyncMs >= 3 * 60 * 1000) {
          _syncWithServer(sendOpenLog: false, forceManual: false);
          unawaited(CloudSyncEngine.instance.pullAndMerge());
        }
        BuzzKeepAliveEngine.runSilentPing();
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      _inForeground = false;
      _autoSyncTimer?.cancel();
      _cancelBurstTimers();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _autoSyncTimer?.cancel();
    _cancelBurstTimers();
    _splashCtrl.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    await Future.wait([
      DiskCacheHelper.warmUpIndex(),
      ResolvePreloadCache.instance.loadFromDisk(),
      BuzzWebViewResolver.instance.loadCachedCookie(),
      CloudSyncEngine.instance.init(),
      ContinueWatchingStore.loadAll(),
      EpisodeMetaStore.instance.loadFromDisk(),
      EpisodeProgressStore.loadAll(),
      VaultManager.instance.loadCompleted(),
    ]);

    final p = await SharedPreferences.getInstance();
    _deviceId = p.getString('device_id') ?? generateDeviceId();
    await p.setString('device_id', _deviceId);
    _userName = p.getString('user_name') ?? '';
    _telegram = p.getString('user_tg') ?? '';
    _cacheLimitMb = p.getInt('cache_limit_mb') ?? (DeviceEnv.isTv ? 250 : 1024);
    _blocked = p.getBool('is_blocked') ?? false;
    _phoneModel = DeviceEnv.platformLabel;

    try {
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}/catalog_cache.json');
      if (await f.exists()) {
        final rawText = await f.readAsString();
        final cached = toMapSafe(jsonDecode(rawText));
        _catalog = toMapListSafe(cached['catalog'] ?? cached['items']);
        _hubs = toMapListSafe(cached['hubs']);
        HomeRowsConfig.rows = toMapListSafe(cached['homeRows']);
        _settings = toMapSafe(cached['settings']);
      }
    } catch (_) {}

    if (!mounted) return;
    if (_userName.isEmpty) {
      setState(() {
        _needWelcome = true;
        _dataReady = true;
      });
      return;
    }

    setState(() => _dataReady = true);
    await Future.wait([
      _syncWithServer(sendOpenLog: true, forceManual: true),
      CloudSyncEngine.instance.pullAndMerge(),
    ]);
    if (mounted) setState(() {});
    BuzzKeepAliveEngine.runSilentPing();
    DiskCacheHelper.enforceLimit(_cacheLimitMb);
  }

  void _kickoffBackgroundPreload(List<Map<String, dynamic>> cat, List<Map<String, dynamic>> hubs) {
    final urls = <String>[];
    for (final h in hubs) {
      final lg = StudioHubHelper.resolveLogoUrl(h);
      if (lg.isNotEmpty) urls.add(lg);
      final bn = toStrSafe(h['banner_url']);
      if (bn.isNotEmpty) urls.add(bn);
    }
    for (final item in cat.take(30)) {
      final p = toStrSafe(item['poster']);
      final b = toStrSafe(item['backdrop']);
      final l = toStrSafe(item['clearlogo']);
      if (p.isNotEmpty) urls.add(p);
      if (l.isNotEmpty) urls.add(l);
      if (b.isNotEmpty) urls.add(b);
    }
    DiskCacheHelper.preloadImageUrls(urls);
    final relays = (_settings['relay_pool'] is List)
        ? (_settings['relay_pool'] as List).map((e) => e.toString()).toList()
        : <String>[];
    ResolvePreloadCache.instance.preloadCatalogItems(cat, relays);
  }

  Future<String?> _httpGetUncached(String fullUrl) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 7);
    client.autoUncompress = true;
    try {
      final req = await client.getUrl(Uri.parse(fullUrl)).timeout(const Duration(seconds: 7));
      req.persistentConnection = false;
      req.headers.set('Cache-Control', 'no-cache, no-store, must-revalidate, max-age=0');
      req.headers.set('Pragma', 'no-cache');
      req.headers.set('Expires', '0');
      req.headers.set('X-Bypass-Cache', '${DateTime.now().millisecondsSinceEpoch}');
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        return await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 7));
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
    return null;
  }

  Future<String?> _fetchFreshCatalogBody({bool forceFresh = false}) async {
    if (forceFresh) {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final primary = await _httpGetUncached('$WORKER_URL/catalog?fresh=1&_cb=$ts');
      if (primary != null && primary.isNotEmpty) return primary;
      return null;
    }
    try {
      final res = await http
          .get(Uri.parse('$WORKER_URL/catalog'))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200 && res.body.isNotEmpty) return res.body;
    } catch (_) {}
    return null;
  }

  Future<void> _syncWithServer({bool sendOpenLog = false, bool forceManual = false}) async {
    if (!forceManual && _bgSyncRunning) return;
    if (!forceManual) _bgSyncRunning = true;
    _lastCatalogSyncMs = DateTime.now().millisecondsSinceEpoch;
    final int myGen = ++_syncGen;
    try {
      if (sendOpenLog) {
        postViewerActivity(
          deviceId: _deviceId,
          userName: _userName,
          deviceModel: _phoneModel,
          event: 'open',
        );
      }

      final body = await _fetchFreshCatalogBody(forceFresh: forceManual);
      if (body != null && myGen >= _appliedGen) {
        _appliedGen = myGen;
        final data = toMapSafe(jsonDecode(body));
        final rawItems = toMapListSafe(data['items'] ?? data['catalog']);
        final rawHubs = toMapListSafe(data['hubs']);
        final rawHomeRows = toMapListSafe(data['homeRows']);
        HomeRowsConfig.rows = rawHomeRows;
        final serverSettings = toMapSafe(data['settings']);
        final serverTmdb = toStrSafe(
          serverSettings['tmdb_api_key'] ?? serverSettings['tmdbKey'] ?? data['tmdbKey'] ?? data['tmdb_api_key'],
        );
        if (serverTmdb.isNotEmpty) {
          EpisodeMetaStore.instance.serverTmdbKey = serverTmdb;
        }

        final Map<String, int> rootTop10Order = {};
        final rawRootTop10 = data['top10'] ?? data['top_10'];
        if (rawRootTop10 is List) {
          for (int i = 0; i < rawRootTop10.length; i++) {
            final entry = rawRootTop10[i];
            final eid = entry is Map ? toStrSafe(entry['id']) : toStrSafe(entry);
            if (eid.isNotEmpty) rootTop10Order[eid] = i + 1;
          }
        }

        final mappedCatalog = rawItems.map((m) {
          final id = toStrSafe(m['id']);
          final rootRank = rootTop10Order[id] ?? 0;
          final parsedRank = parseTop10Rank(m);
          // If the admin panel wrote an explicit top10 flag and it is OFF, the item is NOT in Top 10
          // (ignore legacy root-level top10 list / category text).
          final bool top10Off = m.containsKey('top10') && !isTruthyFlag(m['top10']) && parsedRank == 0;
          final finalRank = parsedRank > 0 ? parsedRank : (top10Off ? 0 : rootRank);
          final inTop10 = finalRank > 0 || (!top10Off && isTop10Item(m));
          return <String, dynamic>{
            ...m,
            // Admin "Hero / For You Slide" checkbox writes `featured`; when present it decides (legacy for_you ignored).
            'for_you': m.containsKey('featured') ? isTruthyFlag(m['featured']) : isTruthyFlag(m['for_you']),
            'top_10': inTop10,
            'top_10_rank': finalRank,
            'rating': toStrSafe(m['rating'] ?? m['stars'], '8.4'),
            'clearlogo': toStrSafe(m['clearlogo'] ?? m['clearLogo']),
            'hub_ids': m['hub_ids'] ?? m['hubs'] ?? <dynamic>[],
          };
        }).toList();

        final mappedHubs = rawHubs.map((h) {
          dynamic rowsVal = h['rows'] ?? h['sections'] ?? h['collections'] ?? h['lists'] ?? <dynamic>[];
          if (rowsVal is String && rowsVal.trim().startsWith('[')) {
            try {
              rowsVal = jsonDecode(rowsVal);
            } catch (_) {}
          }
          return <String, dynamic>{
            ...h,
            'logo_url': toStrSafe(h['transparent_logo'] ?? h['logo_url'] ?? h['logoUrl'] ?? h['logo']),
            'banner_url': toStrSafe(h['banner_url'] ?? h['bannerUrl'] ?? h['backdrop']),
            'rows': rowsVal,
          };
        }).toList();

        final encoded = jsonEncode({
          'catalog': mappedCatalog,
          'hubs': mappedHubs,
          'homeRows': rawHomeRows,
          'settings': serverSettings.isNotEmpty ? serverSettings : _settings,
        });

        final dir = await getTemporaryDirectory();
        await File('${dir.path}/catalog_cache.json').writeAsString(encoded, flush: true);

        final validIds = mappedCatalog.map((e) => toStrSafe(e['id'])).where((s) => s.isNotEmpty).toSet();
        await ContinueWatchingStore.pruneMissing(validIds);
        ResolvePreloadCache.instance.pruneForCatalog(mappedCatalog);

        final changed = encoded != _lastCatalogSig;
        _lastCatalogSig = encoded;

        if (mounted && (changed || forceManual || _catalog.isEmpty)) {
          setState(() {
            _blocked = false;
            _catalog = mappedCatalog;
            _hubs = mappedHubs;
            if (serverSettings.isNotEmpty) _settings = serverSettings;
          });
        }
        if (changed) {
          _kickoffBackgroundPreload(mappedCatalog, mappedHubs);
        }
      }
    } catch (_) {
      if (_catalog.isNotEmpty && _lastCatalogSig.isEmpty) {
        _kickoffBackgroundPreload(_catalog, _hubs);
      }
    } finally {
      if (!forceManual) _bgSyncRunning = false;
    }
  }

  Widget _buildSplashIntro() {
    final scaleAnim = Tween<double>(begin: 0.78, end: 1.0).animate(
      CurvedAnimation(parent: _splashCtrl, curve: Curves.easeOutBack),
    );
    final fadeAnim = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _splashCtrl, curve: const Interval(0.0, 0.65, curve: Curves.easeOut)),
    );
    return Scaffold(
      backgroundColor: const Color(0xFF06080D),
      body: Stack(
        fit: StackFit.expand,
        children: [
          Container(
            decoration: const BoxDecoration(
              gradient: RadialGradient(
                center: Alignment.center,
                radius: 0.85,
                colors: [Color(0x55E50914), Color(0xFF06080D)],
              ),
            ),
          ),
          Center(
            child: FadeTransition(
              opacity: fadeAnim,
              child: ScaleTransition(
                scale: scaleAnim,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [Color(0xFFE50914), Color(0xFF7F1D1D)],
                        ),
                        borderRadius: BorderRadius.circular(22),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x88E50914),
                            blurRadius: 32,
                            spreadRadius: 2,
                          ),
                        ],
                      ),
                      child: const Center(
                        child: Text(
                          'C',
                          style: TextStyle(
                            fontSize: 44,
                            fontWeight: FontWeight.w900,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 18),
                    const Text(
                      'CINEVAULT',
                      style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 6,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '4K HDR • DOLBY ATMOS',
                      style: TextStyle(
                        fontSize: 11,
                        letterSpacing: 3,
                        color: Colors.white54,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_splashDone || !_dataReady) {
      return _buildSplashIntro();
    }
    if (_blocked) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: FastLiquidGlass(
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.lock_rounded, size: 64, color: Color(0xFFE50914)),
                  const SizedBox(height: 16),
                  const Text('Access Removed by Admin',
                      style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 20),
                  ElevatedButton(
                    onPressed: () => _syncWithServer(forceManual: true),
                    style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE50914)),
                    child: const Text('Recheck Access', style: TextStyle(color: Colors.white)),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    if (_needWelcome) {
      return WelcomeScreen(onDone: (name, pin, tg) async {
        final p = await SharedPreferences.getInstance();
        await p.setString('user_name', name);
        await p.setString('user_tg', tg);
        await CloudSyncEngine.instance.linkNameAndPin(name, pin);
        if (mounted) {
          setState(() {
            _userName = name;
            _telegram = tg;
            _needWelcome = false;
          });
        }
        await _syncWithServer(sendOpenLog: true, forceManual: true);
      });
    }
    return MainShell(
      deviceId: _deviceId,
      userName: _userName,
      telegram: _telegram,
      phoneModel: _phoneModel,
      catalog: _catalog,
      hubs: _hubs,
      settings: _settings,
      onRefresh: () async {
        await _syncWithServer(sendOpenLog: false, forceManual: true);
        _schedulePropagationCatchUp();
      },
    );
  }
}

class WelcomeScreen extends StatefulWidget {
  final Future<void> Function(String name, String pin, String tg) onDone;
  const WelcomeScreen({super.key, required this.onDone});
  @override
  State<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends State<WelcomeScreen> {
  final _nameCtrl = TextEditingController();
  final _pinCtrl = TextEditingController();
  final _tgCtrl = TextEditingController();

  final _nameFocus = FocusNode();
  final _pinFocus = FocusNode();
  final _tgFocus = FocusNode();
  final _enterBtnFocus = FocusNode();
  String _warnMsg = '';

  void _submit() {
    final n = _nameCtrl.text.trim();
    if (n.isEmpty) {
      setState(() => _warnMsg = 'Please enter your Name first (press OK on Your Name)');
      _nameFocus.requestFocus();
      return;
    }
    if (!DeviceEnv.isDesktop) HapticFeedback.mediumImpact();
    widget.onDone(n, _pinCtrl.text.trim(), _tgCtrl.text.trim());
  }

  @override
  void initState() {
    super.initState();
    if (DeviceEnv.isTv) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _nameFocus.canRequestFocus) {
          _nameFocus.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _pinCtrl.dispose();
    _tgCtrl.dispose();
    _nameFocus.dispose();
    _pinFocus.dispose();
    _tgFocus.dispose();
    _enterBtnFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          Container(
            decoration: const BoxDecoration(
              gradient: RadialGradient(
                center: Alignment(0.0, -0.55),
                radius: 1.15,
                colors: [Color(0xFF3A0912), Color(0xFF0A0D16), Color(0xFF06080D)],
              ),
            ),
          ),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 460),
                  child: FastLiquidGlass(
                    borderRadius: 28,
                    tintAlpha: 0.14,
                    padding: const EdgeInsets.all(26),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'CINEVAULT',
                          style: TextStyle(
                            fontSize: 32,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 3,
                            color: Color(0xFFE50914),
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'Personal Cinema • 4K HDR • Dolby Atmos',
                          style: TextStyle(color: Colors.white60, fontSize: 13),
                        ),
                        const SizedBox(height: 24),
                        TvTextField(
                          controller: _nameCtrl,
                          focusNode: _nameFocus,
                          autofocus: DeviceEnv.isTv,
                          textInputAction: TextInputAction.next,
                          onSubmitted: (_) => _pinFocus.requestFocus(),
                          onMoveDown: () => _pinFocus.requestFocus(),
                          decoration: InputDecoration(
                            labelText: 'Your Name *',
                            hintText: 'Same name on Phone, TV & Laptop',
                            filled: true,
                            fillColor: Colors.white.withAlpha(15),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(16),
                              borderSide: BorderSide(color: Colors.white.withAlpha(30)),
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        TvTextField(
                          controller: _pinCtrl,
                          focusNode: _pinFocus,
                          keyboardType: TextInputType.number,
                          textInputAction: TextInputAction.next,
                          maxLength: 6,
                          onSubmitted: (_) => _tgFocus.requestFocus(),
                          onMoveUp: () => _nameFocus.requestFocus(),
                          onMoveDown: () => _tgFocus.requestFocus(),
                          decoration: InputDecoration(
                            counterText: '',
                            labelText: '4-Digit Sync PIN (Phone ↔ TV ↔ Laptop)',
                            hintText: 'e.g. 1234 (optional — auto-created if empty)',
                            filled: true,
                            fillColor: Colors.white.withAlpha(15),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(16),
                              borderSide: BorderSide(color: Colors.white.withAlpha(30)),
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        TvTextField(
                          controller: _tgCtrl,
                          focusNode: _tgFocus,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) {
                            if (!DeviceEnv.isTv) {
                              SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
                            }
                            _enterBtnFocus.requestFocus();
                          },
                          onMoveUp: () => _pinFocus.requestFocus(),
                          onMoveDown: () {
                            if (!DeviceEnv.isTv) {
                              SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
                            }
                            _enterBtnFocus.requestFocus();
                          },
                          decoration: InputDecoration(
                            labelText: 'Telegram Username (Optional)',
                            hintText: '@username',
                            filled: true,
                            fillColor: Colors.white.withAlpha(15),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(16),
                              borderSide: BorderSide(color: Colors.white.withAlpha(30)),
                            ),
                          ),
                        ),
                        if (_warnMsg.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Text(
                            _warnMsg,
                            style: const TextStyle(color: Color(0xFFFACC15), fontSize: 12, fontWeight: FontWeight.w700),
                          ),
                        ],
                        const SizedBox(height: 22),
                        LiquidTap(
                          focusNode: _enterBtnFocus,
                          onTap: _submit,
                          child: Container(
                            width: double.infinity,
                            height: 54,
                            decoration: BoxDecoration(
                              color: const Color(0xFFE50914),
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: const Center(
                              child: Text(
                                'Enter CineVault',
                                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white),
                              ),
                            ),
                          ),
                        ),
                        if (DeviceEnv.isTv) ...[
                          const SizedBox(height: 12),
                          const Center(
                            child: Text(
                              'Remote: ▲ ▼ Move • OK Type / Enter • Back Exit',
                              style: TextStyle(color: Colors.white54, fontSize: 11.5),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ================= MAIN SHELL (BUTTER 120Hz+ ZERO-LAG UI) =================

class MainShell extends StatefulWidget {
  final String deviceId;
  final String userName;
  final String telegram;
  final String phoneModel;
  final List<Map<String, dynamic>> catalog;
  final List<Map<String, dynamic>> hubs;
  final Map<String, dynamic> settings;
  final Future<void> Function() onRefresh;
  const MainShell({
    super.key,
    required this.deviceId,
    required this.userName,
    required this.telegram,
    required this.phoneModel,
    required this.catalog,
    required this.hubs,
    required this.settings,
    required this.onRefresh,
  });
  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  int _tab = 0;
  List<Map<String, dynamic>> _continueList = [];
  List<String> _myListIds = [];
  String _search = '';
  String _searchType = 'All'; // All / Movies / Series
  final TextEditingController _searchCtrl = TextEditingController();
  List<String> _recentSearches = <String>[];
  String _selectedFilter = 'All';
  bool _resumingDirect = false;
  bool _syncingManual = false;

  static const List<String> _filterChips = [
    'All',
    'Tamil',
    'Telugu',
    'Malayalam',
    'Hindi',
    'English',
    '4K IMAX',
  ];

  bool _matchesFilter(Map<String, dynamic> c) {
    if (_selectedFilter == 'All') return true;
    final lang = toStrSafe(c['languages']).toLowerCase();
    final badges = toStrSafe(c['badges']).toLowerCase();
    final quality = toStrSafe(c['quality']).toLowerCase();
    final title = toStrSafe(c['title']).toLowerCase();
    final genres = toStrSafe(c['genres']).toLowerCase();
    final combined = '$lang $badges $quality $title $genres';
    if (_selectedFilter == '4K IMAX') {
      return combined.contains('4k') ||
          combined.contains('2160') ||
          combined.contains('imax') ||
          combined.contains('dv') ||
          combined.contains('dolby') ||
          combined.contains('uhd');
    }
    return combined.contains(_selectedFilter.toLowerCase());
  }

  void _triggerSurpriseMe() {
    final pool = widget.catalog.where(_matchesFilter).toList();
    final source = pool.isNotEmpty ? pool : widget.catalog;
    if (source.isEmpty) return;
    HapticFeedback.mediumImpact();
    final picked = source[Random().nextInt(source.length)];
    _openDetail(picked);
  }

  @override
  void initState() {
    super.initState();
    _loadLocalPrefs();
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkUpdate());
  }

  @override
  void didUpdateWidget(covariant MainShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.catalog, widget.catalog)) {
      _loadLocalPrefs();
    }
  }

  Future<void> _loadLocalPrefs() async {
    final p = await SharedPreferences.getInstance();
    final cwList = await ContinueWatchingStore.loadAll();
    if (!mounted) return;
    setState(() {
      _continueList = cwList;
      _myListIds = p.getStringList('my_list') ?? <String>[];
      _recentSearches = p.getStringList('recent_searches') ?? <String>[];
    });
  }

  @override
  void didUpdateWidget(covariant MainShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (toStrSafe(oldWidget.settings['latest_version']) != toStrSafe(widget.settings['latest_version']) ||
        toStrSafe(oldWidget.settings['apk_url']) != toStrSafe(widget.settings['apk_url'])) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _checkUpdate();
      });
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _rememberSearch(String raw) async {
    final q = raw.trim();
    if (q.length < 2) return;
    final next = <String>[q, ..._recentSearches.where((e) => e.toLowerCase() != q.toLowerCase())];
    if (next.length > 8) next.removeRange(8, next.length);
    if (mounted) setState(() => _recentSearches = next);
    try {
      final p = await SharedPreferences.getInstance();
      await p.setStringList('recent_searches', next);
    } catch (_) {}
  }

  Future<void> _clearRecentSearches() async {
    if (mounted) setState(() => _recentSearches = <String>[]);
    try {
      final p = await SharedPreferences.getInstance();
      await p.remove('recent_searches');
    } catch (_) {}
  }

  Widget _searchChip(String label, bool selected, VoidCallback onTap, {IconData? icon}) {
    return LiquidTap(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          color: selected ? Colors.white : Colors.white.withAlpha(16),
          border: Border.all(color: selected ? Colors.white : Colors.white.withAlpha(36)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: selected ? Colors.black : Colors.white70),
              const SizedBox(width: 5),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: selected ? Colors.black : Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _toggleMyList(String id) async {
    if (id.isEmpty) return;
    HapticFeedback.selectionClick();
    final p = await SharedPreferences.getInstance();
    setState(() {
      if (_myListIds.contains(id)) {
        _myListIds.remove(id);
      } else {
        _myListIds.add(id);
      }
    });
    await p.setStringList('my_list', _myListIds);
    CloudSyncEngine.instance.schedulePush();
  }

  Future<void> _removeContinue(String id) async {
    await ContinueWatchingStore.removeById(id);
    await _loadLocalPrefs();
  }

  Future<void> _resumeContinueDirect(Map<String, dynamic> cwInput) async {
    if (_resumingDirect) return;
    final cwId = toStrSafe(cwInput['id']);
    final cw = ContinueWatchingStore.findByIdSync(cwId) ?? cwInput;
    final item = widget.catalog.firstWhere(
      (c) => toStrSafe(c['id']) == cwId,
      orElse: () => <String, dynamic>{},
    );
    if (item.isEmpty) return;

    setState(() => _resumingDirect = true);
    try {
      final serverSeasons = toMapListSafe(item['seasons']);
      final savedServerSeasonIdx = toIntSafe(cw['server_season_idx'], 0);
      final useSeason = serverSeasons.isNotEmpty &&
          savedServerSeasonIdx >= 0 &&
          savedServerSeasonIdx < serverSeasons.length;

      final folderId = useSeason
          ? toStrSafe(serverSeasons[savedServerSeasonIdx]['folderId'])
          : toStrSafe(item['streamUrl']);
      final password = useSeason
          ? toStrSafe(serverSeasons[savedServerSeasonIdx]['password'] ?? item['password'])
          : toStrSafe(item['password']);
      final tfList = toMapListSafe(item['targetFiles']);
      final tfIds = useSeason
          ? <String>[]
          : tfList.map((e) => toStrSafe(e['id'])).where((s) => s.isNotEmpty).toList();
      final tfNames = useSeason
          ? <String>[]
          : tfList.map((e) => toStrSafe(e['name'])).where((s) => s.isNotEmpty).toList();

      final resolved = await ResolvePreloadCache.instance.resolveAndCache(
        folderId: folderId,
        password: password,
        tfIds: tfIds,
        tfNames: tfNames,
      );

      if (!mounted) return;
      if (resolved == null || resolved.rawFiles.isEmpty) {
        await _openDetail(item);
        return;
      }

      final allGroups = MediaGrouper.groupFiles(resolved.rawFiles, toStrSafe(item['title'], 'Play'));
      if (allGroups.isEmpty) {
        await _openDetail(item);
        return;
      }

      final savedSeason = toIntSafe(cw['season'], 0);
      final savedEpisode = toIntSafe(cw['episode'], 0);
      final savedEpIdx = toIntSafe(cw['ep_idx'], 0);
      final savedQuality = toStrSafe(cw['quality']);
      final savedVarIdx = toIntSafe(cw['var_idx'], 0);
      final savedPos = toIntSafe(cw['pos'], 0);

      List<EpisodeGroup> playlist = allGroups;
      final epOnly = allGroups.where((g) => g.isEpisode).toList();
      if (epOnly.isNotEmpty) {
        if (savedSeason > 0) {
          final sameSeason = epOnly.where((g) => g.season == savedSeason).toList();
          playlist = sameSeason.isNotEmpty ? sameSeason : epOnly;
        } else {
          playlist = epOnly;
        }
      }

      int targetEpIdx = 0;
      if (savedEpisode > 0) {
        final match = playlist.indexWhere(
          (g) => g.episode == savedEpisode && (savedSeason == 0 || g.season == savedSeason),
        );
        targetEpIdx = match != -1 ? match : savedEpIdx.clamp(0, playlist.length - 1).toInt();
      } else {
        targetEpIdx = savedEpIdx.clamp(0, playlist.length - 1).toInt();
      }

      final chosenEp = playlist[targetEpIdx];
      int targetVarIdx = chosenEp.defaultVariantIndex;
      if (savedQuality.isNotEmpty) {
        final qMatch = chosenEp.variants.indexWhere((v) => v.qualityLabel == savedQuality);
        if (qMatch != -1) {
          targetVarIdx = qMatch;
        }
      } else if (cw['var_idx'] != null) {
        targetVarIdx = savedVarIdx.clamp(0, max(0, chosenEp.variants.length - 1)).toInt();
      }

      final relayList = (widget.settings['relay_pool'] is List)
          ? (widget.settings['relay_pool'] as List).map((e) => e.toString()).toList()
          : <String>[];

      final seasonNumForMeta = savedSeason > 0 ? savedSeason : (chosenEp.season > 0 ? chosenEp.season : 1);
      final cachedMeta = EpisodeMetaStore.instance.getCachedSync(cwId, seasonNumForMeta) ?? const <int, EpisodeMeta>{};

      await pushCinematic<void>(
        context,
        CinePlayerScreen(
          item: item,
          episodes: playlist,
          startEpisodeIndex: targetEpIdx,
          startVariantIndex: targetVarIdx,
          serverSeasonIndex: useSeason ? savedServerSeasonIdx : 0,
          initialSeekPosition: savedPos > 2 ? Duration(seconds: savedPos) : null,
          episodeMeta: cachedMeta,
          token: resolved.token,
          relays: relayList,
          deviceId: widget.deviceId,
          userName: widget.userName,
          phoneModel: widget.phoneModel,
        ),
      );
      await _loadLocalPrefs();
    } finally {
      if (mounted) setState(() => _resumingDirect = false);
    }
  }

  void _checkUpdate({bool manual = false}) {
    final String latest = toStrSafe(widget.settings['latest_version'], APP_VERSION);
    final String apkUrl = toStrSafe(widget.settings['apk_url']);
    final bool hasUpdate = apkUrl.isNotEmpty && AppUpdater.isNewer(latest, APP_VERSION);
    if (!hasUpdate) {
      if (manual && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('You are on the latest version')),
        );
      }
      return;
    }
    if (!manual && AppUpdater.promptShown) return;
    AppUpdater.promptShown = true;
    final bool force = isTruthyFlag(widget.settings['force_update']);
    final String notes = toStrSafe(widget.settings['update_notes'], 'New version ready');
    showDialog<void>(
      context: context,
      barrierDismissible: !force,
      builder: (dctx) => PopScope(
        canPop: !force,
        child: AlertDialog(
          backgroundColor: const Color(0xFF141824),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
          title: Text('Update Available (v$latest)'),
          content: Text(notes),
          actions: [
            if (!force) TextButton(onPressed: () => Navigator.pop(dctx), child: const Text('Later')),
            ElevatedButton(
              autofocus: true,
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE50914)),
              onPressed: () {
                Navigator.pop(dctx);
                AppUpdater.install(context, apkUrl);
              },
              child: Text(Platform.isAndroid ? 'Update Now' : 'Download', style: const TextStyle(color: Colors.white)),
            ),
          ],
        ),
      ),
    );
  }

  void _openRequestDialog() {
    final tCtrl = TextEditingController();
    final nCtrl = TextEditingController();
    TvRemoteController.enterModal();
    showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: const Color(0xFF121622),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: const Text('Request Movie / Series'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TvTextField(
              controller: tCtrl,
              autofocus: DeviceEnv.isTv,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(labelText: 'Title & Year'),
            ),
            const SizedBox(height: 8),
            TvTextField(
              controller: nCtrl,
              textInputAction: TextInputAction.done,
              decoration: const InputDecoration(labelText: 'Quality / Language (Optional)'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogCtx), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE50914)),
            onPressed: () async {
              if (tCtrl.text.trim().isEmpty) return;
              await postViewerActivity(
                deviceId: widget.deviceId,
                userName: widget.userName,
                deviceModel: widget.phoneModel,
                event: 'request',
                title: tCtrl.text.trim(),
                quality: nCtrl.text.trim(),
              );
              if (mounted) {
                Navigator.pop(dialogCtx);
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('Request sent to Admin!')));
              }
            },
            child: const Text('Submit', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    ).whenComplete(TvRemoteController.exitModal);
  }

  Future<void> _openDetail(Map<String, dynamic> item, {String? heroTag}) async {
    final itemId = toStrSafe(item['id']);
    final relayList = (widget.settings['relay_pool'] is List)
        ? (widget.settings['relay_pool'] as List).map((e) => e.toString()).toList()
        : <String>[];
    await pushCinematic<void>(
      context,
      DetailScreen(
        item: item,
        allCatalog: widget.catalog,
        heroTag: heroTag,
        deviceId: widget.deviceId,
        userName: widget.userName,
        phoneModel: widget.phoneModel,
        relays: relayList,
        inMyList: _myListIds.contains(itemId),
        onToggleMyList: () => _toggleMyList(itemId),
        onOpenOther: (other, tag) => _openDetail(other, heroTag: tag),
      ),
    );
    _loadLocalPrefs();
  }

  Future<void> _triggerManualRefresh() async {
    if (_syncingManual) return;
    setState(() => _syncingManual = true);
    await Future.wait([
      widget.onRefresh(),
      CloudSyncEngine.instance.pullAndMerge(force: true),
    ]);
    await _loadLocalPrefs();
    if (mounted) {
      setState(() => _syncingManual = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Synced live • ${widget.catalog.length} titles'),
          duration: const Duration(milliseconds: 1200),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      _buildHome(),
      _buildSearch(),
      DownloadsTab(
        deviceId: widget.deviceId,
        userName: widget.userName,
        phoneModel: widget.phoneModel,
      ),
      SettingsTab(
        userName: widget.userName,
        telegram: widget.telegram,
        deviceId: widget.deviceId,
        onRequest: _openRequestDialog,
        onCheckUpdate: () => _checkUpdate(manual: true),
        onSyncUpdated: _loadLocalPrefs,
      ),
    ];

    final bool useTvRail = DeviceEnv.isTv || MediaQuery.sizeOf(context).width >= 840;

    return Scaffold(
      extendBody: !useTvRail,
      body: Stack(
        children: [
          if (useTvRail)
            Row(
              children: [
                _TvDesktopSidebar(
                  selectedIndex: _tab,
                  onSelect: (i) {
                    if (!DeviceEnv.isDesktop) HapticFeedback.selectionClick();
                    setState(() => _tab = i);
                  },
                ),
                Expanded(
                  child: IndexedStack(
                    index: _tab,
                    children: List.generate(
                      pages.length,
                      (idx) => ExcludeFocus(excluding: _tab != idx, child: pages[idx]),
                    ),
                  ),
                ),
              ],
            )
          else
            IndexedStack(
              index: _tab,
              children: List.generate(
                pages.length,
                (idx) => ExcludeFocus(excluding: _tab != idx, child: pages[idx]),
              ),
            ),
          if (_resumingDirect)
            Container(
              color: Colors.black.withAlpha(130),
              child: const Center(
                child: FastLiquidGlass(
                  borderRadius: 20,
                  padding: EdgeInsets.symmetric(horizontal: 22, vertical: 16),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2.5, color: Color(0xFFE50914)),
                      ),
                      SizedBox(width: 12),
                      Text('Resuming...', style: TextStyle(fontWeight: FontWeight.w800)),
                    ],
                  ),
                ),
              ),
            ),
          if (!useTvRail)
            Positioned(
              left: 18,
              right: 18,
              bottom: 14 + MediaQuery.of(context).padding.bottom,
              child: _LiquidGlassDock(
                selectedIndex: _tab,
                onSelect: (i) {
                  HapticFeedback.selectionClick();
                  setState(() => _tab = i);
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHome() {
    final filteredCatalog = widget.catalog.where(_matchesFilter).toList();

    final forYou = filteredCatalog.where((c) => c['for_you'] == true).toList();
    final seenIds = <String>{};
    final deckItems = <Map<String, dynamic>>[];
    for (final c in forYou) {
      final id = toStrSafe(c['id']);
      if (seenIds.add(id)) deckItems.add(c);
    }
    // Fallback filler only when NO item is ticked as Hero (otherwise un-ticked titles keep coming back into the slide).
    if (deckItems.isEmpty) {
      for (final c in filteredCatalog) {
        if (deckItems.length >= 8) break;
        final id = toStrSafe(c['id']);
        if (seenIds.add(id)) deckItems.add(c);
      }
    }

    final top10Raw = filteredCatalog.where((c) => isTop10Item(c)).toList();
    top10Raw.sort((a, b) {
      final ra = parseTop10Rank(a);
      final rb = parseTop10Rank(b);
      if (ra > 0 && rb > 0) return ra.compareTo(rb);
      if (ra > 0) return -1;
      if (rb > 0) return 1;
      return 0;
    });
    final top10Items = top10Raw.take(10).toList();
    // Admin adds new titles at the front of the catalog, so the first items are the newest.
    final List<Map<String, dynamic>> recentItems =
        (_selectedFilter == 'All' && filteredCatalog.length >= 8) ? filteredCatalog.take(12).toList() : <Map<String, dynamic>>[];

    final movies = filteredCatalog.where((c) => toStrSafe(c['type'], 'movie') == 'movie').toList();
    final series = filteredCatalog.where((c) => toStrSafe(c['type']) == 'series').toList();
    final liveCatalogIds = widget.catalog.map((c) => toStrSafe(c['id'])).toSet();
    final liveContinueList = _continueList.where((cw) => liveCatalogIds.contains(toStrSafe(cw['id']))).toList();
    final myList = widget.catalog.where((c) => _myListIds.contains(toStrSafe(c['id']))).toList();

    Widget continueSliver(String title) {
      return SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 24, 16, 12),
                      child: Text(
                        title,
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                      ),
                    ),
                    SizedBox(
                      height: 166,
                      child: ListView.separated(
                        cacheExtent: 800,
                        physics: const BouncingScrollPhysics(),
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        scrollDirection: Axis.horizontal,
                        itemCount: liveContinueList.length,
                        separatorBuilder: (_, __) => const SizedBox(width: 12),
                        itemBuilder: (_, i) {
                          final cw = liveContinueList[i];
                          final pos = toIntSafe(cw['pos'], 0);
                          final dur = toIntSafe(cw['dur'], 1);
                          final remMin = max(1, ((dur - pos) / 60).round());
                          final double frac = (pos / max(1, dur)).clamp(0.0, 1.0).toDouble();
                          final cwId = toStrSafe(cw['id']);
                          return RepaintBoundary(
                            child: LiquidTap(
                              onTap: () => _resumeContinueDirect(cw),
                              child: SizedBox(
                                width: 220,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(14),
                                      child: Stack(
                                        children: [
                                          CineImage(
                                            url: toStrSafe(cw['backdrop']),
                                            width: 220,
                                            height: 118,
                                            fit: BoxFit.cover,
                                          ),
                                          Positioned.fill(
                                            child: Container(
                                              decoration: BoxDecoration(
                                                gradient: LinearGradient(
                                                  begin: Alignment.topCenter,
                                                  end: Alignment.bottomCenter,
                                                  colors: [Colors.transparent, Colors.black.withAlpha(175)],
                                                ),
                                              ),
                                            ),
                                          ),
                                          const Positioned.fill(
                                            child: Center(
                                              child: FastLiquidGlass(
                                                borderRadius: 30,
                                                padding: EdgeInsets.all(10),
                                                child: Icon(Icons.play_arrow_rounded, size: 24, color: Colors.white),
                                              ),
                                            ),
                                          ),
                                          Positioned(
                                            right: 8,
                                            bottom: 10,
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                              decoration: BoxDecoration(
                                                color: Colors.black.withAlpha(185),
                                                borderRadius: BorderRadius.circular(6),
                                              ),
                                              child: Text(
                                                fmtDuration(Duration(seconds: pos)),
                                                style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w800),
                                              ),
                                            ),
                                          ),
                                          Positioned(
                                            left: 0,
                                            right: 0,
                                            bottom: 0,
                                            child: LinearProgressIndicator(
                                              value: frac,
                                              minHeight: 3.5,
                                              backgroundColor: Colors.white24,
                                              color: const Color(0xFFE50914),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                toStrSafe(cw['subtitle'] ?? cw['title']),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                                              ),
                                              Text(
                                                '${remMin}m left • Tap to resume',
                                                style: const TextStyle(fontSize: 11, color: Colors.white54),
                                              ),
                                            ],
                                          ),
                                        ),
                                        PopupMenuButton<String>(
                                          padding: EdgeInsets.zero,
                                          iconSize: 18,
                                          color: const Color(0xFF141824),
                                          onSelected: (val) {
                                            if (val == 'rm') {
                                              _removeContinue(cwId);
                                            } else if (val == 'info') {
                                              final item = widget.catalog.firstWhere(
                                                (c) => toStrSafe(c['id']) == cwId,
                                                orElse: () => <String, dynamic>{},
                                              );
                                              if (item.isNotEmpty) _openDetail(item);
                                            }
                                          },
                                          itemBuilder: (_) => const [
                                            PopupMenuItem<String>(value: 'info', child: Text('View Details')),
                                            PopupMenuItem<String>(value: 'rm', child: Text('Remove')),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              );
    }

    List<Widget> hubRowSlivers() {
              final hubRowsOnHome = <Widget>[];
              for (int hIdx = 0; hIdx < widget.hubs.length; hIdx++) {
                final hub = widget.hubs[hIdx];
                final extracted = StudioHubHelper.extractHubRows(hub, filteredCatalog);
                for (final r in extracted) {
                  hubRowsOnHome.add(
                    SliverToBoxAdapter(
                      child: _posterRow(
                        r.title,
                        'homehub_${hIdx}_${r.rowIndex}',
                        r.items,
                        onTitleTap: () {
                          pushCinematic<void>(
                            context,
                            HubScreen(
                              hub: hub,
                              catalog: widget.catalog,
                              onTapItem: (it, tag) => _openDetail(it, heroTag: tag),
                            ),
                          );
                        },
                      ),
                    ),
                  );
                }
              }
              return hubRowsOnHome;
    }

    String rowTitle(Map<String, dynamic> r, String fallback) {
      final t = toStrSafe(r['title']).trim();
      return (t.isEmpty ? fallback : t).replaceAll('{name}', widget.userName);
    }

    final List<Widget> rowSlivers = <Widget>[];
    final List<Map<String, dynamic>> rowCfg = HomeRowsConfig.rows;
    if (rowCfg.isEmpty) {
      // Default order (no admin configuration)
      if (liveContinueList.isNotEmpty) rowSlivers.add(continueSliver('Continue Watching for ${widget.userName}'));
      if (top10Items.isNotEmpty) rowSlivers.add(SliverToBoxAdapter(child: _top10Row(top10Items)));
      if (recentItems.isNotEmpty) rowSlivers.add(SliverToBoxAdapter(child: _posterRow('Recently Added', 'recent', recentItems)));
      if (myList.isNotEmpty) rowSlivers.add(SliverToBoxAdapter(child: _posterRow('My List', 'mylist', myList)));
      rowSlivers.addAll(hubRowSlivers());
      if (movies.isNotEmpty) rowSlivers.add(SliverToBoxAdapter(child: _posterRow('Movies For You', 'movies', movies)));
      if (series.isNotEmpty) rowSlivers.add(SliverToBoxAdapter(child: _posterRow('Binge-Worthy Series', 'series', series)));
    } else {
      // Admin panel decides which rows show, their headings and their order
      final Map<String, Map<String, dynamic>> byId = <String, Map<String, dynamic>>{
        for (final c in filteredCatalog) toStrSafe(c['id']): c,
      };
      for (final r in rowCfg) {
        if (r['enabled'] == false) continue;
        final String kind = toStrSafe(r['kind']);
        final String key = toStrSafe(r['key']);
        if (kind == 'custom') {
          final List<Map<String, dynamic>> items = <Map<String, dynamic>>[];
          final dynamic rawIds = r['itemIds'];
          if (rawIds is List) {
            for (final v in rawIds) {
              final it = byId[toStrSafe(v)];
              if (it != null) items.add(it);
            }
          }
          if (items.isNotEmpty) {
            rowSlivers.add(SliverToBoxAdapter(child: _posterRow(rowTitle(r, 'Picks'), 'cust_${toStrSafe(r['id'])}', items)));
          }
        } else if (key == 'continue') {
          if (liveContinueList.isNotEmpty) {
            rowSlivers.add(continueSliver(rowTitle(r, 'Continue Watching for ${widget.userName}')));
          }
        } else if (key == 'top10') {
          if (top10Items.isNotEmpty) {
            rowSlivers.add(SliverToBoxAdapter(child: _top10Row(top10Items, rowTitle(r, 'Top 10 Today'))));
          }
        } else if (key == 'recent') {
          if (recentItems.isNotEmpty) {
            rowSlivers.add(SliverToBoxAdapter(child: _posterRow(rowTitle(r, 'Recently Added'), 'recent', recentItems)));
          }
        } else if (key == 'mylist') {
          if (myList.isNotEmpty) {
            rowSlivers.add(SliverToBoxAdapter(child: _posterRow(rowTitle(r, 'My List'), 'mylist', myList)));
          }
        } else if (key == 'hubs') {
          rowSlivers.addAll(hubRowSlivers());
        } else if (key == 'movies') {
          if (movies.isNotEmpty) {
            rowSlivers.add(SliverToBoxAdapter(child: _posterRow(rowTitle(r, 'Movies For You'), 'movies', movies)));
          }
        } else if (key == 'series') {
          if (series.isNotEmpty) {
            rowSlivers.add(SliverToBoxAdapter(child: _posterRow(rowTitle(r, 'Binge-Worthy Series'), 'series', series)));
          }
        }
      }
    }

    return RefreshIndicator(
      color: const Color(0xFFE50914),
      backgroundColor: const Color(0xFF141824),
      onRefresh: () async {
        await widget.onRefresh();
        await _loadLocalPrefs();
      },
      child: CustomScrollView(
        cacheExtent: 1200,
        physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
        slivers: [
          SliverAppBar(
            floating: true,
            snap: true,
            backgroundColor: const Color(0xE806080D),
            elevation: 0,
            toolbarHeight: 60,
            title: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xFFE50914), Color(0xFF991B1B)],
                    ),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Center(
                    child: Text('C',
                        style: TextStyle(fontWeight: FontWeight.w900, fontSize: 17, color: Colors.white)),
                  ),
                ),
                const SizedBox(width: 10),
                const Text(
                  'CINEVAULT',
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    letterSpacing: 2.2,
                    fontSize: 18,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
            actions: [
              LiquidTap(
                onTap: _triggerSurpriseMe,
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4, vertical: 10),
                  child: FastLiquidGlass(
                    borderRadius: 12,
                    padding: EdgeInsets.all(7),
                    child: Icon(Icons.shuffle_rounded, size: 16, color: Colors.white),
                  ),
                ),
              ),
              LiquidTap(
                onTap: _triggerManualRefresh,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                  child: FastLiquidGlass(
                    borderRadius: 12,
                    padding: const EdgeInsets.all(7),
                    child: _syncingManual
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                          )
                        : const Icon(Icons.sync_rounded, size: 16, color: Colors.white),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 12, left: 2),
                child: LiquidTap(
                  onTap: _openRequestDialog,
                  child: const FastLiquidGlass(
                    borderRadius: 14,
                    padding: EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.auto_awesome_rounded, size: 15, color: Colors.white),
                        SizedBox(width: 5),
                        Text('Request', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (widget.catalog.isEmpty)
            SliverToBoxAdapter(child: _loadingPlaceholder())
          else ...[
            SliverToBoxAdapter(
              child: SizedBox(
                height: 44,
                child: ListView.separated(
                  physics: const BouncingScrollPhysics(),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  scrollDirection: Axis.horizontal,
                  itemCount: _filterChips.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (_, idx) {
                    final label = _filterChips[idx];
                    final selected = _selectedFilter == label;
                    return LiquidTap(
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() => _selectedFilter = label);
                      },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 180),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(18),
                          color: selected ? Colors.white : Colors.white.withAlpha(16),
                          border: Border.all(
                            color: selected ? Colors.white : Colors.white.withAlpha(36),
                          ),
                        ),
                        child: Text(
                          label,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                            color: selected ? Colors.black : Colors.white,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
            if (filteredCatalog.isEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 64, horizontal: 24),
                  child: Column(
                    children: [
                      const Icon(Icons.movie_filter_rounded, size: 44, color: Colors.white38),
                      const SizedBox(height: 10),
                      Text(
                        'No $_selectedFilter titles yet',
                        style: const TextStyle(color: Colors.white60, fontSize: 15, fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 12),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE50914)),
                        onPressed: () => setState(() => _selectedFilter = 'All'),
                        child: const Text('Show All Titles', style: TextStyle(color: Colors.white)),
                      ),
                    ],
                  ),
                ),
              ),
            if (deckItems.isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: JioHotstarHeroCarousel(
                    key: ValueKey<String>(deckItems.map((e) => toStrSafe(e['id'])).join(',')),
                    items: deckItems,
                    myListIds: _myListIds,
                    onWatch: (it, tag) => _openDetail(it, heroTag: tag),
                    onToggleList: _toggleMyList,
                  ),
                ),
              ),
            if (widget.hubs.isNotEmpty)
              SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.fromLTRB(16, 22, 16, 12),
                      child: Text(
                        'Studios & Universes',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, letterSpacing: 0.3),
                      ),
                    ),
                    SizedBox(
                      height: 86,
                      child: ListView.separated(
                        cacheExtent: 800,
                        physics: const BouncingScrollPhysics(),
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        scrollDirection: Axis.horizontal,
                        itemCount: widget.hubs.length,
                        separatorBuilder: (_, __) => const SizedBox(width: 12),
                        itemBuilder: (_, i) {
                          final h = widget.hubs[i];
                          final hubLogo = StudioHubHelper.resolveLogoUrl(h);
                          final hubName = toStrSafe(h['name']);
                          final accent = StudioHubHelper.accentColor(h);
                          return RepaintBoundary(
                            child: LiquidTap(
                              onTap: () {
                                pushCinematic<void>(
                                  context,
                                  HubScreen(
                                    hub: h,
                                    catalog: widget.catalog,
                                    onTapItem: (it, tag) => _openDetail(it, heroTag: tag),
                                  ),
                                );
                              },
                              child: Container(
                                width: 138,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(18),
                                  gradient: LinearGradient(
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                    colors: [
                                      accent.withAlpha(76),
                                      const Color(0xFF121726),
                                      const Color(0xFF0A0D16),
                                    ],
                                  ),
                                  border: Border.all(color: accent.withAlpha(115), width: 1.1),
                                ),
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(17),
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      if (toStrSafe(h['banner_url']).isNotEmpty)
                                        Opacity(
                                          opacity: 0.24,
                                          child: CineImage(
                                            url: toStrSafe(h['banner_url']),
                                            width: 138,
                                            height: 86,
                                            fit: BoxFit.cover,
                                          ),
                                        ),
                                      Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                                        child: hubLogo.isNotEmpty
                                            ? CineImage(
                                                url: hubLogo,
                                                width: 110,
                                                fit: BoxFit.contain,
                                                fallback: Center(
                                                  child: Text(
                                                    hubName.toUpperCase(),
                                                    textAlign: TextAlign.center,
                                                    style: const TextStyle(
                                                      fontWeight: FontWeight.w900,
                                                      letterSpacing: 1.4,
                                                      fontSize: 13,
                                                    ),
                                                  ),
                                                ),
                                              )
                                            : Center(
                                                child: Text(
                                                  hubName.toUpperCase(),
                                                  textAlign: TextAlign.center,
                                                  style: const TextStyle(
                                                    fontWeight: FontWeight.w900,
                                                    letterSpacing: 1.4,
                                                    fontSize: 13,
                                                  ),
                                                ),
                                              ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ...rowSlivers,
            const SliverToBoxAdapter(child: SizedBox(height: 110)),
          ],
        ],
      ),
    );
  }

  Widget _top10Row(List<Map<String, dynamic>> items, [String title = 'Top 10 Today']) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 22, 16, 12),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFFE50914),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text(
                  'TOP 10',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 1.0,
                    color: Colors.white,
                  ),
                ),
              ),
              const SizedBox(width: 9),
              Text(
                title,
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 196,
          child: ListView.separated(
            cacheExtent: 900,
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            scrollDirection: Axis.horizontal,
            itemCount: items.length,
            separatorBuilder: (_, __) => const SizedBox(width: 10),
            itemBuilder: (_, i) {
              final it = items[i];
              final rank = i + 1;
              final rankStr = '$rank';
              final tag = 'hero_top10_${toStrSafe(it['id'])}_$i';
              return RepaintBoundary(
                child: LiquidTap(
                  onTap: () => _openDetail(it, heroTag: tag),
                  child: SizedBox(
                    width: rank >= 10 ? 186 : 168,
                    height: 196,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned(
                          left: 0,
                          bottom: -8,
                          child: Stack(
                            children: [
                              Text(
                                rankStr,
                                style: TextStyle(
                                  fontSize: rank >= 10 ? 86 : 104,
                                  fontWeight: FontWeight.w900,
                                  height: 0.9,
                                  letterSpacing: rank >= 10 ? -6 : -2,
                                  foreground: Paint()
                                    ..style = PaintingStyle.stroke
                                    ..strokeWidth = 3.2
                                    ..color = Colors.white.withAlpha(175),
                                ),
                              ),
                              Text(
                                rankStr,
                                style: TextStyle(
                                  fontSize: rank >= 10 ? 86 : 104,
                                  fontWeight: FontWeight.w900,
                                  height: 0.9,
                                  letterSpacing: rank >= 10 ? -6 : -2,
                                  color: const Color(0xFF0A0D16),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Positioned(
                          right: 0,
                          top: 4,
                          bottom: 6,
                          child: Hero(
                            tag: tag,
                            child: Material(
                              color: Colors.transparent,
                              child: Container(
                                width: 124,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(color: Colors.white.withAlpha(32)),
                                ),
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(13),
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      CineImage(
                                        url: toStrSafe(it['poster']),
                                        width: 124,
                                        height: 186,
                                        fit: BoxFit.cover,
                                        fallback: Container(
                                          color: const Color(0xFF151926),
                                          padding: const EdgeInsets.all(10),
                                          child: Center(
                                            child: Text(
                                              toStrSafe(it['title']),
                                              textAlign: TextAlign.center,
                                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                                            ),
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        top: 6,
                                        left: 6,
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFE50914),
                                            borderRadius: BorderRadius.circular(6),
                                          ),
                                          child: Text(
                                            '#$rank',
                                            style: const TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w900,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                      ),
                                      if (toStrSafe(it['rating']).isNotEmpty)
                                        Positioned(
                                          top: 6,
                                          right: 6,
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: Colors.black.withAlpha(185),
                                              borderRadius: BorderRadius.circular(6),
                                            ),
                                            child: Text(
                                              '★ ${toStrSafe(it['rating'])}',
                                              style: const TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.bold,
                                                color: Color(0xFFFACC15),
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _posterRow(
    String title,
    String rowKey,
    List<Map<String, dynamic>> items, {
    VoidCallback? onTitleTap,
  }) {
    final screenW = MediaQuery.sizeOf(context).width;
    final double cardW = ((screenW - 44) / 3.08).clamp(112.0, 148.0).toDouble();
    final double cardH = (cardW * 1.48).roundToDouble();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 22, 16, 10),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTitleTap,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800, letterSpacing: 0.1),
                  ),
                ),
                if (onTitleTap != null)
                  const Icon(Icons.chevron_right_rounded, size: 22, color: Colors.white60),
              ],
            ),
          ),
        ),
        SizedBox(
          height: cardH,
          child: ListView.separated(
            cacheExtent: 900,
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            scrollDirection: Axis.horizontal,
            itemCount: items.length,
            separatorBuilder: (_, __) => const SizedBox(width: 8),
            itemBuilder: (_, i) {
              final it = items[i];
              final tag = 'hero_${rowKey}_${toStrSafe(it['id'])}_$i';
              return RepaintBoundary(
                child: LiquidTap(
                  onTap: () => _openDetail(it, heroTag: tag),
                  child: Hero(
                    tag: tag,
                    child: Material(
                      color: Colors.transparent,
                      child: Container(
                        width: cardW,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(color: Colors.white.withAlpha(20)),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              CineImage(
                                url: toStrSafe(it['poster']),
                                width: cardW,
                                height: cardH,
                                fit: BoxFit.cover,
                                fallback: Container(
                                  color: const Color(0xFF151926),
                                  padding: const EdgeInsets.all(10),
                                  child: Center(
                                    child: Text(
                                      toStrSafe(it['title']),
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                ),
                              ),
                              if (toStrSafe(it['rating']).isNotEmpty)
                                Positioned(
                                  top: 5,
                                  right: 5,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: Colors.black.withAlpha(180),
                                      borderRadius: BorderRadius.circular(5),
                                    ),
                                    child: Text(
                                      '★ ${toStrSafe(it['rating'])}',
                                      style: const TextStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.bold,
                                        color: Color(0xFFFACC15),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildSearch() {
    final q = _search.toLowerCase();
    final hits = widget.catalog.where((c) {
      final String t = toStrSafe(c['type'], 'movie');
      if (_searchType == 'Movies' && t != 'movie') return false;
      if (_searchType == 'Series' && t != 'series') return false;
      return toStrSafe(c['title']).toLowerCase().contains(q) ||
          toStrSafe(c['genres']).toLowerCase().contains(q) ||
          toStrSafe(c['languages']).toLowerCase().contains(q);
    }).toList();
    return SafeArea(
      bottom: false,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
            child: FastLiquidGlass(
              borderRadius: 18,
              tintAlpha: 0.12,
              child: TvTextField(
                controller: _searchCtrl,
                textInputAction: TextInputAction.search,
                onChanged: (v) => setState(() => _search = v),
                // On TV, passing onSubmitted stops TvTextField from re-focusing itself; recent searches are saved on result tap there.
                onSubmitted: DeviceEnv.isTv ? null : (v) => _rememberSearch(v),
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search_rounded, color: Colors.white70),
                  hintText: 'Search movies, series, Marvel, genres...',
                  hintStyle: TextStyle(color: Colors.white38),
                  border: InputBorder.none,
                  contentPadding: EdgeInsets.symmetric(horizontal: 14, vertical: 15),
                ),
              ),
            ),
          ),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                for (final t in const ['All', 'Movies', 'Series'])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: _searchChip(t, _searchType == t, () => setState(() => _searchType = t)),
                  ),
              ],
            ),
          ),
          if (_search.trim().isEmpty && _recentSearches.isNotEmpty)
            SizedBox(
              height: 48,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                children: [
                  for (final r in _recentSearches)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: _searchChip(r, false, () {
                        _searchCtrl.text = r;
                        _searchCtrl.selection = TextSelection.collapsed(offset: r.length);
                        setState(() => _search = r);
                      }, icon: Icons.history_rounded),
                    ),
                  _searchChip('Clear', false, _clearRecentSearches, icon: Icons.close_rounded),
                ],
              ),
            ),
          Expanded(
            child: GridView.builder(
              cacheExtent: 900,
              physics: const BouncingScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 110),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: MediaQuery.sizeOf(context).width >= 1100
                    ? 6
                    : (MediaQuery.sizeOf(context).width >= 760 ? 5 : 3),
                childAspectRatio: 0.65,
                mainAxisSpacing: 11,
                crossAxisSpacing: 11,
              ),
              itemCount: hits.length,
              itemBuilder: (_, i) {
                final tag = 'hero_search_${toStrSafe(hits[i]['id'])}_$i';
                return RepaintBoundary(
                  child: LiquidTap(
                    onTap: () {
                      _rememberSearch(_search);
                      _openDetail(hits[i], heroTag: tag);
                    },
                    child: Hero(
                      tag: tag,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(13),
                        child: CineImage(
                          url: toStrSafe(hits[i]['poster']),
                          decodeWidth: 320,
                          fit: BoxFit.cover,
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _loadingPlaceholder() {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Container(
        width: double.infinity,
        height: 440,
        decoration: BoxDecoration(
          color: const Color(0xFF121622),
          borderRadius: BorderRadius.circular(26),
        ),
        child: const Center(
          child: CircularProgressIndicator(color: Color(0xFFE50914)),
        ),
      ),
    );
  }
}

class _DockEntry {
  final IconData icon;
  final String label;
  const _DockEntry(this.icon, this.label);
}

class _LiquidGlassDock extends StatelessWidget {
  final int selectedIndex;
  final void Function(int) onSelect;

  const _LiquidGlassDock({required this.selectedIndex, required this.onSelect});

  static const List<_DockEntry> _items = [
    _DockEntry(Icons.home_rounded, 'Home'),
    _DockEntry(Icons.search_rounded, 'Search'),
    _DockEntry(Icons.download_for_offline_rounded, 'Vault'),
    _DockEntry(Icons.tune_rounded, 'Settings'),
  ];

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: FrostedGlassOverlay(
          borderRadius: 28,
          blur: 14,
          tintAlpha: 0.22,
          tintColor: const Color(0xFF161D2E),
          borderColor: Colors.white.withAlpha(55),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: List.generate(_items.length, (i) {
              final active = selectedIndex == i;
              return Expanded(
                child: LiquidTap(
                  onTap: () => onSelect(i),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOutCubic,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(20),
                      gradient: active
                          ? LinearGradient(
                              colors: [
                                Colors.white.withAlpha(52),
                                Colors.white.withAlpha(20),
                              ],
                            )
                          : null,
                      border: active ? Border.all(color: Colors.white.withAlpha(65)) : null,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _items[i].icon,
                          size: 23,
                          color: active ? Colors.white : Colors.white54,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _items[i].label,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: active ? FontWeight.w800 : FontWeight.w500,
                            color: active ? Colors.white : Colors.white54,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }),
          ),
        ),
      ),
    );
  }
}

class _TvDesktopSidebar extends StatelessWidget {
  final int selectedIndex;
  final void Function(int) onSelect;

  const _TvDesktopSidebar({required this.selectedIndex, required this.onSelect});

  static const List<_DockEntry> _items = [
    _DockEntry(Icons.home_rounded, 'Home'),
    _DockEntry(Icons.search_rounded, 'Search'),
    _DockEntry(Icons.download_for_offline_rounded, 'Vault'),
    _DockEntry(Icons.tune_rounded, 'Settings'),
  ];

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 84,
      decoration: BoxDecoration(
        color: const Color(0xFF0A0D16),
        border: Border(right: BorderSide(color: Colors.white.withAlpha(22), width: 1)),
      ),
      child: SafeArea(
        right: false,
        child: Column(
          children: [
            const SizedBox(height: 18),
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                gradient: const LinearGradient(colors: [Color(0xFFE50914), Color(0xFF991B1B)]),
                borderRadius: BorderRadius.circular(11),
              ),
              child: const Center(
                child: Text('C', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 22, color: Colors.white)),
              ),
            ),
            const Spacer(),
            ...List.generate(_items.length, (i) {
              final active = selectedIndex == i;
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                child: LiquidTap(
                  autofocus: i == 0 && DeviceEnv.isTv,
                  onTap: () => onSelect(i),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(vertical: 11),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      color: active ? const Color(0x33E50914) : Colors.transparent,
                      border: active ? Border.all(color: const Color(0xAAE50914), width: 1.2) : null,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _items[i].icon,
                          size: 24,
                          color: active ? Colors.white : Colors.white54,
                        ),
                        const SizedBox(height: 3),
                        Text(
                          _items[i].label,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: active ? FontWeight.w800 : FontWeight.w500,
                            color: active ? Colors.white : Colors.white54,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }),
            const Spacer(flex: 2),
          ],
        ),
      ),
    );
  }
}

// ================= JIOHOTSTAR-STYLE AUTO-SLIDING + SWIPEABLE WALLET HERO BANNER =================

class JioHotstarHeroCarousel extends StatefulWidget {
  final List<Map<String, dynamic>> items;
  final List<String> myListIds;
  final void Function(Map<String, dynamic>, String) onWatch;
  final void Function(String) onToggleList;

  const JioHotstarHeroCarousel({
    super.key,
    required this.items,
    required this.myListIds,
    required this.onWatch,
    required this.onToggleList,
  });

  @override
  State<JioHotstarHeroCarousel> createState() => _JioHotstarHeroCarouselState();
}

class _JioHotstarHeroCarouselState extends State<JioHotstarHeroCarousel> {
  late final PageController _ctrl;
  Timer? _autoTimer;
  int _page = 0;
  bool _userDragging = false;
  bool _hasFocus = false;

  @override
  void initState() {
    super.initState();
    _ctrl = PageController(viewportFraction: 0.88);
    _startAutoSlide();
  }

  void _startAutoSlide() {
    _autoTimer?.cancel();
    if (widget.items.length <= 1) return;
    _autoTimer = Timer.periodic(Duration(seconds: DeviceEnv.isTv ? 9 : 5), (_) {
      if (!mounted || _userDragging || _hasFocus || !_ctrl.hasClients || widget.items.length <= 1) return;
      final next = (_page + 1) % widget.items.length;
      _ctrl.animateToPage(
        next,
        duration: const Duration(milliseconds: 520),
        curve: Curves.easeOutQuart,
      );
    });
  }

  @override
  void didUpdateWidget(covariant JioHotstarHeroCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.items.length != widget.items.length) {
      if (_page >= widget.items.length && widget.items.isNotEmpty) {
        _page = 0;
        if (_ctrl.hasClients) _ctrl.jumpToPage(0);
      }
      _startAutoSlide();
    }
  }

  @override
  void dispose() {
    _autoTimer?.cancel();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (f) => _hasFocus = f,
      child: Column(
        children: [
          NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is ScrollStartNotification && n.dragDetails != null) {
              _userDragging = true;
            } else if (n is ScrollEndNotification) {
              _userDragging = false;
            }
            return false;
          },
          child: SizedBox(
            height: 448,
            child: PageView.builder(
              controller: _ctrl,
              physics: const BouncingScrollPhysics(),
              itemCount: widget.items.length,
              onPageChanged: (i) {
                HapticFeedback.selectionClick();
                setState(() => _page = i);
              },
              itemBuilder: (_, i) {
                final it = widget.items[i];
                final active = i == _page;
                return RepaintBoundary(
                  child: AnimatedScale(
                    scale: active ? 1.0 : 0.92,
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    child: AnimatedOpacity(
                      opacity: active ? 1.0 : 0.65,
                      duration: const Duration(milliseconds: 240),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                        child: _buildHeroCard(it, i),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        if (widget.items.length > 1) ...[
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: List.generate(widget.items.length, (i) {
              final active = i == _page;
              return GestureDetector(
                onTap: () {
                  _ctrl.animateToPage(
                    i,
                    duration: const Duration(milliseconds: 380),
                    curve: Curves.easeOutQuart,
                  );
                },
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  margin: const EdgeInsets.symmetric(horizontal: 3.5),
                  height: 6,
                  width: active ? 24 : 7,
                  decoration: BoxDecoration(
                    color: active ? Colors.white : Colors.white24,
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              );
            }),
          ),
        ],
      ],
      ),
    );
  }

  Widget _buildHeroCard(Map<String, dynamic> it, int idx) {
    final itemId = toStrSafe(it['id']);
    final saved = widget.myListIds.contains(itemId);
    final logo = toStrSafe(it['clearlogo']);
    final heroTag = 'hero_billboard_${itemId}_$idx';
    return GestureDetector(
      onTap: () => widget.onWatch(it, heroTag),
      child: Hero(
        tag: heroTag,
        child: Material(
          color: Colors.transparent,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(26),
              border: Border.all(color: Colors.white.withAlpha(42), width: 1.0),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(25),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  CineImage(
                    url: (MediaQuery.sizeOf(context).width >= 720 && toStrSafe(it['backdrop']).isNotEmpty)
                        ? toStrSafe(it['backdrop'])
                        : toStrSafe(it['poster']),
                    decodeWidth: MediaQuery.sizeOf(context).width >= 720 ? 1280 : 720,
                    fit: BoxFit.cover,
                  ),
                  Container(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: [0.30, 0.70, 1.0],
                        colors: [Colors.transparent, Color(0x9906080D), Color(0xFA06080D)],
                      ),
                    ),
                  ),
                  Positioned(
                    top: 14,
                    left: 14,
                    child: FastLiquidGlass(
                      borderRadius: 12,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.star_rounded, size: 14, color: Color(0xFFFACC15)),
                          const SizedBox(width: 4),
                          Text(
                            'IMDb ${toStrSafe(it['rating'], '8.4')}',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (widget.items.length > 1)
                    Positioned(
                      top: 14,
                      right: 14,
                      child: FastLiquidGlass(
                        borderRadius: 12,
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                        child: Text(
                          '${idx + 1}/${widget.items.length}',
                          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: Colors.white70),
                        ),
                      ),
                    ),
                  Positioned(
                    left: 18,
                    right: 18,
                    bottom: 18,
                    child: Column(
                      children: [
                        if (logo.isNotEmpty)
                          CineImage(
                            url: logo,
                            height: 62,
                            decodeWidth: 500,
                            fit: BoxFit.contain,
                            fallback: Text(
                              toStrSafe(it['title']),
                              textAlign: TextAlign.center,
                              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900),
                            ),
                          )
                        else
                          Text(
                            toStrSafe(it['title']),
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900),
                          ),
                        const SizedBox(height: 8),
                        Text(
                          '${toStrSafe(it['year'])} • ${toStrSafe(it['languages'])} • ${toStrSafe(it['genres'])}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12, color: Colors.white70, fontWeight: FontWeight.w500),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            Expanded(
                              child: LiquidTap(
                                onTap: () => widget.onWatch(it, heroTag),
                                child: Container(
                                  height: 48,
                                  decoration: BoxDecoration(
                                    gradient: const LinearGradient(
                                      colors: [Color(0xFF1D4ED8), Color(0xFF0EA5E9)],
                                    ),
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                  child: const Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(Icons.play_arrow_rounded, color: Colors.white, size: 26),
                                      SizedBox(width: 6),
                                      Text(
                                        'Watch Now',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w900,
                                          fontSize: 15,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            LiquidTap(
                              onTap: () => widget.onToggleList(itemId),
                              child: FastLiquidGlass(
                                borderRadius: 14,
                                tintAlpha: 0.22,
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                                child: Icon(
                                  saved ? Icons.check_rounded : Icons.add_rounded,
                                  color: Colors.white,
                                  size: 24,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ================= STUDIO HUB SCREEN =================

class HubScreen extends StatelessWidget {
  final Map<String, dynamic> hub;
  final List<Map<String, dynamic>> catalog;
  final void Function(Map<String, dynamic>, String) onTapItem;

  const HubScreen({
    super.key,
    required this.hub,
    required this.catalog,
    required this.onTapItem,
  });

  @override
  Widget build(BuildContext context) {
    final screenW = MediaQuery.sizeOf(context).width;
    final double cardW = ((screenW - 44) / 3.08).clamp(112.0, 148.0).toDouble();
    final double cardH = (cardW * 1.48).roundToDouble();
    final resolvedRows = StudioHubHelper.extractHubRows(hub, catalog);
    final hubId = toStrSafe(hub['id']);
    final hubItems = StudioHubHelper.extractHubAllItems(hub, catalog);
    final bannerUrl = toStrSafe(hub['banner_url']);
    final hubName = toStrSafe(hub['name']);
    final logoUrl = StudioHubHelper.resolveLogoUrl(hub);
    final accent = StudioHubHelper.accentColor(hub);
    final hubOrder = StudioHubHelper.orderList(hub);
    final hubMovies = StudioHubHelper.sortInOrder(
      hubItems.where((e) => toStrSafe(e['type'], 'movie') != 'series').toList(),
      hubOrder,
    );
    final hubSeries = StudioHubHelper.sortInOrder(
      hubItems.where((e) => toStrSafe(e['type'], 'movie') == 'series').toList(),
      hubOrder,
    );

    List<Widget> gridSection(String title, List<Map<String, dynamic>> items, String kind) {
      if (items.isEmpty) return <Widget>[];
      return <Widget>[
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 22, 16, 12),
            child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverGrid(
            delegate: SliverChildBuilderDelegate(
              (_, i) {
                final tag = 'hero_hubgrid_${hubId}_${kind}_${toStrSafe(items[i]['id'])}_$i';
                return RepaintBoundary(
                  child: LiquidTap(
                    onTap: () => onTapItem(items[i], tag),
                    child: Hero(
                      tag: tag,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(13),
                        child: CineImage(
                          url: toStrSafe(items[i]['poster']),
                          decodeWidth: 320,
                          fit: BoxFit.cover,
                        ),
                      ),
                    ),
                  ),
                );
              },
              childCount: items.length,
            ),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: screenW >= 1100 ? 6 : (screenW >= 760 ? 5 : 3),
              childAspectRatio: 0.66,
              mainAxisSpacing: 11,
              crossAxisSpacing: 11,
            ),
          ),
        ),
      ];
    }

    return Scaffold(
      body: CustomScrollView(
        cacheExtent: 1000,
        physics: const BouncingScrollPhysics(),
        slivers: [
          SliverAppBar(
            expandedHeight: 260,
            pinned: true,
            backgroundColor: const Color(0xFF06080D),
            leading: Padding(
              padding: const EdgeInsets.all(8),
              child: LiquidTap(
                onTap: () => Navigator.pop(context),
                child: const FastLiquidGlass(
                  borderRadius: 14,
                  child: Icon(Icons.arrow_back_ios_new_rounded, size: 18),
                ),
              ),
            ),
            flexibleSpace: FlexibleSpaceBar(
              background: Stack(
                fit: StackFit.expand,
                children: [
                  if (bannerUrl.isNotEmpty)
                    CineImage(url: bannerUrl, decodeWidth: 900, fit: BoxFit.cover)
                  else
                    Container(
                      decoration: BoxDecoration(
                        gradient: RadialGradient(
                          center: const Alignment(0, -0.3),
                          radius: 1.1,
                          colors: [accent.withAlpha(110), const Color(0xFF06080D)],
                        ),
                      ),
                    ),
                  Container(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: const [0.0, 0.55, 1.0],
                        colors: [
                          Colors.black.withAlpha(80),
                          accent.withAlpha(42),
                          const Color(0xFF06080D),
                        ],
                      ),
                    ),
                  ),
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(36, 56, 36, 18),
                      child: logoUrl.isNotEmpty
                          ? CineImage(
                              url: logoUrl,
                              height: 92,
                              decodeWidth: 640,
                              fit: BoxFit.contain,
                              fallback: Text(
                                hubName.toUpperCase(),
                                style: const TextStyle(
                                  fontSize: 32,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: 4,
                                ),
                              ),
                            )
                          : Text(
                              hubName.toUpperCase(),
                              style: const TextStyle(
                                fontSize: 32,
                                fontWeight: FontWeight.w900,
                                letterSpacing: 4,
                              ),
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          ...resolvedRows.map((r) {
            return SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 20, 16, 10),
                    child: Text(
                      r.title,
                      style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800, letterSpacing: 0.1),
                    ),
                  ),
                  SizedBox(
                    height: cardH,
                    child: ListView.separated(
                      cacheExtent: 900,
                      physics: const BouncingScrollPhysics(),
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      scrollDirection: Axis.horizontal,
                      itemCount: r.items.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (_, i) {
                        final it = r.items[i];
                        final tag = 'hero_hubrow_${hubId}_${r.rowIndex}_${toStrSafe(it['id'])}_$i';
                        return RepaintBoundary(
                          child: LiquidTap(
                            onTap: () => onTapItem(it, tag),
                            child: Hero(
                              tag: tag,
                              child: Material(
                                color: Colors.transparent,
                                child: Container(
                                  width: cardW,
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(11),
                                    border: Border.all(color: Colors.white.withAlpha(20)),
                                  ),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(10),
                                    child: Stack(
                                      fit: StackFit.expand,
                                      children: [
                                        CineImage(
                                          url: toStrSafe(it['poster']),
                                          width: cardW,
                                          height: cardH,
                                          fit: BoxFit.cover,
                                          fallback: Container(
                                            color: const Color(0xFF151926),
                                            padding: const EdgeInsets.all(8),
                                            child: Center(
                                              child: Text(
                                                toStrSafe(it['title']),
                                                textAlign: TextAlign.center,
                                                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                                              ),
                                            ),
                                          ),
                                        ),
                                        if (toStrSafe(it['rating']).isNotEmpty)
                                          Positioned(
                                            top: 5,
                                            right: 5,
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                              decoration: BoxDecoration(
                                                color: Colors.black.withAlpha(180),
                                                borderRadius: BorderRadius.circular(5),
                                              ),
                                              child: Text(
                                                '★ ${toStrSafe(it['rating'])}',
                                                style: const TextStyle(
                                                  fontSize: 9.5,
                                                  fontWeight: FontWeight.bold,
                                                  color: Color(0xFFFACC15),
                                                ),
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          }),
          ...gridSection('$hubName Movies', hubMovies, 'm'),
          ...gridSection('$hubName Series', hubSeries, 's'),
          const SliverToBoxAdapter(child: SizedBox(height: 40)),
        ],
      ),
    );
  }
}

// ================= INSTANT-LOAD DETAIL SCREEN (WITH SMART RESUME BUTTON) =================

class DetailScreen extends StatefulWidget {
  final Map<String, dynamic> item;
  final List<Map<String, dynamic>> allCatalog;
  final String? heroTag;
  final String deviceId;
  final String userName;
  final String phoneModel;
  final List<String> relays;
  final bool inMyList;
  final VoidCallback onToggleMyList;
  final void Function(Map<String, dynamic>, String)? onOpenOther;

  const DetailScreen({
    super.key,
    required this.item,
    this.allCatalog = const <Map<String, dynamic>>[],
    this.heroTag,
    required this.deviceId,
    required this.userName,
    required this.phoneModel,
    required this.relays,
    required this.inMyList,
    required this.onToggleMyList,
    this.onOpenOther,
  });

  @override
  State<DetailScreen> createState() => _DetailScreenState();
}

class _DetailScreenState extends State<DetailScreen> {
  bool _loadingFiles = false;
  String _token = '';
  List<EpisodeGroup> _allGroups = [];
  List<String> _relays = [];
  String _error = '';
  int _serverSeasonIdx = 0;
  int _selectedFileSeason = 1;
  bool _localMyList = false;
  Map<String, dynamic>? _savedProgress;
  Map<String, Map<String, dynamic>> _epProgress = {};
  Map<int, EpisodeMeta> _epMeta = {};

  List<Map<String, dynamic>> get _serverSeasons => toMapListSafe(widget.item['seasons']);

  int get _activeSeasonNumber {
    if (_serverSeasons.length > 1) {
      final sName = toStrSafe(_serverSeasons[_serverSeasonIdx]['name']);
      final m = RegExp(r'(\d+)').firstMatch(sName);
      return m != null ? (int.tryParse(m.group(1) ?? '1') ?? (_serverSeasonIdx + 1)) : (_serverSeasonIdx + 1);
    }
    return _selectedFileSeason > 0 ? _selectedFileSeason : 1;
  }

  @override
  void initState() {
    super.initState();
    _relays = widget.relays;
    _localMyList = widget.inMyList;
    _savedProgress = ContinueWatchingStore.findByIdSync(toStrSafe(widget.item['id']));
    _loadSavedProgress();
    _hydrateInstantAndRefresh();
    _loadEpisodeMetaForActiveSeason();
  }

  Future<void> _loadSavedProgress() async {
    final found = await ContinueWatchingStore.findById(toStrSafe(widget.item['id']));
    final epMap = await EpisodeProgressStore.loadAll();
    if (mounted) {
      setState(() {
        _savedProgress = found;
        _epProgress = epMap;
      });
    }
  }

  Future<void> _loadEpisodeMetaForActiveSeason() async {
    final seasonNum = _activeSeasonNumber;
    final itemId = toStrSafe(widget.item['id']);
    final syncHit = EpisodeMetaStore.instance.getCachedSync(itemId, seasonNum);
    if (syncHit != null && syncHit.isNotEmpty) {
      if (mounted) setState(() => _epMeta = syncHit);
      return;
    }
    final fetched = await EpisodeMetaStore.instance.fetchSeasonMeta(
      item: widget.item,
      seasonNumber: seasonNum,
    );
    if (mounted && fetched.isNotEmpty) {
      setState(() => _epMeta = fetched);
    }
  }

  List<Map<String, dynamic>> _computeMoreLikeThis() {
    if (widget.allCatalog.length <= 1) return const <Map<String, dynamic>>[];
    final curId = toStrSafe(widget.item['id']);
    final curType = toStrSafe(widget.item['type'], 'movie');
    final curHubs = (widget.item['hub_ids'] is List)
        ? (widget.item['hub_ids'] as List).map((e) => e.toString()).toSet()
        : <String>{};
    final curGenres = toStrSafe(widget.item['genres'])
        .toLowerCase()
        .split(RegExp(r'[,•|/]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet();
    final curLangs = toStrSafe(widget.item['languages'])
        .toLowerCase()
        .split(RegExp(r'[,•|/]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet();

    final scored = <MapEntry<int, Map<String, dynamic>>>[];
    for (final c in widget.allCatalog) {
      if (toStrSafe(c['id']) == curId) continue;
      int score = 0;
      if (toStrSafe(c['type'], 'movie') == curType) score += 1;
      if (c['hub_ids'] is List) {
        for (final h in (c['hub_ids'] as List)) {
          if (curHubs.contains(h.toString())) score += 4;
        }
      }
      final gText = toStrSafe(c['genres']).toLowerCase();
      for (final g in curGenres) {
        if (gText.contains(g)) score += 2;
      }
      final lText = toStrSafe(c['languages']).toLowerCase();
      for (final l in curLangs) {
        if (lText.contains(l)) score += 2;
      }
      if (score > 0) scored.add(MapEntry(score, c));
    }
    scored.sort((a, b) => b.key.compareTo(a.key));
    return scored.take(10).map((e) => e.value).toList();
  }

  void _applyResolved(ResolvedEntry entry) {
    final grouped = MediaGrouper.groupFiles(entry.rawFiles, toStrSafe(widget.item['title'], 'Play'));
    final detectedSeasons = grouped.where((g) => g.isEpisode).map((g) => g.season).toSet().toList()..sort();
    _token = entry.token;
    _allGroups = grouped;
    if (detectedSeasons.isNotEmpty && !detectedSeasons.contains(_selectedFileSeason)) {
      _selectedFileSeason = detectedSeasons.first;
    }
    if (grouped.isNotEmpty) {
      // Preload ALL qualities (4K, 1080p, 720p, 480p) for the resumed episode (or Ep 1) + next episode!
      final saved = _savedProgress ?? ContinueWatchingStore.findByIdSync(toStrSafe(widget.item['id']));
      int targetIdx = 0;
      if (saved != null) {
        final savedEp = toIntSafe(saved['episode'], 0);
        final savedSeason = toIntSafe(saved['season'], 0);
        if (savedEp > 0) {
          final m = grouped.indexWhere(
            (g) => g.episode == savedEp && (savedSeason == 0 || g.season == savedSeason),
          );
          if (m != -1) targetIdx = m;
        }
      }
      final activeEp = grouped[targetIdx];
      unawaited(() async {
        // Resolve the primary quality FIRST & immediately pre-cache its first 6 MB + MKV seek index on disk!
        if (activeEp.variants.isNotEmpty) {
          int primaryVarIdx = activeEp.defaultVariantIndex;
          final savedQ = saved != null ? toStrSafe(saved['quality']) : '';
          if (savedQ.isNotEmpty) {
            final qm = activeEp.variants.indexWhere((v) => v.qualityLabel == savedQ);
            if (qm != -1) primaryVarIdx = qm;
          }
          final primaryVar = activeEp.variants[primaryVarIdx.clamp(0, activeEp.variants.length - 1).toInt()];
          if (primaryVar.directUrl.isNotEmpty) {
            final target = await ResolvePreloadCache.instance.warmOrPickTarget(
              primaryVar.directUrl,
              _token,
              _relays,
            );
            if (target.url.isNotEmpty) {
              await NativeMediaPreloader.preloadStream(
                url: target.url,
                headers: target.headers,
                cacheKey: primaryVar.directUrl,
                fileSize: primaryVar.sizeBytes,
                headBytes: Platform.isWindows ? 4 * 1024 * 1024 : 6 * 1024 * 1024,
                sniSplit: target.sniSplit,
              );
            }
          }
        }
        await ResolvePreloadCache.instance.prefetchVariantsForEpisode(
          activeEp,
          _token,
          _relays,
          maxVariants: 6,
        );
        if (targetIdx + 1 < grouped.length) {
          await ResolvePreloadCache.instance.prefetchVariantsForEpisode(
            grouped[targetIdx + 1],
            _token,
            _relays,
            maxVariants: 4,
          );
        }
      }());
    }
    if (grouped.any((g) => g.isEpisode)) {
      _loadEpisodeMetaForActiveSeason();
    }
  }

  Future<void> _hydrateInstantAndRefresh() async {
    final seasons = _serverSeasons;
    final useSeason = seasons.isNotEmpty && _serverSeasonIdx < seasons.length;
    final folderId = useSeason
        ? toStrSafe(seasons[_serverSeasonIdx]['folderId'])
        : toStrSafe(widget.item['streamUrl']);
    final password = useSeason
        ? toStrSafe(seasons[_serverSeasonIdx]['password'] ?? widget.item['password'])
        : toStrSafe(widget.item['password']);
    final tfList = toMapListSafe(widget.item['targetFiles']);
    final tfIds = useSeason
        ? <String>[]
        : tfList.map((e) => toStrSafe(e['id'])).where((s) => s.isNotEmpty).toList();
    final tfNames = useSeason
        ? <String>[]
        : tfList.map((e) => toStrSafe(e['name'])).where((s) => s.isNotEmpty).toList();

    final cacheKey = ResolvePreloadCache.instance.makeKey(folderId, password, tfIds);
    final cached = ResolvePreloadCache.instance.getCached(cacheKey);

    if (cached != null && cached.rawFiles.isNotEmpty) {
      _applyResolved(cached);
      if (mounted) setState(() { _loadingFiles = false; _error = ''; });
      if (cached.isFresh) return;
      final fresh = await ResolvePreloadCache.instance.resolveAndCache(
        folderId: folderId,
        password: password,
        tfIds: tfIds,
        tfNames: tfNames,
        forceRefresh: true,
      );
      if (fresh != null && fresh.rawFiles.isNotEmpty && mounted) {
        setState(() => _applyResolved(fresh));
      }
      return;
    }

    if (mounted) setState(() { _loadingFiles = true; _error = ''; });
    final resolved = await ResolvePreloadCache.instance.resolveAndCache(
      folderId: folderId,
      password: password,
      tfIds: tfIds,
      tfNames: tfNames,
    );
    if (!mounted) return;
    if (resolved != null && resolved.rawFiles.isNotEmpty) {
      setState(() {
        _applyResolved(resolved);
        _loadingFiles = false;
      });
    } else {
      setState(() {
        _error = 'Unable to load video sources. Pull or retry.';
        _loadingFiles = false;
      });
    }
  }

  List<int> get _fileSeasons {
    final s = _allGroups.where((g) => g.isEpisode).map((g) => g.season).toSet().toList()..sort();
    return s;
  }

  List<EpisodeGroup> get _visibleEpisodes {
    final eps = _allGroups.where((g) => g.isEpisode).toList();
    if (eps.isEmpty) return _allGroups;
    if (_fileSeasons.length > 1) {
      return eps.where((g) => g.season == _selectedFileSeason).toList();
    }
    return eps;
  }

  bool get _isSeriesMode =>
      toStrSafe(widget.item['type']) == 'series' ||
      _serverSeasons.isNotEmpty ||
      _allGroups.any((g) => g.isEpisode);

  Future<void> _openPlayer(
    List<EpisodeGroup> playlist,
    int epIndex, {
    int? variantIndex,
    Duration? resumeAt,
  }) async {
    if (playlist.isEmpty) return;
    final safeEp = epIndex.clamp(0, playlist.length - 1).toInt();
    final chosenVarIdx = variantIndex ?? playlist[safeEp].defaultVariantIndex;
    await pushCinematic<void>(
      context,
      CinePlayerScreen(
        item: widget.item,
        episodes: playlist,
        startEpisodeIndex: safeEp,
        startVariantIndex: chosenVarIdx,
        serverSeasonIndex: _serverSeasonIdx,
        initialSeekPosition: resumeAt,
        episodeMeta: _epMeta,
        token: _token,
        relays: _relays,
        deviceId: widget.deviceId,
        userName: widget.userName,
        phoneModel: widget.phoneModel,
      ),
    );
    _loadSavedProgress();
  }

  void _playPrimary(List<EpisodeGroup> episodes) {
    if (episodes.isEmpty) return;
    final saved = ContinueWatchingStore.findByIdSync(toStrSafe(widget.item['id'])) ?? _savedProgress;
    if (saved != null) {
      final savedPos = toIntSafe(saved['pos'], 0);
      final savedEp = toIntSafe(saved['episode'], 0);
      final savedSeason = toIntSafe(saved['season'], 0);
      final savedQuality = toStrSafe(saved['quality']);
      int epIdx = 0;
      if (savedEp > 0) {
        final m = episodes.indexWhere(
          (g) => g.episode == savedEp && (savedSeason == 0 || g.season == savedSeason),
        );
        if (m != -1) epIdx = m;
      }
      final chosenEp = episodes[epIdx];
      int varIdx = chosenEp.defaultVariantIndex;
      if (savedQuality.isNotEmpty) {
        final qMatch = chosenEp.variants.indexWhere((v) => v.qualityLabel == savedQuality);
        if (qMatch != -1) {
          varIdx = qMatch;
        }
      } else if (saved['var_idx'] != null) {
        varIdx = toIntSafe(saved['var_idx'], varIdx).clamp(0, max(0, chosenEp.variants.length - 1)).toInt();
      }
      _openPlayer(
        episodes,
        epIdx,
        variantIndex: varIdx,
        resumeAt: savedPos > 2 ? Duration(seconds: savedPos) : null,
      );
    } else {
      _openPlayer(episodes, 0, variantIndex: episodes.first.defaultVariantIndex);
    }
  }

  void _showQualityPickerSheet(EpisodeGroup group, {required bool forDownload, int epIndex = 0, List<EpisodeGroup>? playlist}) {
    if (group.variants.isEmpty) return;
    if (group.variants.length == 1 && !forDownload) {
      _openPlayer(playlist ?? [group], epIndex, variantIndex: 0);
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => FrostedGlassOverlay(
        borderRadius: 26,
        blur: 16,
        tintColor: const Color(0xFF101522),
        tintAlpha: 0.78,
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(color: Colors.white24, borderRadius: BorderRadius.circular(10)),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              forDownload ? 'Download Quality • ${group.title}' : 'Select Quality • ${group.title}',
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 12),
            ...List.generate(group.variants.length, (vIdx) {
              final v = group.variants[vIdx];
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: LiquidTap(
                  onTap: () {
                    Navigator.pop(ctx);
                    if (forDownload) {
                      final seasons = _serverSeasons;
                      final useSeason = seasons.isNotEmpty && _serverSeasonIdx < seasons.length;
                      final dlFolderId = useSeason
                          ? toStrSafe(seasons[_serverSeasonIdx]['folderId'])
                          : toStrSafe(widget.item['streamUrl']);
                      final dlPassword = useSeason
                          ? toStrSafe(seasons[_serverSeasonIdx]['password'] ?? widget.item['password'])
                          : toStrSafe(widget.item['password']);
                      final tfList = toMapListSafe(widget.item['targetFiles']);
                      final dlTfIds = useSeason
                          ? <String>[]
                          : tfList.map((e) => toStrSafe(e['id'])).where((s) => s.isNotEmpty).toList();
                      final dlTfNames = useSeason
                          ? <String>[]
                          : tfList.map((e) => toStrSafe(e['name'])).where((s) => s.isNotEmpty).toList();

                      final epPrefix = group.isEpisode ? 'S${group.season} E${group.episode} • ' : '';
                      VaultManager.instance.startDownload(
                        itemId: toStrSafe(widget.item['id']),
                        title: '$epPrefix${toStrSafe(widget.item['title'])}',
                        quality: v.qualityLabel,
                        poster: toStrSafe(widget.item['poster']),
                        directUrl: v.directUrl,
                        token: _token,
                        relays: _relays,
                        deviceId: widget.deviceId,
                        userName: widget.userName,
                        deviceModel: widget.phoneModel,
                        folderId: dlFolderId,
                        password: dlPassword,
                        tfIds: dlTfIds,
                        tfNames: dlTfNames,
                        season: group.season,
                        episode: group.episode,
                      );
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('Downloading ${v.qualityLabel} to Offline Vault')),
                      );
                    } else {
                      _openPlayer(playlist ?? [group], epIndex, variantIndex: vIdx);
                    }
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                    decoration: BoxDecoration(
                      color: Colors.white.withAlpha(16),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Colors.white.withAlpha(28)),
                    ),
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: v.qualityRank >= 400
                                ? const Color(0xFFE50914)
                                : Colors.white.withAlpha(28),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            v.qualityLabel,
                            style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 12),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                fmtBytes(v.sizeBytes),
                                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                              ),
                              if (v.extraTags.isNotEmpty)
                                Text(
                                  v.extraTags,
                                  style: const TextStyle(color: Colors.white60, fontSize: 11),
                                ),
                            ],
                          ),
                        ),
                        Icon(
                          forDownload ? Icons.download_rounded : Icons.play_arrow_rounded,
                          color: Colors.white,
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final it = widget.item;
    final serverSeasons = _serverSeasons;
    final fileSeasons = _fileSeasons;
    final episodes = _visibleEpisodes;
    final badges = toStrSafe(it['badges']).split(',').where((e) => e.trim().isNotEmpty).toList();
    final heroImg = toStrSafe(it['backdrop']).isNotEmpty ? toStrSafe(it['backdrop']) : toStrSafe(it['poster']);
    final clearLogo = toStrSafe(it['clearlogo']);

    final savedPos = _savedProgress != null ? toIntSafe(_savedProgress!['pos'], 0) : 0;
    final savedEpNum = _savedProgress != null ? toIntSafe(_savedProgress!['episode'], 0) : 0;
    final savedSeasonNum = _savedProgress != null ? toIntSafe(_savedProgress!['season'], 0) : 0;
    String playLabel = _loadingFiles ? 'Preparing Stream...' : (_isSeriesMode ? 'Play Episode 1' : 'Play');
    if (!_loadingFiles && savedPos > 2) {
      playLabel = savedEpNum > 0
          ? 'Resume S$savedSeasonNum E$savedEpNum • ${fmtDuration(Duration(seconds: savedPos))}'
          : 'Resume • ${fmtDuration(Duration(seconds: savedPos))}';
    }

    Widget heroBackdrop = CineImage(url: heroImg, decodeWidth: 960, fit: BoxFit.cover);
    if (widget.heroTag != null) {
      heroBackdrop = Hero(tag: widget.heroTag!, child: heroBackdrop);
    }

    return Scaffold(
      body: CustomScrollView(
        cacheExtent: 900,
        physics: const BouncingScrollPhysics(),
        slivers: [
          SliverAppBar(
            expandedHeight: 280,
            pinned: true,
            backgroundColor: const Color(0xFF06080D),
            leading: Padding(
              padding: const EdgeInsets.all(8),
              child: LiquidTap(
                onTap: () => Navigator.pop(context),
                child: const FastLiquidGlass(
                  borderRadius: 14,
                  child: Icon(Icons.arrow_back_ios_new_rounded, size: 18),
                ),
              ),
            ),
            flexibleSpace: FlexibleSpaceBar(
              background: Stack(
                fit: StackFit.expand,
                children: [
                  heroBackdrop,
                  Container(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: [0.0, 0.55, 1.0],
                        colors: [Color(0x5506080D), Color(0x9906080D), Color(0xFF06080D)],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 980),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 36),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (clearLogo.isNotEmpty)
                    CineImage(
                      url: clearLogo,
                      height: 60,
                      decodeWidth: 500,
                      alignment: Alignment.centerLeft,
                      fit: BoxFit.contain,
                      fallback: Text(
                        toStrSafe(it['title']),
                        style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w900),
                      ),
                    )
                  else
                    Text(
                      toStrSafe(it['title']),
                      style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w900),
                    ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Text(
                        toStrSafe(it['year']),
                        style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(width: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFACC15).withAlpha(35),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: const Color(0xFFFACC15).withAlpha(90)),
                        ),
                        child: Text(
                          'IMDb ${toStrSafe(it['rating'], '8.4')}',
                          style: const TextStyle(color: Color(0xFFFACC15), fontSize: 11, fontWeight: FontWeight.w800),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          toStrSafe(it['languages']),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white60, fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                  if (badges.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: badges
                          .map((b) => Container(
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                                decoration: BoxDecoration(
                                  color: Colors.white.withAlpha(18),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: Colors.white.withAlpha(30)),
                                ),
                                child: Text(b.trim(), style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                              ))
                          .toList(),
                    ),
                  ],
                  const SizedBox(height: 16),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                  LiquidTap(
                    autofocus: DeviceEnv.isTv,
                    onTap: episodes.isNotEmpty ? () => _playPrimary(episodes) : null,
                    child: Container(
                      width: double.infinity,
                      height: 52,
                      decoration: BoxDecoration(
                        color: episodes.isNotEmpty ? Colors.white : Colors.white24,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.play_arrow_rounded,
                            color: episodes.isNotEmpty ? Colors.black : Colors.white54,
                            size: 28,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            playLabel,
                            style: TextStyle(
                              color: episodes.isNotEmpty ? Colors.black : Colors.white54,
                              fontWeight: FontWeight.w900,
                              fontSize: 15,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: LiquidTap(
                          onTap: episodes.isNotEmpty
                              ? () => _showQualityPickerSheet(episodes.first, forDownload: true)
                              : null,
                          child: const FastLiquidGlass(
                            borderRadius: 14,
                            tintAlpha: 0.16,
                            padding: EdgeInsets.symmetric(vertical: 13),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.download_rounded, size: 20, color: Colors.white),
                                SizedBox(width: 6),
                                Text('Download', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: LiquidTap(
                          onTap: () {
                            widget.onToggleMyList();
                            setState(() => _localMyList = !_localMyList);
                          },
                          child: FastLiquidGlass(
                            borderRadius: 14,
                            tintAlpha: 0.16,
                            padding: const EdgeInsets.symmetric(vertical: 13),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(_localMyList ? Icons.check_rounded : Icons.add_rounded, size: 20, color: Colors.white),
                                const SizedBox(width: 6),
                                Text(_localMyList ? 'In My List' : 'My List',
                                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    toStrSafe(it['overview']),
                    style: const TextStyle(color: Colors.white70, height: 1.45, fontSize: 13.5),
                  ),
                  const SizedBox(height: 22),
                  if (_loadingFiles && episodes.isEmpty)
                    const Center(
                      child: Padding(
                        padding: EdgeInsets.all(20),
                        child: CircularProgressIndicator(color: Color(0xFFE50914)),
                      ),
                    )
                  else if (_error.isNotEmpty && episodes.isEmpty)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(_error, style: const TextStyle(color: Colors.redAccent)),
                        const SizedBox(height: 8),
                        ElevatedButton(
                          onPressed: _hydrateInstantAndRefresh,
                          child: const Text('Retry'),
                        ),
                      ],
                    )
                  else if (!_isSeriesMode && episodes.isNotEmpty) ...[
                    const Text('Available Video Quality',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 4),
                    const Text('Switch quality & audio tracks anytime inside the player.',
                        style: TextStyle(color: Colors.white54, fontSize: 12)),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: List.generate(episodes.first.variants.length, (vIdx) {
                        final v = episodes.first.variants[vIdx];
                        return LiquidTap(
                          onTap: () {
                            final liveSaved = ContinueWatchingStore.findByIdSync(toStrSafe(it['id'])) ?? _savedProgress;
                            final livePosSec = liveSaved != null ? toIntSafe(liveSaved['pos'], 0) : savedPos;
                            _openPlayer(
                              episodes,
                              0,
                              variantIndex: vIdx,
                              resumeAt: livePosSec > 2 ? Duration(seconds: livePosSec) : null,
                            );
                          },
                          child: FastLiquidGlass(
                            borderRadius: 14,
                            tintAlpha: v.qualityRank >= 400 ? 0.24 : 0.14,
                            tintColor: v.qualityRank >= 400 ? const Color(0xFFE50914) : const Color(0xFF1B2438),
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(v.qualityLabel,
                                        style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13)),
                                    const SizedBox(width: 6),
                                    Text(fmtBytes(v.sizeBytes),
                                        style: const TextStyle(color: Colors.white70, fontSize: 11)),
                                  ],
                                ),
                                if (v.extraTags.isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(v.extraTags,
                                      style: const TextStyle(color: Colors.white60, fontSize: 10)),
                                ],
                              ],
                            ),
                          ),
                        );
                      }),
                    ),
                  ] else ...[
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Episodes', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w900)),
                        if (serverSeasons.length > 1)
                          _seasonDropdown(
                            label: toStrSafe(serverSeasons[_serverSeasonIdx]['name'], 'Season ${_serverSeasonIdx + 1}'),
                            selected: _serverSeasonIdx,
                            items: List.generate(
                              serverSeasons.length,
                              (i) => toStrSafe(serverSeasons[i]['name'], 'Season ${i + 1}'),
                            ),
                            onPicked: (idx) {
                              if (_serverSeasonIdx != idx) {
                                setState(() {
                                  _serverSeasonIdx = idx;
                                  _epMeta = {};
                                });
                                _hydrateInstantAndRefresh();
                                _loadEpisodeMetaForActiveSeason();
                              }
                            },
                          )
                        else if (fileSeasons.length > 1)
                          _seasonDropdown(
                            label: 'Season $_selectedFileSeason',
                            selected: fileSeasons.indexOf(_selectedFileSeason).clamp(0, fileSeasons.length - 1).toInt(),
                            items: fileSeasons.map((s) => 'Season $s').toList(),
                            onPicked: (idx) {
                              setState(() {
                                _selectedFileSeason = fileSeasons[idx];
                                _epMeta = {};
                              });
                              _loadEpisodeMetaForActiveSeason();
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    ...List.generate(episodes.length, (epIdx) {
                      final ep = episodes[epIdx];
                      final topV = ep.variants.first;
                      final qualitiesText = ep.variants.map((v) => v.qualityLabel).toSet().join(' • ');
                      final meta = _epMeta[ep.episode];
                      final epDisplayName = (meta != null && meta.name.isNotEmpty) ? meta.name : ep.title;
                      final epStill = (meta != null && meta.stillUrl.isNotEmpty) ? meta.stillUrl : heroImg;
                      final epRuntime = (meta != null && meta.runtimeMin > 0) ? '${meta.runtimeMin}m • ' : '';
                      final epOverview = meta?.overview ?? '';

                      final itemId = toStrSafe(it['id']);
                      final pEntry = _epProgress[EpisodeProgressStore.epKey(itemId, ep.season, ep.episode)];
                      final epPos = pEntry != null ? toIntSafe(pEntry['pos'], 0) : 0;
                      final epDur = pEntry != null ? toIntSafe(pEntry['dur'], 0) : 0;
                      final epWatched = pEntry != null && pEntry['watched'] == true;
                      final double epFrac = epDur > 0 ? (epPos / epDur).clamp(0.0, 1.0).toDouble() : 0.0;
                      final isResumeEp = savedEpNum > 0 && ep.episode == savedEpNum && (savedSeasonNum == 0 || ep.season == savedSeasonNum);
                      final resumeSec = epPos > 3 && !epWatched
                          ? epPos
                          : (isResumeEp && savedPos > 2 ? savedPos : 0);

                      return TvDirectionLock(child: RepaintBoundary(
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: LiquidTap(
                            onTap: () {
                              final liveEp = EpisodeProgressStore.findSync(itemId, ep.season, ep.episode);
                              int liveSec = resumeSec;
                              if (liveEp != null && liveEp['watched'] != true) {
                                final p = toIntSafe(liveEp['pos'], 0);
                                if (p > 2) liveSec = p;
                              } else {
                                final liveCw = ContinueWatchingStore.findByIdSync(itemId);
                                if (liveCw != null && toIntSafe(liveCw['episode'], 0) == ep.episode) {
                                  final p = toIntSafe(liveCw['pos'], 0);
                                  if (p > 2) liveSec = p;
                                }
                              }
                              _openPlayer(
                                episodes,
                                epIdx,
                                resumeAt: liveSec > 2 ? Duration(seconds: liveSec) : null,
                              );
                            },
                            child: Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: const Color(0xFF101420),
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: epWatched
                                      ? const Color(0xFF22C55E).withAlpha(110)
                                      : (isResumeEp ? const Color(0xFFE50914).withAlpha(150) : Colors.white.withAlpha(20)),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(11),
                                        child: Stack(
                                          children: [
                                            CineImage(
                                              url: epStill,
                                              width: 130,
                                              height: 76,
                                              fit: BoxFit.cover,
                                            ),
                                            Positioned.fill(
                                              child: Container(
                                                color: Colors.black.withAlpha(70),
                                                child: const Center(
                                                  child: FastLiquidGlass(
                                                    borderRadius: 24,
                                                    padding: EdgeInsets.all(6),
                                                    child: Icon(Icons.play_arrow_rounded, size: 22, color: Colors.white),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            if (epWatched)
                                              Positioned(
                                                top: 5,
                                                left: 5,
                                                child: Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: const Color(0xFF16A34A),
                                                    borderRadius: BorderRadius.circular(6),
                                                  ),
                                                  child: const Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      Icon(Icons.check_rounded, size: 11, color: Colors.white),
                                                      SizedBox(width: 2),
                                                      Text('Watched', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w900)),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            if (epFrac > 0.02)
                                              Positioned(
                                                left: 0,
                                                right: 0,
                                                bottom: 0,
                                                child: LinearProgressIndicator(
                                                  value: epFrac,
                                                  minHeight: 3.5,
                                                  backgroundColor: Colors.white24,
                                                  color: epWatched ? const Color(0xFF22C55E) : const Color(0xFFE50914),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              '${ep.episode}. $epDisplayName',
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14.5),
                                            ),
                                            const SizedBox(height: 4),
                                            Text(
                                              resumeSec > 2
                                                  ? 'Resume at ${fmtDuration(Duration(seconds: resumeSec))} • $qualitiesText'
                                                  : '$epRuntime$qualitiesText',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: resumeSec > 2 ? const Color(0xFFFACC15) : const Color(0xFF38BDF8),
                                                fontSize: 11,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              'Up to ${fmtBytes(topV.sizeBytes)}${topV.extraTags.isNotEmpty ? " • ${topV.extraTags}" : ""}',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(color: Colors.white54, fontSize: 11),
                                            ),
                                          ],
                                        ),
                                      ),
                                      IconButton(
                                        icon: const Icon(Icons.download_for_offline_rounded, color: Colors.white70, size: 26),
                                        onPressed: () => _showQualityPickerSheet(
                                          ep,
                                          forDownload: true,
                                          epIndex: epIdx,
                                          playlist: episodes,
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (epOverview.isNotEmpty) ...[
                                    const SizedBox(height: 7),
                                    Text(
                                      epOverview,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(color: Colors.white60, fontSize: 11.5, height: 1.35),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      ));
                    }),
                  ],
                  ...(() {
                    final moreList = _computeMoreLikeThis();
                    if (moreList.isEmpty) return const <Widget>[];
                    return <Widget>[
                      const SizedBox(height: 26),
                      const Text('More Like This', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900)),
                      const SizedBox(height: 12),
                      SizedBox(
                        height: 182,
                        child: ListView.separated(
                          cacheExtent: 800,
                          physics: const BouncingScrollPhysics(),
                          scrollDirection: Axis.horizontal,
                          itemCount: moreList.length,
                          separatorBuilder: (_, __) => const SizedBox(width: 10),
                          itemBuilder: (_, idx) {
                            final rel = moreList[idx];
                            final rTag = 'hero_more_${toStrSafe(rel['id'])}_$idx';
                            return RepaintBoundary(
                              child: LiquidTap(
                                onTap: () {
                                  if (widget.onOpenOther != null) {
                                    widget.onOpenOther!(rel, rTag);
                                  } else {
                                    pushCinematic<void>(
                                      context,
                                      DetailScreen(
                                        item: rel,
                                        allCatalog: widget.allCatalog,
                                        heroTag: rTag,
                                        deviceId: widget.deviceId,
                                        userName: widget.userName,
                                        phoneModel: widget.phoneModel,
                                        relays: _relays,
                                        inMyList: false,
                                        onToggleMyList: () {},
                                        onOpenOther: widget.onOpenOther,
                                      ),
                                    );
                                  }
                                },
                                child: Hero(
                                  tag: rTag,
                                  child: Material(
                                    color: Colors.transparent,
                                    child: Container(
                                      width: 120,
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(13),
                                        border: Border.all(color: Colors.white.withAlpha(24)),
                                      ),
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(12),
                                        child: Stack(
                                          fit: StackFit.expand,
                                          children: [
                                            CineImage(
                                              url: toStrSafe(rel['poster']),
                                              width: 120,
                                              height: 182,
                                              fit: BoxFit.cover,
                                            ),
                                            if (toStrSafe(rel['rating']).isNotEmpty)
                                              Positioned(
                                                top: 6,
                                                right: 6,
                                                child: Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: Colors.black.withAlpha(185),
                                                    borderRadius: BorderRadius.circular(6),
                                                  ),
                                                  child: Text(
                                                    '★ ${toStrSafe(rel['rating'])}',
                                                    style: const TextStyle(
                                                      fontSize: 10,
                                                      fontWeight: FontWeight.bold,
                                                      color: Color(0xFFFACC15),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ];
                  })(),
                ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _seasonDropdown({
    required String label,
    required List<String> items,
    required void Function(int) onPicked,
    int selected = 0,
  }) {
    if (DeviceEnv.isTv) {
      // TV: Netflix/Hotstar style horizontal season chips. Left/Right = move, OK = pick.
      return Flexible(
        child: Align(
          alignment: Alignment.centerRight,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: List.generate(items.length, (i) {
                final bool active = i == selected;
                return Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: LiquidTap(
                    onTap: () => onPicked(i),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                      decoration: BoxDecoration(
                        color: active ? Colors.white : Colors.white.withAlpha(22),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        items[i],
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                          color: active ? Colors.black : Colors.white,
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
      );
    }
    return PopupMenuButton<int>(
      color: const Color(0xFF141824),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      onSelected: onPicked,
      itemBuilder: (_) => List.generate(
        items.length,
        (i) => PopupMenuItem<int>(value: i, child: Text(items[i])),
      ),
      child: FastLiquidGlass(
        borderRadius: 12,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
            const SizedBox(width: 4),
            const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
          ],
        ),
      ),
    );
  }
}

// ================= NETFLIX + LIQUID GLASS VIDEO PLAYER (100% SILENT AUTO-FAILOVER + EXACT RESUME) =================

class CinePlayerScreen extends StatefulWidget {
  final Map<String, dynamic> item;
  final List<EpisodeGroup> episodes;
  final int startEpisodeIndex;
  final int? startVariantIndex;
  final int serverSeasonIndex;
  final Duration? initialSeekPosition;
  final Map<int, EpisodeMeta> episodeMeta;
  final String token;
  final List<String> relays;
  final String deviceId;
  final String userName;
  final String phoneModel;
  final String? offlineFilePath;

  const CinePlayerScreen({
    super.key,
    required this.item,
    required this.episodes,
    required this.startEpisodeIndex,
    this.startVariantIndex,
    this.serverSeasonIndex = 0,
    this.initialSeekPosition,
    this.episodeMeta = const <int, EpisodeMeta>{},
    required this.token,
    required this.relays,
    required this.deviceId,
    required this.userName,
    this.phoneModel = 'Android',
    this.offlineFilePath,
  });

  @override
  State<CinePlayerScreen> createState() => _CinePlayerScreenState();
}

class _CinePlayerScreenState extends State<CinePlayerScreen> with WidgetsBindingObserver {
  // Hybrid Engine: Native Android Media3 SurfaceView (True Hardware HDR10/HDR10+/HLG/DV)
  // + Automatic Silent Fallback to media_kit (mpv) if Media3 isn't registered or hits a codec error.
  static const MethodChannel _probeChannel = MethodChannel('cinevault/media3_probe');

  Player? _player;
  VideoController? _controller;
  bool _mediaKitReady = false;

  bool _engineChecked = false;
  bool _useNativeMedia3 = false;
  bool _nativeViewReady = false;
  bool _fallingBackToMediaKit = false;
  MethodChannel? _nativeChannel;
  Timer? _nativeInitTimeout;
  Widget? _cachedNativeSurface;

  List<Map<String, String>> _nativeAudioTracks = [];
  List<Map<String, String>> _nativeSubTracks = [];
  String _nativeAudioId = '';
  String _nativeSubId = 'no';
  String _lastOpenedUrl = '';
  Map<String, String> _lastOpenedHeaders = const <String, String>{};

  late List<EpisodeGroup> _episodes;
  late String _activeToken;
  String _activeMirrorKey = '';
  final Set<String> _failedMirrorKeys = {};
  bool _isFailingOver = false;
  bool _noMoreMirrors = false;
  Timer? _stallWatchdogTimer;
  Duration _lastProgressPos = Duration.zero;
  Duration _lastProgressBuf = Duration.zero;
  bool _tried1080Stepdown = false;

  int _epIdx = 0;
  int _varIdx = 0;
  // Clean first-start UX: no giant pause/play overlay stuck over video when playback starts!
  bool _showControls = false;
  bool _locked = false;
  String _routeBadge = 'STARTING...';
  // Isolated ValueNotifiers -> 0 root setState() calls on playback ticks -> locked 144Hz UI & notification swipe!
  final ValueNotifier<Duration> _posNotifier = ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<Duration> _bufNotifier = ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<Duration> _durNotifier = ValueNotifier<Duration>(Duration.zero);
  int _nextEpDiskPreloadedIdx = -1;
  Duration get _pos => _posNotifier.value;
  Duration get _buf => _bufNotifier.value;
  Duration get _dur => _durNotifier.value;
  set _pos(Duration v) {
    if (_posNotifier.value != v) _posNotifier.value = v;
  }
  set _buf(Duration v) {
    if (_bufNotifier.value != v) _bufNotifier.value = v;
  }
  set _dur(Duration v) {
    if (_durNotifier.value != v) _durNotifier.value = v;
  }

  bool _playing = true;
  bool _buffering = true;
  double _rate = 1.0;
  BoxFit _videoFit = BoxFit.contain;
  Directory? _mpvCacheDir;
  Timer? _hideTimer;
  Timer? _progressSaveTimer;
  final FocusNode _playerRootFocus = FocusNode();
  final FocusNode _playPauseFocus = FocusNode();
  final FocusNode _backFocus = FocusNode();
  final FocusNode _rewFocus = FocusNode();
  final FocusNode _fwdFocus = FocusNode();
  final Map<int, FocusNode> _pillFocusMap = <int, FocusNode>{};
  final List<FocusNode> _pillOrder = <FocusNode>[];
  int _lastPillIdx = 0;

  Duration? _pendingSeek;
  bool _seekApplied = false;
  bool _seekingNow = false;
  bool _openingMedia = false;
  bool _newStreamDurationSeen = false;
  bool _isMpvSeeking = false;
  bool _hasCompletedFirstFrameOnce = false;
  int _lastGoodPosSec = 0;
  int _seekAttempts = 0;
  int _openGen = 0;
  DateTime? _resumeGuardUntil;

  double _brightness = 1.0;
  double _volume = 1.0;
  double _audioBoost = 1.0;
  double _audioDelay = 0.0;
  double _subFontSize = 26.0;
  int _subColorIdx = 0;
  String _detectedHdrTag = ''; // '', 'HDR10', 'HLG', 'DV'
  bool _streamColorProbed = false;
  bool _streamPrimariesWide = false;
  bool _isHold2x = false;
  bool _nextEpDismissed = false;
  bool _showBrightnessHud = false;
  bool _showVolumeHud = false;
  Timer? _hudTimer;

  bool _scrubbing = false;
  Duration _scrubStartPos = Duration.zero;
  Duration _scrubTargetPos = Duration.zero;

  String _doubleTapFeedback = '';
  bool _doubleTapLeft = false;
  Timer? _dtTimer;

  static const List<Color> _subPalette = [
    Colors.white,
    Color(0xFFFACC15),
    Color(0xFF38BDF8),
  ];

  static const List<int> _subPaletteHex = [
    0xFFFFFFFF,
    0xFFFACC15,
    0xFF38BDF8,
  ];

  // Fallback Flutter GPU HDR10->SDR lift (only used if media_kit fallback runs on Android)
  static const ColorFilter _hdrToSdrColorFilter = ColorFilter.matrix(<double>[
    1.7277, -0.3158, -0.0319, 0.0000, -12.0000,
    -0.0939, 1.5058, -0.0319, 0.0000, -12.0000,
    -0.0939, -0.3158, 1.7897, 0.0000, -12.0000,
    0.0000,  0.0000,  0.0000, 1.0000,   0.0000,
  ]);

  EpisodeGroup? get _currentEpisode =>
      (_episodes.isNotEmpty && _epIdx < _episodes.length)
          ? _episodes[_epIdx]
          : null;

  QualityVariant? get _currentVariant {
    final ep = _currentEpisode;
    if (ep == null || ep.variants.isEmpty) return null;
    return ep.variants[_varIdx.clamp(0, ep.variants.length - 1).toInt()];
  }

  String _episodeDisplayTitle(EpisodeGroup ep) {
    final m = widget.episodeMeta[ep.episode];
    if (m != null && m.name.isNotEmpty) return m.name;
    return ep.title;
  }

  String get _fitKey => _videoFit == BoxFit.contain
      ? 'contain'
      : (_videoFit == BoxFit.cover ? 'cover' : 'fill');

  int get _currentSubColorHex =>
      _subPaletteHex[_subColorIdx.clamp(0, _subPaletteHex.length - 1).toInt()];

  void _clearResumeGuard() {
    final hadPending = _pendingSeek != null && !_seekApplied;
    _pendingSeek = null;
    _seekApplied = true;
    _resumeGuardUntil = null;
    _applyBoostedVolume();
    if (hadPending && mounted) setState(() {});
  }

  Future<void> _setMpvProp(String key, String value) async {
    final p = _player;
    if (p == null) return;
    try {
      final np = p.platform as dynamic;
      await np.setProperty(key, value);
    } catch (_) {}
  }

  Future<String> _getMpvProp(String key) async {
    final p = _player;
    if (p == null) return '';
    try {
      final np = p.platform as dynamic;
      final val = await np.getProperty(key);
      return val?.toString().trim().toLowerCase() ?? '';
    } catch (_) {
      return '';
    }
  }

  Timer? _tvSeekTimer;
  int? _tvPendingSeekSec;
  int _lastVolSendMs = 0;

  void _applyBoostedVolume() {
    final double rawPct = (_volume * 100.0 * _audioBoost).clamp(0.0, 200.0).toDouble();
    if (_useNativeMedia3) {
      // Native Media3 uses normalized 0.0..1.0 volume; clamping to 1.0 avoids TV AudioTrack overdrive lag
      final double normVol = (_volume * min(1.35, _audioBoost)).clamp(0.0, 1.0).toDouble();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (nowMs - _lastVolSendMs < 40) return;
      _lastVolSendMs = nowMs;
      _nativeChannel?.invokeMethod<void>('setVolume', {'volume': (normVol * 100.0).round()}).catchError((_) {});
    } else {
      _player?.setVolume(rawPct);
    }
  }

  void _seekTo(Duration target) {
    _lastGoodPosSec = target.inSeconds;
    _pos = target;
    if (_useNativeMedia3) {
      _nativeChannel?.invokeMethod<void>('seek', {'posMs': target.inMilliseconds}).catchError((_) {});
    } else {
      _player?.seek(target);
    }
  }

  void _scheduleSmoothStepSeek(bool isLeft) {
    _stallWatchdogTimer?.cancel();
    _clearResumeGuard();
    final int maxSec = max(1, _dur.inSeconds);
    final int delta = isLeft ? -10 : 10;
    final int baseSec = _tvPendingSeekSec ?? _pos.inSeconds;
    final int nextSec = (baseSec + delta).clamp(0, maxSec).toInt();
    _tvPendingSeekSec = nextSec;
    _pos = Duration(seconds: nextSec);
    _lastGoodPosSec = nextSec;

    if (!DeviceEnv.isDesktop) HapticFeedback.lightImpact();
    _dtTimer?.cancel();
    setState(() {
      _doubleTapLeft = isLeft;
      _doubleTapFeedback = isLeft ? '« 10s' : '10s »';
    });
    _dtTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _doubleTapFeedback = '');
    });

    _tvSeekTimer?.cancel();
    _tvSeekTimer = Timer(Duration(milliseconds: DeviceEnv.isTv ? 260 : 120), () {
      final commitSec = _tvPendingSeekSec;
      _tvPendingSeekSec = null;
      if (!mounted || commitSec == null) return;
      final commitDur = Duration(seconds: commitSec);
      _seekTo(commitDur);
      _persistProgressNow(overridePos: commitDur);
    });
  }

  void _togglePlayPause() {
    final bool nextPlaying = !_playing;
    if (mounted) setState(() => _playing = nextPlaying);
    if (nextPlaying) {
      _scheduleAutoHide();
    } else {
      _hideTimer?.cancel();
      _persistProgressNow();
    }
    if (_useNativeMedia3) {
      _nativeChannel?.invokeMethod<void>(nextPlaying ? 'play' : 'pause').catchError((_) {});
    } else {
      _player?.playOrPause();
    }
  }

  void _setPlaybackRate(double rate) {
    if (_useNativeMedia3) {
      _nativeChannel?.invokeMethod<void>('setRate', {'rate': rate}).catchError((_) {});
    } else {
      _player?.setRate(rate);
    }
  }

  void _applyNativeFit() {
    if (_useNativeMedia3) {
      _nativeChannel?.invokeMethod<void>('setFit', {'fit': _fitKey}).catchError((_) {});
    } else if (Platform.isWindows && _player != null) {
      unawaited(_setMpvProp('keepaspect', _videoFit == BoxFit.fill ? 'no' : 'yes'));
      unawaited(_setMpvProp('panscan', _videoFit == BoxFit.cover ? '1.0' : '0.0'));
    }
  }

  void _applyNativeSubStyle() {
    if (_useNativeMedia3) {
      _nativeChannel?.invokeMethod<void>('setSubStyle', {
        'size': _subFontSize,
        'color': _currentSubColorHex,
      }).catchError((_) {});
    }
  }

  Future<void> _cycleAudioBoost() async {
    HapticFeedback.selectionClick();
    setState(() {
      if (_audioBoost < 1.4) {
        _audioBoost = 1.5;
      } else if (_audioBoost < 1.9) {
        _audioBoost = 2.0;
      } else {
        _audioBoost = 1.0;
      }
    });
    _applyBoostedVolume();
    _flashHud(volume: true);
    final p = await SharedPreferences.getInstance();
    await p.setDouble('audio_boost_mult', _audioBoost);
  }

  Future<void> _setAudioDelay(double nextDelay) async {
    final clamped = (nextDelay.clamp(-2.0, 2.0).toDouble() * 10).round() / 10.0;
    setState(() => _audioDelay = clamped);
    if (!_useNativeMedia3) {
      await _setMpvProp('audio-delay', clamped.toStringAsFixed(2));
    }
  }

  Future<void> _saveSubPrefs() async {
    _applyNativeSubStyle();
    final p = await SharedPreferences.getInstance();
    await p.setDouble('sub_font_size', _subFontSize);
    await p.setInt('sub_color_idx', _subColorIdx);
  }

  bool get _isHdrOrDvActive {
    if (_streamColorProbed) {
      return _detectedHdrTag.isNotEmpty || _streamPrimariesWide;
    }
    if (_detectedHdrTag.isNotEmpty || _streamPrimariesWide) return true;
    final v = _currentVariant;
    if (v == null) return false;
    final text = '${v.qualityLabel} ${v.extraTags} ${v.fileName}'.toLowerCase();
    return text.contains('hdr') ||
        text.contains('hlg') ||
        text.contains('dolby vision') ||
        text.contains('dovi') ||
        RegExp(r'(?:^|[\s._\-\[\(])dv(?:$|[\s._\-\]\)])').hasMatch(text);
  }

  Future<void> _probeStreamColorMeta(int myGen) async {
    if (_useNativeMedia3) return;
    for (final delayMs in const [350, 1000, 2200]) {
      await Future<void>.delayed(Duration(milliseconds: delayMs));
      if (!mounted || myGen != _openGen || _useNativeMedia3) return;

      final gamma = await _getMpvProp('video-params/gamma');
      final prim = await _getMpvProp('video-params/primaries');
      final matrix = await _getMpvProp('video-params/colormatrix');

      if (gamma.isEmpty && prim.isEmpty && matrix.isEmpty) continue;

      String nextTag = _detectedHdrTag;
      bool nextWide = _streamPrimariesWide;

      if (gamma.isNotEmpty && gamma != 'unknown') {
        if (gamma.contains('dolby') || gamma == 'dovi') {
          nextTag = 'DV';
        } else if (gamma == 'pq' || gamma.contains('2084')) {
          nextTag = 'HDR10';
        } else if (gamma == 'hlg' || gamma.contains('std-b67')) {
          nextTag = 'HLG';
        } else if (!matrix.contains('dolby')) {
          nextTag = '';
        }
      }
      if (matrix.contains('dolby')) {
        nextTag = 'DV';
      }
      if (prim.contains('2020') || matrix.contains('2020')) {
        nextWide = true;
        if (nextTag.isEmpty) nextTag = 'HDR10';
      } else if (prim.isNotEmpty && prim != 'unknown') {
        nextWide = false;
      }

      final changed = !_streamColorProbed ||
          nextTag != _detectedHdrTag ||
          nextWide != _streamPrimariesWide;
      _streamColorProbed = true;
      _detectedHdrTag = nextTag;
      _streamPrimariesWide = nextWide;

      if (changed) {
        await _applyHdrColorSettings();
        if (mounted) setState(() {});
      }
      if (gamma.isNotEmpty && gamma != 'unknown') return;
    }
  }

  Future<void> _applyHdrColorSettings() async {
    if (_useNativeMedia3 || _player == null) return;
    await _setMpvProp('hwdec-codecs', 'all');
    await _setMpvProp(
      'hwdec',
      Platform.isAndroid ? 'mediacodec' : 'auto',
    );

    if (Platform.isAndroid) {
      await _setMpvProp('hdr-compute-peak', 'no');
      await _setMpvProp('brightness', '0');
      await _setMpvProp('contrast', '0');
      await _setMpvProp('saturation', '0');
      await _setMpvProp('gamma', '0');
      return;
    }

    final bool hdr = _isHdrOrDvActive;
    if (hdr) {
      await _setMpvProp('hdr-compute-peak', 'no');
      await _setMpvProp('gamut-mapping-mode', Platform.isWindows ? 'clip' : 'perceptual');
      await _setMpvProp('tone-mapping', Platform.isWindows ? 'hable' : 'bt.2390');
      await _setMpvProp('target-prim', 'bt.709');
      await _setMpvProp('target-trc', 'gamma2.2');
      await _setMpvProp('target-peak', '203');
    } else {
      await _setMpvProp('tone-mapping', 'auto');
      await _setMpvProp('target-prim', 'auto');
      await _setMpvProp('target-trc', 'auto');
      await _setMpvProp('target-peak', 'auto');
    }
  }

  void _startHold2x() {
    if (_locked || _isHold2x) return;
    HapticFeedback.mediumImpact();
    setState(() => _isHold2x = true);
    _setPlaybackRate(2.0);
  }

  void _endHold2x() {
    if (!_isHold2x) return;
    setState(() => _isHold2x = false);
    _setPlaybackRate(_rate);
  }

  Map<String, dynamic> _extractResolveContext() {
    final serverSeasons = toMapListSafe(widget.item['seasons']);
    final useSeason = serverSeasons.isNotEmpty &&
        widget.serverSeasonIndex >= 0 &&
        widget.serverSeasonIndex < serverSeasons.length;
    final folderId = useSeason
        ? toStrSafe(serverSeasons[widget.serverSeasonIndex]['folderId'])
        : toStrSafe(widget.item['streamUrl']);
    final password = useSeason
        ? toStrSafe(serverSeasons[widget.serverSeasonIndex]['password'] ?? widget.item['password'])
        : toStrSafe(widget.item['password']);
    final tfList = toMapListSafe(widget.item['targetFiles']);
    final tfIds = useSeason
        ? <String>[]
        : tfList.map((e) => toStrSafe(e['id'])).where((s) => s.isNotEmpty).toList();
    final tfNames = useSeason
        ? <String>[]
        : tfList.map((e) => toStrSafe(e['name'])).where((s) => s.isNotEmpty).toList();
    return {
      'folderId': folderId,
      'password': password,
      'tfIds': tfIds,
      'tfNames': tfNames,
    };
  }

  void _hydrateMirrorKey() {
    if (widget.offlineFilePath != null) return;
    final ctx = _extractResolveContext();
    final key = ResolvePreloadCache.instance.makeKey(
      ctx['folderId'] as String,
      ctx['password'] as String,
      ctx['tfIds'] as List<String>,
    );
    final cached = ResolvePreloadCache.instance.getCached(key);
    if (cached != null) {
      _activeMirrorKey = cached.mirrorKey;
    }
  }

  void _armStallWatchdog() {
    _stallWatchdogTimer?.cancel();
    if (widget.offlineFilePath != null || _isFailingOver || _noMoreMirrors || _scrubbing) {
      return;
    }
    final bool is4k = (_currentVariant?.qualityRank ?? 0) >= 400;
    final int waitSec = (_pendingSeek != null && !_seekApplied)
        ? (Platform.isWindows || is4k ? 34 : 24)
        : (Platform.isWindows ? (is4k ? 28 : 20) : (is4k ? 18 : 13));
    final Duration snapPos = _pos;
    final Duration snapBuf = _buf;
    _stallWatchdogTimer = Timer(Duration(seconds: waitSec), () {
      if (!mounted ||
          widget.offlineFilePath != null ||
          _isFailingOver ||
          _scrubbing ||
          _seekingNow ||
          _isMpvSeeking ||
          _openingMedia) return;
      // If position OR buffer grew while waiting, stream is actively downloading -> re-arm instead of killing!
      if (_pos.inSeconds > snapPos.inSeconds + 1 || _buf.inSeconds > snapBuf.inSeconds + 2) {
        if (_buffering) _armStallWatchdog();
        return;
      }
      if (_buffering) {
        if (HybridEngine.lastDiag.isEmpty) HybridEngine.lastDiag = 'STALL';
        _triggerSilentFailover();
      }
    });
  }

  Future<void> _triggerSilentFailover() async {
    if (widget.offlineFilePath != null || _isFailingOver || _noMoreMirrors || !mounted) {
      return;
    }
    _stallWatchdogTimer?.cancel();
    _isFailingOver = true;

    final resumePos = (_pendingSeek != null && !_seekApplied)
        ? _pendingSeek!
        : (_pos.inSeconds > 2 ? _pos : (_lastGoodPosSec > 2 ? Duration(seconds: _lastGoodPosSec) : Duration.zero));
    final curEp = _currentEpisode;
    final curSeason = curEp?.season ?? 0;
    final curEpNum = curEp?.episode ?? 0;
    final curQuality = _currentVariant?.qualityLabel;
    final oldUrl = _currentVariant?.directUrl ?? '';
    if (oldUrl.isNotEmpty) {
      ResolvePreloadCache.instance.invalidateWarmTarget(oldUrl);
    }
    if (_activeMirrorKey.isNotEmpty) {
      _failedMirrorKeys.add(_activeMirrorKey);
    }

    final ctx = _extractResolveContext();
    final result = await ResolvePreloadCache.instance.resolveSilentRoundRobin(
      folderId: ctx['folderId'] as String,
      password: ctx['password'] as String,
      tfIds: ctx['tfIds'] as List<String>,
      tfNames: ctx['tfNames'] as List<String>,
      excludeAccounts: _failedMirrorKeys.toList(),
      purpose: 'play',
      saveToCache: true,
    );

    if (!mounted) {
      _isFailingOver = false;
      return;
    }

    final entry = result.entry;
    if (entry == null || entry.rawFiles.isEmpty) {
      // Before giving up on 4K UHD (e.g. heavy 4K stall on laptop or Buzz 4K unavailable with no other mirror),
      // auto step-down to 1080p on the current episode so playback continues smoothly!
      final curRank = _currentVariant?.qualityRank ?? 0;
      if (!_tried1080Stepdown && curEp != null && curRank >= 400 && curEp.variants.length > 1) {
        int stepIdx = curEp.variants.indexWhere(
          (v) => v.qualityRank == 300 || v.qualityLabel.toLowerCase().contains('1080'),
        );
        if (stepIdx == -1) {
          stepIdx = curEp.variants.indexWhere((v) => v.qualityRank < 400);
        }
        if (stepIdx != -1 && stepIdx != _varIdx) {
          _tried1080Stepdown = true;
          try {
            await _openEpisode(
              _epIdx,
              variantIdx: stepIdx,
              resumeAt: resumePos,
              forceFreshRoute: true,
            );
          } finally {
            _isFailingOver = false;
          }
          return;
        }
      }
      _isFailingOver = false;
      if (result.noMoreMirrors) {
        _noMoreMirrors = true;
        _pendingSeek = null;
        _seekApplied = true;
        if (mounted) {
          setState(() {
            _buffering = false;
            _routeBadge = HybridEngine.lastDiag.isNotEmpty
                ? 'UNAVAILABLE (${HybridEngine.lastDiag})'
                : 'UNAVAILABLE';
          });
        }
      }
      return;
    }

    final allGroups = MediaGrouper.groupFiles(
      entry.rawFiles,
      toStrSafe(widget.item['title'], 'Play'),
    );
    List<EpisodeGroup> newPlaylist = allGroups;
    final epOnly = allGroups.where((g) => g.isEpisode).toList();
    if (epOnly.isNotEmpty) {
      if (curSeason > 0) {
        final sameSeason = epOnly.where((g) => g.season == curSeason).toList();
        newPlaylist = sameSeason.isNotEmpty ? sameSeason : epOnly;
      } else {
        newPlaylist = epOnly;
      }
    }

    if (newPlaylist.isEmpty) {
      _isFailingOver = false;
      return;
    }

    int targetEpIdx = _epIdx.clamp(0, newPlaylist.length - 1).toInt();
    if (curEpNum > 0) {
      final m = newPlaylist.indexWhere(
        (g) => g.episode == curEpNum && (curSeason == 0 || g.season == curSeason),
      );
      if (m != -1) targetEpIdx = m;
    }

    final targetEp = newPlaylist[targetEpIdx];
    final bool switchedToGoFile = targetEp.variants.isNotEmpty &&
        !HybridEngine.isBuzzheavierUrl(targetEp.variants.first.directUrl);
    final bool was4k = (_currentVariant?.qualityRank ?? 0) >= 400 ||
        (curQuality ?? '').toLowerCase().contains('4k');

    // If Buzzheavier 4K failed/switched to GoFile (where 4K is not uploaded), ALWAYS pick 1080p cleanly!
    int? explicitVarIdx;
    String? nextKeepQuality = curQuality;
    if (switchedToGoFile && was4k) {
      final idx1080 = targetEp.variants.indexWhere(
        (v) => v.qualityRank == 300 || v.qualityLabel.toLowerCase().contains('1080'),
      );
      explicitVarIdx = idx1080 != -1 ? idx1080 : targetEp.defaultVariantIndex;
      nextKeepQuality = null;
    } else if (curQuality != null) {
      final exactIdx = targetEp.variants.indexWhere((v) => v.qualityLabel == curQuality);
      if (exactIdx == -1) {
        // Requested quality (e.g. 4K UHD) not present on this mirror -> explicitly select 1080p!
        final idx1080 = targetEp.variants.indexWhere(
          (v) => v.qualityRank == 300 || v.qualityLabel.toLowerCase().contains('1080'),
        );
        explicitVarIdx = idx1080 != -1 ? idx1080 : targetEp.defaultVariantIndex;
        nextKeepQuality = null;
      }
    }

    _episodes = newPlaylist;
    _activeToken = entry.token;
    _activeMirrorKey = entry.mirrorKey;

    try {
      await _openEpisode(
        targetEpIdx,
        variantIdx: explicitVarIdx,
        keepQualityLabel: nextKeepQuality,
        resumeAt: resumePos,
        forceFreshRoute: true,
      );
    } finally {
      _isFailingOver = false;
    }
  }

  // Silent Automatic Fallback from Native Media3 -> media_kit (mpv) on unsupported codecs / DV Profile 5
  Future<void> _fallbackToMediaKit() async {
    if (_fallingBackToMediaKit || !_useNativeMedia3 || !mounted) return;
    _fallingBackToMediaKit = true;
    _nativeInitTimeout?.cancel();
    _stallWatchdogTimer?.cancel();

    final int resumeSec = (_pendingSeek != null && !_seekApplied)
        ? _pendingSeek!.inSeconds
        : (_pos.inSeconds > 2 ? _pos.inSeconds : _lastGoodPosSec);
    final Duration? resumeDur = resumeSec > 2 ? Duration(seconds: resumeSec) : null;

    final ch = _nativeChannel;
    _nativeChannel = null;
    if (ch != null) {
      ch.setMethodCallHandler(null);
      try {
        await ch.invokeMethod<void>('stop');
      } catch (_) {}
    }

    if (!mounted) return;
    setState(() {
      _useNativeMedia3 = false;
      _nativeViewReady = false;
      _buffering = true;
    });

    await _ensureMediaKitInitialized();
    if (!mounted) return;

    if (widget.offlineFilePath != null) {
      await _openOfflineInMediaKit(resumeAt: resumeDur);
    } else if (_lastOpenedUrl.isNotEmpty) {
      await _openDirectUrlInMediaKit(
        _lastOpenedUrl,
        _lastOpenedHeaders,
        resumeAt: resumeDur,
      );
    } else {
      await _openEpisode(
        _epIdx,
        variantIdx: _varIdx,
        resumeAt: resumeDur,
        tryResumeSaved: resumeDur == null,
      );
    }
  }

  @override
  void initState() {
    super.initState();
    if (DeviceEnv.isTv) TvRemoteController.pushNavOverride(_tvNav);
    TvRemoteController.inPlayer = true;
    TvRemoteController.playerControlsVisible = false;
    WidgetsBinding.instance.addObserver(this);
    _episodes = List<EpisodeGroup>.from(widget.episodes);
    _activeToken = widget.token;
    _epIdx = widget.startEpisodeIndex;
    if (_episodes.isNotEmpty && _epIdx < _episodes.length) {
      _varIdx = widget.startVariantIndex ?? _episodes[_epIdx].defaultVariantIndex;
    } else {
      _varIdx = widget.startVariantIndex ?? 0;
    }
    if (widget.initialSeekPosition != null && widget.initialSeekPosition!.inSeconds > 2) {
      _lastGoodPosSec = widget.initialSeekPosition!.inSeconds;
    }
    _hydrateMirrorKey();

    if ((Platform.isAndroid || Platform.isIOS) && !DeviceEnv.isTv) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
    if (Platform.isAndroid && !DeviceEnv.isTv) {
      unawaited(FlutterDisplayMode.setHighRefreshRate().catchError((_) {}));
    }
    _bootstrapEngine();
    _progressSaveTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _persistProgressNow();
    });
  }

  Future<void> _bootstrapEngine() async {
    try {
      final p = await SharedPreferences.getInstance();
      if (mounted) {
        setState(() {
          _audioBoost = p.getDouble('audio_boost_mult') ?? 1.0;
          _subFontSize = p.getDouble('sub_font_size') ?? 26.0;
          _subColorIdx = (p.getInt('sub_color_idx') ?? 0).clamp(0, 2).toInt();
        });
      }
    } catch (_) {}

    bool media3Available = false;
    if (Platform.isAndroid) {
      try {
        final ok = await _probeChannel
            .invokeMethod<bool>('isAvailable')
            .timeout(const Duration(milliseconds: 500));
        media3Available = ok == true;
      } catch (_) {
        media3Available = false;
      }
    }

    if (!mounted) return;

    if (media3Available) {
      _cachedNativeSurface = RepaintBoundary(
        child: PlatformViewLink(
          viewType: 'cinevault/media3_view',
          surfaceFactory: (context, controller) {
            return AndroidViewSurface(
              controller: controller as AndroidViewController,
              gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
              hitTestBehavior: PlatformViewHitTestBehavior.transparent,
            );
          },
          onCreatePlatformView: (params) {
            return PlatformViewsService.initExpensiveAndroidView(
              id: params.id,
              viewType: 'cinevault/media3_view',
              layoutDirection: TextDirection.ltr,
              creationParams: const <String, dynamic>{},
              creationParamsCodec: const StandardMessageCodec(),
              onFocus: () {
                params.onFocusChanged(true);
              },
            )
              ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
              ..addOnPlatformViewCreatedListener(_onNativeViewCreated)
              ..create();
          },
        ),
      );
      setState(() {
        _useNativeMedia3 = true;
        _engineChecked = true;
      });
      _nativeInitTimeout?.cancel();
      _nativeInitTimeout = Timer(Duration(milliseconds: DeviceEnv.isTv ? 2500 : 4000), () {
        if (mounted && _useNativeMedia3 && !_nativeViewReady) {
          _fallbackToMediaKit();
        }
      });
    } else {
      setState(() {
        _useNativeMedia3 = false;
        _engineChecked = true;
      });
      await _ensureMediaKitInitialized();
      if (!mounted) return;
      if (widget.offlineFilePath != null) {
        await _openOfflineInMediaKit(resumeAt: widget.initialSeekPosition);
      } else {
        await _openEpisode(
          _epIdx,
          variantIdx: _varIdx,
          resumeAt: widget.initialSeekPosition,
          tryResumeSaved: widget.initialSeekPosition == null,
        );
      }
    }
  }

  void _onNativeViewCreated(int viewId) {
    if (!mounted || !_useNativeMedia3) return;
    _nativeInitTimeout?.cancel();
    _nativeChannel?.setMethodCallHandler(null);
    _nativeChannel = MethodChannel('cinevault/media3_view_$viewId');
    _nativeChannel!.setMethodCallHandler(_handleNativeCall);
    _nativeViewReady = true;

    if (widget.offlineFilePath != null) {
      unawaited(_openOfflineInMedia3(resumeAt: widget.initialSeekPosition));
    } else {
      unawaited(_openEpisode(
        _epIdx,
        variantIdx: _varIdx,
        resumeAt: widget.initialSeekPosition,
        tryResumeSaved: widget.initialSeekPosition == null,
      ));
    }
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (!mounted || !_useNativeMedia3) return null;
    switch (call.method) {
      case 'onState':
        final args = toMapSafe(call.arguments);
        final posMs = toIntSafe(args['posMs'], 0);
        final bufMs = toIntSafe(args['bufferedMs'], posMs);
        final durMs = toIntSafe(args['durMs'], 0);
        final isPlaying = args['playing'] == true;
        final isBuffering = args['buffering'] == true;
        final hdrTag = toStrSafe(args['hdrTag']);

        final newPos = Duration(milliseconds: posMs);
        final newBuf = Duration(milliseconds: bufMs);
        final newDur = Duration(milliseconds: durMs);

        if ((newPos - _lastProgressPos).inMilliseconds.abs() > 350) {
          _lastProgressPos = newPos;
          _stallWatchdogTimer?.cancel();
        }

        bool pendingCleared = false;
        if (_pendingSeek != null && !_seekApplied) {
          final targetMs = _pendingSeek!.inMilliseconds;
          if (durMs > 0 && ((posMs - targetMs).abs() <= 15000 || (!isBuffering && posMs > 500))) {
            _pendingSeek = null;
            _seekApplied = true;
            pendingCleared = true;
          }
        }

        final bool waitingForResume = _pendingSeek != null &&
            !_seekApplied &&
            (posMs - _pendingSeek!.inMilliseconds).abs() > 15000;

        if (!waitingForResume && !_scrubbing && newPos.inSeconds > 0) {
          _lastGoodPosSec = newPos.inSeconds;
        }

        // Update ValueNotifiers ONLY (zero root setState on playback clock ticks -> locked 144Hz!)
        if (durMs > 0) _dur = newDur;
        if (!_scrubbing && !waitingForResume) {
          _pos = newPos;
          _buf = newBuf;
        }
        // Once active stream is safely 25s+ buffered ahead on fast internet, gently pre-cache next episode's start!
        if (!isBuffering &&
            isPlaying &&
            (bufMs - posMs) >= 25000 &&
            widget.offlineFilePath == null &&
            _epIdx + 1 < _episodes.length &&
            _nextEpDiskPreloadedIdx != _epIdx + 1) {
          _nextEpDiskPreloadedIdx = _epIdx + 1;
          final nextEp = _episodes[_epIdx + 1];
          final curQ = _currentVariant?.qualityLabel;
          int nextVIdx = nextEp.defaultVariantIndex;
          if (curQ != null) {
            final qm = nextEp.variants.indexWhere((v) => v.qualityLabel == curQ);
            if (qm != -1) nextVIdx = qm;
          }
          if (nextEp.variants.isNotEmpty) {
            final nextVar = nextEp.variants[nextVIdx.clamp(0, nextEp.variants.length - 1).toInt()];
            if (nextVar.directUrl.isNotEmpty) {
              unawaited(() async {
                final t = await ResolvePreloadCache.instance.warmOrPickTarget(
                  nextVar.directUrl,
                  _activeToken,
                  widget.relays,
                );
                if (t.url.isNotEmpty && mounted && !_buffering) {
                  await NativeMediaPreloader.preloadStream(
                    url: t.url,
                    headers: t.headers,
                    cacheKey: nextVar.directUrl,
                    fileSize: nextVar.sizeBytes,
                    headBytes: 4 * 1024 * 1024,
                    sniSplit: t.sniSplit,
                  );
                }
              }());
            }
          }
        }

        final bool prevPlaying = _playing;
        final bool discreteChanged = pendingCleared ||
            isPlaying != _playing ||
            isBuffering != _buffering ||
            hdrTag != _detectedHdrTag;

        if (discreteChanged && mounted) {
          setState(() {
            _playing = isPlaying;
            _buffering = isBuffering;
            _detectedHdrTag = hdrTag;
          });
        }

        if (isPlaying && !prevPlaying) {
          _scheduleAutoHide();
        } else if (!isPlaying && prevPlaying) {
          _stallWatchdogTimer?.cancel();
          _persistProgressNow();
        }
        if (isBuffering) {
          _armStallWatchdog();
        } else {
          _stallWatchdogTimer?.cancel();
        }
        return null;

      case 'onTracks':
        final args = toMapSafe(call.arguments);
        final rawAudio = toMapListSafe(args['audio']);
        final rawSub = toMapListSafe(args['subtitle']);
        final selAudio = toStrSafe(args['selectedAudioId']);
        final selSub = toStrSafe(args['selectedSubtitleId'], 'no');
        final hdrTag = toStrSafe(args['hdrTag']);
        final unsupportedAudio = args['unsupportedAudio'] == true;
        final unsupportedVideo = args['unsupportedVideo'] == true;

        _nativeAudioTracks = rawAudio
            .map((m) => {
                  'id': toStrSafe(m['id']),
                  'title': toStrSafe(m['title']),
                  'language': toStrSafe(m['language']),
                })
            .toList();
        _nativeSubTracks = rawSub
            .map((m) => {
                  'id': toStrSafe(m['id']),
                  'title': toStrSafe(m['title']),
                  'language': toStrSafe(m['language']),
                })
            .toList();
        _nativeAudioId = selAudio;
        _nativeSubId = selSub;

        if (hdrTag != _detectedHdrTag && mounted) {
          setState(() => _detectedHdrTag = hdrTag);
        }

        if (unsupportedVideo || unsupportedAudio) {
          unawaited(_fallbackToMediaKit());
        }
        return null;

      case 'onCompleted':
        _handlePlaybackCompleted();
        return null;

      case 'onError':
        final args = toMapSafe(call.arguments);
        final isNetwork = args['isNetwork'] == true;
        final errCode = toIntSafe(args['code'], 0);
        if (HybridEngine.lastDiag.isEmpty && errCode > 0) {
          HybridEngine.lastDiag = 'M3_$errCode';
        }
        // STAY IN NATIVE MEDIA3 (preserves 100% Hardware HDR10 / HDR10+ / Dolby Vision)!
        // If direct Buzzheavier stream fails even after Media3's built-in DoH + SNI-Split retry,
        // try HTTPS Worker /bz/ relay STILL inside Native Media3 before failing over to GoFile!
        if (isNetwork && _nativeChannel != null && !_lastOpenedUrl.contains('/bz/')) {
          final curUrl = _currentVariant?.directUrl ?? '';
          if (HybridEngine.isBuzzheavierUrl(curUrl)) {
            final bzId = HybridEngine.extractBuzzId(curUrl);
            if (bzId.isNotEmpty) {
              final relayUrl = '$WORKER_URL/bz/${Uri.encodeComponent(bzId)}';
              final relayHeaders = <String, String>{'User-Agent': HybridEngine._ua};
              final startMs = (_pendingSeek != null && !_seekApplied)
                  ? _pendingSeek!.inMilliseconds
                  : (_pos.inSeconds > 2 ? _pos.inMilliseconds : _lastGoodPosSec * 1000);
              _lastOpenedUrl = relayUrl;
              _lastOpenedHeaders = relayHeaders;
              if (mounted) {
                setState(() {
                  _buffering = true;
                  _routeBadge = '${_currentVariant?.qualityLabel ?? "HD"} • BUZZ RELAY';
                });
              }
              unawaited(_nativeChannel!.invokeMethod<void>('open', {
                'url': relayUrl,
                'cacheKey': curUrl,
                'headers': relayHeaders,
                'startMs': startMs,
                'rate': _isHold2x ? 2.0 : _rate,
                'volume': (_volume * 100.0 * _audioBoost).clamp(0.0, 200.0).round(),
                'fit': _fitKey,
                'subSize': _subFontSize,
                'subColor': _currentSubColorHex,
                'sniSplit': false,
              }).catchError((_) {}));
              _armStallWatchdog();
              return null;
            }
          }
        }
        if (isNetwork && widget.offlineFilePath == null && !_isFailingOver && !_noMoreMirrors) {
          unawaited(_triggerSilentFailover());
        } else if (!isNetwork) {
          // Only fall back to media_kit on true decoder/codec errors, NEVER on network errors
          unawaited(_fallbackToMediaKit());
        }
        return null;
    }
    return null;
  }

  void _handlePlaybackCompleted() {
    if (_openingMedia) return;
    final ep = _currentEpisode;
    if (ep != null && ep.isEpisode && _dur.inSeconds > 15) {
      EpisodeProgressStore.saveEpisode(
        itemId: toStrSafe(widget.item['id']),
        season: ep.season,
        episode: ep.episode,
        posSec: _dur.inSeconds,
        durSec: _dur.inSeconds,
        forceWatched: true,
      );
    }
    if (widget.offlineFilePath == null && !_nextEpDismissed && _epIdx + 1 < _episodes.length) {
      _openEpisode(_epIdx + 1, keepQualityLabel: _currentVariant?.qualityLabel);
    }
  }

  Future<void> _openOfflineInMedia3({Duration? resumeAt}) async {
    final path = widget.offlineFilePath;
    if (path == null || _nativeChannel == null) return;
    final int startMs = (resumeAt != null && resumeAt.inSeconds > 2) ? resumeAt.inMilliseconds : 0;
    _pendingSeek = startMs > 0 ? resumeAt : null;
    _seekApplied = _pendingSeek == null;
    _detectedHdrTag = '';
    _lastOpenedUrl = path;
    _lastOpenedHeaders = const <String, String>{};
    _dur = Duration.zero;
    _pos = _pendingSeek ?? Duration.zero;
    if (mounted) {
      setState(() {
        _routeBadge = 'OFFLINE VAULT';
        _buffering = true;
        _playing = true;
      });
    }
    try {
      await _nativeChannel!.invokeMethod<void>('open', {
        'url': path,
        'headers': const <String, String>{},
        'startMs': startMs,
        'rate': _isHold2x ? 2.0 : _rate,
        'volume': (_volume * 100.0 * _audioBoost).clamp(0.0, 200.0).round(),
        'fit': _fitKey,
        'subSize': _subFontSize,
        'subColor': _currentSubColorHex,
      });
    } catch (_) {
      await _fallbackToMediaKit();
    }
  }

  Future<void> _ensureMediaKitInitialized() async {
    if (_mediaKitReady && _player != null && _controller != null) return;
    // Windows: 4K remux/HEVC runs 50-100+ Mbps (~6-12 MB/s). A 24-32 MB buffer holds only ~3 sec => constant stutter.
    final int bufBytes = Platform.isWindows
        ? 160 * 1024 * 1024
        : (DeviceEnv.isTv ? 48 * 1024 * 1024 : 96 * 1024 * 1024);
    final player = Player(
      configuration: PlayerConfiguration(
        bufferSize: bufBytes,
      ),
    );
    final controller = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        enableHardwareAcceleration: true,
        hwdec: Platform.isAndroid ? 'mediacodec' : 'auto',
      ),
    );
    _player = player;
    _controller = controller;
    _mediaKitReady = true;
    if (mounted) setState(() {});

    await _applyHdrColorSettings();
    await _setMpvProp('start', 'none');
    await _setMpvProp('force-seekable', 'yes');
    await _setMpvProp('hr-seek', 'no');
    await _setMpvProp('volume-max', '200');
    await _setMpvProp('cache', 'yes');
    await _setMpvProp('cache-on-disk', 'no');
    await _setMpvProp('cache-pause', 'yes');
    await _setMpvProp('cache-pause-initial', 'no');
    // After a stall, rebuffer a healthy chunk before resuming (default is only 1s => repeated pause/play stutter on slow links)
    await _setMpvProp('cache-pause-wait', Platform.isWindows ? '6' : (DeviceEnv.isTv ? '8' : '10'));
    await _setMpvProp('cache-secs', Platform.isWindows ? '60' : (DeviceEnv.isTv ? '35' : '60'));
    await _setMpvProp('demuxer-max-bytes', Platform.isWindows ? '160MiB' : (DeviceEnv.isTv ? '64MiB' : '128MiB'));
    await _setMpvProp('demuxer-max-back-bytes', Platform.isWindows ? '32MiB' : (DeviceEnv.isTv ? '12MiB' : '32MiB'));
    await _setMpvProp('demuxer-readahead-secs', Platform.isWindows ? '60' : (DeviceEnv.isTv ? '75' : '180'));
    await _setMpvProp('demuxer-lavf-probesize', Platform.isWindows ? '1048576' : '2097152');
    await _setMpvProp('demuxer-lavf-analyzeduration', Platform.isWindows ? '0.8' : '1.2');
    if (DeviceEnv.isTv) {
      await _setMpvProp('framedrop', 'vo');
      await _setMpvProp('video-sync', 'audio');
    }
    if (Platform.isWindows) {
      await _setMpvProp('vd-lavc-threads', '4');
      await _setMpvProp('framedrop', 'vo');
      // Light GPU load for weak integrated graphics (office/government laptops) at 4K
      await _setMpvProp('video-sync', 'audio');
      await _setMpvProp('interpolation', 'no');
      await _setMpvProp('scale', 'bilinear');
      await _setMpvProp('cscale', 'bilinear');
      await _setMpvProp('dscale', 'bilinear');
      await _setMpvProp('deband', 'no');
      await _setMpvProp('dither-depth', 'no');
    }
    await _setMpvProp('network-timeout', '20');
    await _setMpvProp('stream-lavf-o', 'reconnect=1,reconnect_streamed=1,reconnect_delay_max=2');

    try {
      final np = player.platform as dynamic;
      await np.observeProperty('seeking', (String val) async {
        _isMpvSeeking = val.trim().toLowerCase() == 'yes' || val.trim() == 'true';
      });
      await np.observeProperty('video-params/gamma', (String val) async {
        final low = val.trim().toLowerCase();
        if (low.isEmpty || low == 'unknown') return;
        String nextTag = '';
        if (low.contains('dolby') || low == 'dovi') {
          nextTag = 'DV';
        } else if (low == 'pq' || low.contains('2084')) {
          nextTag = 'HDR10';
        } else if (low == 'hlg' || low.contains('std-b67')) {
          nextTag = 'HLG';
        }
        final changed = !_streamColorProbed || nextTag != _detectedHdrTag;
        _streamColorProbed = true;
        _detectedHdrTag = nextTag;
        if (changed) {
          await _applyHdrColorSettings();
          if (mounted) setState(() {});
        }
      });
      await np.observeProperty('video-params/primaries', (String val) async {
        final low = val.trim().toLowerCase();
        if (low.isEmpty || low == 'unknown') return;
        final isWide = low.contains('2020');
        if (isWide != _streamPrimariesWide || !_streamColorProbed) {
          _streamColorProbed = true;
          _streamPrimariesWide = isWide;
          if (isWide && _detectedHdrTag.isEmpty) _detectedHdrTag = 'HDR10';
          await _applyHdrColorSettings();
          if (mounted) setState(() {});
        }
      });
      await np.observeProperty('video-params/colormatrix', (String val) async {
        final low = val.trim().toLowerCase();
        if (low.contains('dolby')) {
          _streamColorProbed = true;
          if (_detectedHdrTag != 'DV') {
            _detectedHdrTag = 'DV';
            await _applyHdrColorSettings();
            if (mounted) setState(() {});
          }
        } else if (low.contains('2020')) {
          if (!_streamPrimariesWide) {
            _streamColorProbed = true;
            _streamPrimariesWide = true;
            if (_detectedHdrTag.isEmpty) _detectedHdrTag = 'HDR10';
            await _applyHdrColorSettings();
            if (mounted) setState(() {});
          }
        }
      });
    } catch (_) {}

    player.stream.position.listen((d) {
      if (_openingMedia || _useNativeMedia3) return;
      if ((d - _lastProgressPos).inMilliseconds.abs() > 350) {
        _lastProgressPos = d;
        _stallWatchdogTimer?.cancel();
      }
      final waitingForResume = _pendingSeek != null &&
          !_seekApplied &&
          (d.inSeconds - _pendingSeek!.inSeconds).abs() > 14;
      if (!waitingForResume && !_scrubbing && d.inSeconds > 0) {
        _lastGoodPosSec = d.inSeconds;
      }
      if (!_scrubbing && !waitingForResume && d.inSeconds != _pos.inSeconds) {
        _pos = d;
      }
      if (d.inMilliseconds > 0 && _newStreamDurationSeen && _dur.inSeconds > 0 && _pendingSeek != null && !_seekApplied && !_seekingNow) {
        unawaited(_tryExecutePendingSeek());
      }
    });
    player.stream.buffer.listen((b) {
      if (_openingMedia || _useNativeMedia3) return;
      if (b.inSeconds > _lastProgressBuf.inSeconds + 1) {
        _lastProgressBuf = b;
        if (_buffering) _armStallWatchdog();
      }
      if (b.inSeconds != _buf.inSeconds) _buf = b;
      // Once Windows/mpv is safely 20s+ buffered ahead, silently preload next episode's 4 MB head + 512 KB tail!
      if (!_buffering &&
          _playing &&
          (b.inSeconds - _pos.inSeconds) >= 20 &&
          widget.offlineFilePath == null &&
          _epIdx + 1 < _episodes.length &&
          _nextEpDiskPreloadedIdx != _epIdx + 1) {
        _nextEpDiskPreloadedIdx = _epIdx + 1;
        final nextEp = _episodes[_epIdx + 1];
        final curQ = _currentVariant?.qualityLabel;
        int nextVIdx = nextEp.defaultVariantIndex;
        if (curQ != null) {
          final qm = nextEp.variants.indexWhere((v) => v.qualityLabel == curQ);
          if (qm != -1) nextVIdx = qm;
        }
        if (nextEp.variants.isNotEmpty) {
          final nextVar = nextEp.variants[nextVIdx.clamp(0, nextEp.variants.length - 1).toInt()];
          if (nextVar.directUrl.isNotEmpty) {
            unawaited(() async {
              final t = await ResolvePreloadCache.instance.warmOrPickTarget(
                nextVar.directUrl,
                _activeToken,
                widget.relays,
              );
              if (t.url.isNotEmpty && mounted && !_buffering) {
                await NativeMediaPreloader.preloadStream(
                  url: t.url,
                  headers: t.headers,
                  cacheKey: nextVar.directUrl,
                  fileSize: nextVar.sizeBytes,
                  headBytes: 4 * 1024 * 1024,
                  sniSplit: t.sniSplit,
                );
              }
            }());
          }
        }
      }
    });
    player.stream.duration.listen((d) {
      if (_openingMedia || _useNativeMedia3) return;
      if (d.inSeconds > 0) {
        _newStreamDurationSeen = true;
      }
      _dur = d;
      if (d.inSeconds > 0 && _pendingSeek != null && !_seekApplied && !_seekingNow) {
        unawaited(_tryExecutePendingSeek());
      }
    });
    player.stream.playing.listen((v) {
      if (_openingMedia || _useNativeMedia3) return;
      if (mounted && v != _playing) {
        setState(() => _playing = v);
      }
      if (v) {
        _scheduleAutoHide();
        if (_buffering) _armStallWatchdog();
        if (_newStreamDurationSeen && _dur.inSeconds > 0 && _pendingSeek != null && !_seekApplied && !_seekingNow) {
          unawaited(_tryExecutePendingSeek());
        }
      } else {
        _stallWatchdogTimer?.cancel();
        _persistProgressNow();
      }
    });
    player.stream.buffering.listen((v) {
      if (_openingMedia || _useNativeMedia3) return;
      if (mounted && v != _buffering) setState(() => _buffering = v);
      if (v) {
        _armStallWatchdog();
      } else {
        _stallWatchdogTimer?.cancel();
        if (_newStreamDurationSeen && _dur.inSeconds > 0 && _pendingSeek != null && !_seekApplied && !_seekingNow) {
          unawaited(_tryExecutePendingSeek());
        }
      }
    });
    player.stream.error.listen((err) {
      if (!mounted || _openingMedia || _useNativeMedia3 || widget.offlineFilePath != null || _isFailingOver || _noMoreMirrors) return;
      final low = err.toLowerCase();
      final isStreamFatal = low.contains('http') ||
          low.contains('403') ||
          low.contains('404') ||
          low.contains('429') ||
          low.contains('500') ||
          low.contains('502') ||
          low.contains('503') ||
          low.contains('failed to open') ||
          low.contains('connection') ||
          low.contains('network') ||
          low.contains('timeout') ||
          low.contains('demux') ||
          low.contains('eof') ||
          low.contains('io') ||
          (!_playing && _buffering);
      if (isStreamFatal) {
        final curUrl = _currentVariant?.directUrl ?? '';
        if (_lastOpenedUrl.startsWith('http://127.0.0.1:') && HybridEngine.isBuzzheavierUrl(curUrl)) {
          final bzId = HybridEngine.extractBuzzId(curUrl);
          if (bzId.isNotEmpty) {
            final relayUrl = '$WORKER_URL/bz/${Uri.encodeComponent(bzId)}';
            final relayHeaders = {'User-Agent': Platform.isWindows ? HybridEngine._desktopUa : HybridEngine._ua};
            final resumeSec = (_pendingSeek != null && !_seekApplied)
                ? _pendingSeek!.inSeconds
                : (_pos.inSeconds > 2 ? _pos.inSeconds : _lastGoodPosSec);
            _lastOpenedUrl = relayUrl;
            _lastOpenedHeaders = relayHeaders;
            if (mounted) {
              setState(() => _routeBadge = '${_currentVariant?.qualityLabel ?? "HD"} • BUZZ RELAY');
            }
            unawaited(_openDirectUrlInMediaKit(
              relayUrl,
              relayHeaders,
              resumeAt: resumeSec > 2 ? Duration(seconds: resumeSec) : null,
            ));
            return;
          }
        }
        if (HybridEngine.lastDiag.isEmpty) {
          HybridEngine.lastDiag = _lastOpenedUrl.contains('/bz/') ? 'MPV_RLY' : 'MPV_ERR';
        }
        _triggerSilentFailover();
      }
    });
    player.stream.completed.listen((done) {
      if (done && !_openingMedia && !_useNativeMedia3) {
        _handlePlaybackCompleted();
      }
    });
  }

  Future<void> _openOfflineInMediaKit({Duration? resumeAt}) async {
    final player = _player;
    final path = widget.offlineFilePath;
    if (player == null || path == null) return;
    if (mounted) setState(() { _routeBadge = 'OFFLINE VAULT'; _playing = true; });
    _openingMedia = true;
    _newStreamDurationSeen = false;
    _isMpvSeeking = false;
    _detectedHdrTag = '';
    _streamColorProbed = false;
    _streamPrimariesWide = false;
    final int myGen = ++_openGen;
    _seekAttempts = 0;
    _seekingNow = false;
    _resumeGuardUntil = null;
    if (resumeAt != null && resumeAt.inSeconds > 2) {
      _pendingSeek = resumeAt;
      _seekApplied = false;
      _lastGoodPosSec = resumeAt.inSeconds;
      await player.setVolume(0);
      _pos = resumeAt;
    } else {
      _clearResumeGuard();
    }
    await player.open(Media(path));
    if (!mounted || myGen != _openGen) return;
    _openingMedia = false;
    if (player.state.duration.inSeconds > 0) {
      _dur = player.state.duration;
      _newStreamDurationSeen = true;
    }
    await _applyHdrColorSettings();
    unawaited(_probeStreamColorMeta(myGen));
    if (_pendingSeek != null && !_seekApplied && !_seekingNow) {
      unawaited(_tryExecutePendingSeek());
    }
  }

  Future<void> _openDirectUrlInMediaKit(
    String url,
    Map<String, String> headers, {
    Duration? resumeAt,
  }) async {
    final player = _player;
    if (player == null || url.isEmpty) return;
    _openingMedia = true;
    _newStreamDurationSeen = false;
    _isMpvSeeking = false;
    _detectedHdrTag = '';
    _streamColorProbed = false;
    _streamPrimariesWide = false;
    final int myGen = ++_openGen;
    _seekAttempts = 0;
    _seekingNow = false;
    _resumeGuardUntil = null;
    _pendingSeek = (resumeAt != null && resumeAt.inSeconds > 2) ? resumeAt : null;
    _seekApplied = _pendingSeek == null;
    if (_pendingSeek != null) {
      _lastGoodPosSec = _pendingSeek!.inSeconds;
      await player.setVolume(0);
      _pos = _pendingSeek!;
    }
    await player.open(Media(url, httpHeaders: headers));
    if (!mounted || myGen != _openGen) return;
    _openingMedia = false;
    if (player.state.duration.inSeconds > 0) {
      _dur = player.state.duration;
      _newStreamDurationSeen = true;
    }
    await _applyHdrColorSettings();
    unawaited(_probeStreamColorMeta(myGen));
    if (_pendingSeek == null || _seekApplied) {
      _applyBoostedVolume();
    }
    await player.setRate(_isHold2x ? 2.0 : _rate);
    _armStallWatchdog();
    if (_pendingSeek != null && !_seekApplied && !_seekingNow) {
      unawaited(_tryExecutePendingSeek());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _persistProgressNow();
    } else if (state == AppLifecycleState.resumed && Platform.isAndroid && !DeviceEnv.isTv) {
      unawaited(FlutterDisplayMode.setHighRefreshRate().catchError((_) {}));
    }
  }

  void _scheduleAutoHide() {
    _hideTimer?.cancel();
    if (!_playing || !_showControls || _locked || TvRemoteController.sheetOpen) return;
    _hideTimer = Timer(Duration(seconds: DeviceEnv.isTv ? 5 : 3), () {
      if (mounted && _playing && _showControls && !TvRemoteController.sheetOpen) {
        setState(() => _showControls = false);
        if (DeviceEnv.isTv) _playerRootFocus.requestFocus();
      }
    });
  }

  void _openControlsAndFocus() {
    _hideTimer?.cancel();
    setState(() => _showControls = true);
    _scheduleAutoHide();
    if (DeviceEnv.isTv) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _showControls && !TvRemoteController.sheetOpen) {
          if (_playPauseFocus.canRequestFocus) {
            _playPauseFocus.requestFocus();
          }
        }
      });
    }
  }

  void _toggleControls() {
    _hideTimer?.cancel();
    if (!_showControls) {
      _openControlsAndFocus();
    } else {
      _hideControlsImmediately();
    }
  }

  void _hideControlsImmediately() {
    _hideTimer?.cancel();
    if (_showControls) {
      setState(() => _showControls = false);
      if (DeviceEnv.isTv) _playerRootFocus.requestFocus();
    }
  }

  Future<void> _presentPlayerSheet(WidgetBuilder builder) async {
    _hideTimer?.cancel();
    TvRemoteController.enterModal();
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: Colors.transparent,
        barrierColor: Colors.black54,
        builder: builder,
      );
    } finally {
      TvRemoteController.exitModal();
      if (mounted && _showControls) {
        _scheduleAutoHide();
        if (DeviceEnv.isTv) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _showControls && _playPauseFocus.canRequestFocus) {
              _playPauseFocus.requestFocus();
            }
          });
        }
      }
    }
  }

  void _flashHud({bool brightness = false, bool volume = false}) {
    _hudTimer?.cancel();
    setState(() {
      _showBrightnessHud = brightness;
      _showVolumeHud = volume;
    });
    _hudTimer = Timer(const Duration(milliseconds: 950), () {
      if (mounted) {
        setState(() {
          _showBrightnessHud = false;
          _showVolumeHud = false;
        });
      }
    });
  }

  void _handleVerticalDrag(DragUpdateDetails d) {
    if (_locked) return;
    final size = MediaQuery.of(context).size;
    final isLeft = d.globalPosition.dx < size.width / 2;
    final delta = -d.delta.dy / (size.height * 0.65);
    if (isLeft) {
      setState(() {
        _brightness = (_brightness + delta).clamp(0.15, 1.0).toDouble();
      });
      _flashHud(brightness: true);
    } else {
      setState(() {
        _volume = (_volume + delta).clamp(0.0, 1.0).toDouble();
      });
      _applyBoostedVolume();
      _flashHud(volume: true);
    }
  }

  void _handleHorizontalDragStart(DragStartDetails d) {
    if (_locked || _dur.inSeconds <= 0) return;
    _stallWatchdogTimer?.cancel();
    _clearResumeGuard();
    setState(() {
      _scrubbing = true;
      _scrubStartPos = _pos;
      _scrubTargetPos = _pos;
    });
  }

  void _handleHorizontalDragUpdate(DragUpdateDetails d) {
    if (_locked || !_scrubbing) return;
    final w = MediaQuery.of(context).size.width;
    final deltaSec = ((d.delta.dx / max(1.0, w)) * 180.0).round();
    final nextSec = (_scrubTargetPos.inSeconds + deltaSec).clamp(0, _dur.inSeconds).toInt();
    setState(() => _scrubTargetPos = Duration(seconds: nextSec));
  }

  void _handleHorizontalDragEnd(DragEndDetails _) {
    if (_locked || !_scrubbing) return;
    final target = _scrubTargetPos;
    setState(() => _scrubbing = false);
    _seekTo(target);
    _persistProgressNow(overridePos: target);
    HapticFeedback.selectionClick();
  }

  void _triggerDoubleTapSeek(bool isLeft) {
    _stallWatchdogTimer?.cancel();
    _clearResumeGuard();
    final delta = isLeft ? -10 : 10;
    final maxSec = max(1, _dur.inSeconds);
    final targetSec = (_pos.inSeconds + delta).clamp(0, maxSec).toInt();
    final targetDur = Duration(seconds: targetSec);
    _seekTo(targetDur);
    _persistProgressNow(overridePos: targetDur);
    HapticFeedback.lightImpact();
    _dtTimer?.cancel();
    setState(() {
      _doubleTapLeft = isLeft;
      _doubleTapFeedback = isLeft ? '« 10s' : '10s »';
    });
    _dtTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _doubleTapFeedback = '');
    });
  }

  Future<void> _tryExecutePendingSeek() async {
    final player = _player;
    final controller = _controller;
    final target = _pendingSeek;
    if (_useNativeMedia3 ||
        player == null ||
        controller == null ||
        target == null ||
        _seekApplied ||
        _seekingNow ||
        _scrubbing ||
        _openingMedia) {
      return;
    }

    _seekingNow = true;
    final int myGen = _openGen;
    _resumeGuardUntil ??= DateTime.now().add(const Duration(seconds: 30));

    try {
      int loadWait = 0;
      while (mounted &&
          myGen == _openGen &&
          _pendingSeek != null &&
          !_seekApplied &&
          !_scrubbing &&
          loadWait < 150) {
        final liveDur = player.state.duration;
        if (!_openingMedia && liveDur.inSeconds > 0) {
          _dur = liveDur;
          _newStreamDurationSeen = true;
        }
        final livePosMs = player.state.position.inMilliseconds;
        if (_newStreamDurationSeen && _dur.inSeconds > 0) {
          if (!_isMpvSeeking && (livePosMs > 120 || (!_buffering && loadWait >= 6) || loadWait >= 25)) {
            break;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        loadWait++;
      }

      if (!mounted || myGen != _openGen || _pendingSeek == null || _seekApplied || _scrubbing || _dur.inSeconds <= 0) {
        return;
      }

      final safeSec = target.inSeconds.clamp(0, max(0, _dur.inSeconds - 2)).toInt();
      if (safeSec <= 2) {
        _clearResumeGuard();
        return;
      }
      final safeDur = Duration(seconds: safeSec);

      if (!_hasCompletedFirstFrameOnce) {
        try {
          await controller.waitUntilFirstFrameRendered
              .timeout(const Duration(milliseconds: 1500));
        } catch (_) {}
        _hasCompletedFirstFrameOnce = true;
      }

      if (!mounted || myGen != _openGen || _pendingSeek == null || _seekApplied || _scrubbing) return;

      while (mounted &&
          myGen == _openGen &&
          _pendingSeek != null &&
          !_seekApplied &&
          !_scrubbing &&
          _seekAttempts < 5 &&
          (_resumeGuardUntil == null || DateTime.now().isBefore(_resumeGuardUntil!))) {
        int inFlightWait = 0;
        while (mounted && myGen == _openGen && _isMpvSeeking && inFlightWait < 40) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          inFlightWait++;
        }
        if (!mounted || myGen != _openGen || _pendingSeek == null || _seekApplied || _scrubbing) return;

        final curSec = player.state.position.inSeconds;
        if ((curSec - safeSec).abs() <= 14) {
          await Future<void>.delayed(const Duration(milliseconds: 450));
          if (!mounted || myGen != _openGen || _pendingSeek == null || _seekApplied || _scrubbing) return;
          final verifySec = player.state.position.inSeconds;
          if ((verifySec - safeSec).abs() <= 16) {
            _lastGoodPosSec = verifySec;
            _pos = player.state.position;
            _clearResumeGuard();
            unawaited(() async {
              await Future<void>.delayed(const Duration(milliseconds: 1500));
              if (!mounted || myGen != _openGen || _scrubbing || _openingMedia) return;
              final lateSec = player.state.position.inSeconds;
              if (safeSec > 20 && lateSec < 5) {
                await player.seek(safeDur);
                _lastGoodPosSec = safeSec;
                _pos = safeDur;
              }
            }());
            return;
          }
        }

        _seekAttempts++;
        _stallWatchdogTimer?.cancel();
        _pos = safeDur;

        if (_seekAttempts >= 2) {
          try {
            final np = player.platform as dynamic;
            await np.command(<String>['seek', '$safeSec', 'absolute', 'keyframes']);
          } catch (_) {
            await player.seek(safeDur);
          }
        } else {
          await player.seek(safeDur);
        }

        int settleWait = 0;
        while (mounted && myGen == _openGen && _pendingSeek != null && !_scrubbing && settleWait < 30) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          settleWait++;
          final liveSec = player.state.position.inSeconds;
          if ((liveSec - safeSec).abs() <= 14 && !_isMpvSeeking) {
            break;
          }
          if (settleWait >= 8 && !_isMpvSeeking && !_buffering && (liveSec - safeSec).abs() > 16) {
            break;
          }
        }
      }

      if (myGen == _openGen) {
        _clearResumeGuard();
        final finalPos = player.state.position;
        if (finalPos.inSeconds > 0) _lastGoodPosSec = finalPos.inSeconds;
        _pos = finalPos;
      }
    } finally {
      _seekingNow = false;
      if (myGen == _openGen && _seekApplied) {
        _applyBoostedVolume();
      }
    }
  }

  Future<void> _openEpisode(
    int epIndex, {
    int? variantIdx,
    String? keepQualityLabel,
    Duration? resumeAt,
    bool tryResumeSaved = false,
    bool forceFreshRoute = false,
  }) async {
    _stallWatchdogTimer?.cancel();
    final ep = _episodes[epIndex];
    int chosenVar = variantIdx ?? ep.defaultVariantIndex;
    if (keepQualityLabel != null) {
      final match = ep.variants.indexWhere((v) => v.qualityLabel == keepQualityLabel);
      if (match != -1) chosenVar = match;
    }
    final maxVar = max(0, ep.variants.length - 1);
    chosenVar = chosenVar.clamp(0, maxVar).toInt();

    Duration? targetResume = resumeAt;
    if (targetResume == null && tryResumeSaved) {
      final itemId = toStrSafe(widget.item['id']);
      if (ep.isEpisode) {
        final epMap = await EpisodeProgressStore.loadAll();
        final epEntry = epMap[EpisodeProgressStore.epKey(itemId, ep.season, ep.episode)];
        if (epEntry != null && epEntry['watched'] != true) {
          final epPos = toIntSafe(epEntry['pos'], 0);
          if (epPos > 3) targetResume = Duration(seconds: epPos);
        }
      }
      if (targetResume == null) {
        final found = await ContinueWatchingStore.findById(itemId);
        if (found != null) {
          final savedEp = toIntSafe(found['episode'], 0);
          final savedPos = toIntSafe(found['pos'], 0);
          if (savedPos > 3 && (savedEp == 0 || savedEp == ep.episode)) {
            targetResume = Duration(seconds: savedPos);
          }
        }
      }
    }

    _openingMedia = true;
    _newStreamDurationSeen = false;
    _isMpvSeeking = false;
    final int myGen = ++_openGen;
    _seekAttempts = 0;
    _seekingNow = false;
    _resumeGuardUntil = null;
    _pendingSeek = (targetResume != null && targetResume.inSeconds > 2) ? targetResume : null;
    _seekApplied = _pendingSeek == null;
    if (_pendingSeek != null) {
      _lastGoodPosSec = _pendingSeek!.inSeconds;
    } else {
      _lastGoodPosSec = 0;
    }

    _detectedHdrTag = '';
    _streamColorProbed = false;
    _streamPrimariesWide = false;
    _dur = Duration.zero;
    _pos = _pendingSeek ?? Duration.zero;
    _buf = _pendingSeek ?? Duration.zero;
    _nextEpDiskPreloadedIdx = -1;
    unawaited(NativeMediaPreloader.cancelPreload());
    _lastProgressBuf = Duration.zero;
    if (!forceFreshRoute) {
      HybridEngine.lastDiag = '';
      _tried1080Stepdown = false;
    }
    if (mounted) {
      setState(() {
        _epIdx = epIndex;
        _varIdx = chosenVar;
        _nextEpDismissed = false;
        _routeBadge = 'CONNECTING...';
        _buffering = true;
        _playing = true;
      });
    }

    try {
      if (_useNativeMedia3) {
        await _nativeChannel?.invokeMethod<void>('stop');
      } else {
        await _player?.stop();
      }
    } catch (_) {}

    if (!mounted || myGen != _openGen) return;

    final variant = ep.variants[chosenVar];
    final target = await ResolvePreloadCache.instance.warmOrPickTarget(
      variant.directUrl,
      _activeToken,
      widget.relays,
      forceFresh: forceFreshRoute,
    );
    if (!mounted || myGen != _openGen) return;

    if (target.url.isEmpty) {
      _openingMedia = false;
      _triggerSilentFailover();
      return;
    }

    _lastOpenedUrl = target.url;
    _lastOpenedHeaders = target.headers;
    if (mounted) setState(() => _routeBadge = '${variant.qualityLabel} • ${target.modeLabel}');

    // Zero-contention background prefetch: skip on Android TV so TV RAM & bandwidth stay 100% on active stream
    if (!DeviceEnv.isTv) unawaited(() async {
      await Future<void>.delayed(const Duration(seconds: 10));
      if (!mounted || myGen != _openGen || !_playing || _buffering) return;
      for (int vIdx = 0; vIdx < ep.variants.length; vIdx++) {
        if (!mounted || myGen != _openGen || _buffering) return;
        if (vIdx == chosenVar) continue;
        final altUrl = ep.variants[vIdx].directUrl;
        if (altUrl.isNotEmpty) {
          await ResolvePreloadCache.instance.warmOrPickTarget(altUrl, _activeToken, widget.relays);
        }
      }
      if (!mounted || myGen != _openGen || _buffering) return;
      if (epIndex + 1 < _episodes.length) {
        await ResolvePreloadCache.instance.prefetchVariantsForEpisode(
          _episodes[epIndex + 1],
          _activeToken,
          widget.relays,
          maxVariants: 2,
        );
      }
    }());

    postViewerActivity(
      deviceId: widget.deviceId,
      userName: widget.userName,
      deviceModel: widget.phoneModel,
      event: 'play',
      title: ep.isEpisode
          ? '${toStrSafe(widget.item['title'])} S${ep.season}E${ep.episode}'
          : toStrSafe(widget.item['title']),
      quality: variant.qualityLabel,
    );

    if (_useNativeMedia3 && _nativeChannel != null) {
      _openingMedia = false;
      try {
        await _nativeChannel!.invokeMethod<void>('open', {
          'url': target.url,
          'cacheKey': variant.directUrl,
          'headers': target.headers,
          'startMs': _pendingSeek?.inMilliseconds ?? 0,
          'rate': _isHold2x ? 2.0 : _rate,
          'volume': (_volume * 100.0 * _audioBoost).clamp(0.0, 200.0).round(),
          'fit': _fitKey,
          'subSize': _subFontSize,
          'subColor': _currentSubColorHex,
          'sniSplit': target.sniSplit,
        });
        _armStallWatchdog();
      } catch (_) {
        await _fallbackToMediaKit();
      }
      return;
    }

    // media_kit fallback path
    await _ensureMediaKitInitialized();
    final player = _player;
    if (player == null || !mounted || myGen != _openGen) return;

    if (_pendingSeek != null && _pendingSeek!.inSeconds > 2) {
      await player.setVolume(0);
    }

    await player.open(
      Media(
        target.url,
        httpHeaders: target.headers,
      ),
    );
    if (!mounted || myGen != _openGen) return;

    _openingMedia = false;
    final postDur = player.state.duration;
    if (postDur.inSeconds > 0) {
      _dur = postDur;
      _newStreamDurationSeen = true;
    }

    await _applyHdrColorSettings();
    unawaited(_probeStreamColorMeta(myGen));
    if (_pendingSeek == null || _seekApplied) {
      _applyBoostedVolume();
    }
    await player.setRate(_isHold2x ? 2.0 : _rate);
    _armStallWatchdog();
    if (_pendingSeek != null && !_seekApplied && !_seekingNow) {
      unawaited(_tryExecutePendingSeek());
    }
  }

  void _persistProgressNow({Duration? overridePos, int? overrideVarIdx}) {
    final bool pendingActive = _pendingSeek != null && !_seekApplied;
    int savePosSec = overridePos?.inSeconds ?? 0;
    if (savePosSec <= 0) {
      if (pendingActive) {
        savePosSec = _pendingSeek!.inSeconds;
      } else if (!_useNativeMedia3 && !_openingMedia && (_player?.state.position.inSeconds ?? 0) > 2) {
        savePosSec = _player!.state.position.inSeconds;
      } else if (_pos.inSeconds > 2) {
        savePosSec = _pos.inSeconds;
      } else {
        savePosSec = _lastGoodPosSec;
      }
    }
    int saveDurSec = max(_player?.state.duration.inSeconds ?? 0, _dur.inSeconds);
    if (saveDurSec < 20) {
      final prev = ContinueWatchingStore.findByIdSync(toStrSafe(widget.item['id']));
      if (prev != null) {
        saveDurSec = toIntSafe(prev['dur'], 0);
      }
    }
    if (saveDurSec < 20 || savePosSec < 3) return;
    final ep = _currentEpisode;
    final useVarIdx = overrideVarIdx ?? _varIdx;
    final QualityVariant? v = (ep != null && ep.variants.isNotEmpty)
        ? ep.variants[useVarIdx.clamp(0, ep.variants.length - 1).toInt()]
        : _currentVariant;
    final sub = (ep != null && ep.isEpisode)
        ? '${toStrSafe(widget.item['title'])} • S${ep.season} E${ep.episode}'
        : toStrSafe(widget.item['title']);
    final backdrop = toStrSafe(widget.item['backdrop']).isNotEmpty
        ? toStrSafe(widget.item['backdrop'])
        : toStrSafe(widget.item['poster']);
    ContinueWatchingStore.saveEntry(
      itemId: toStrSafe(widget.item['id']),
      title: toStrSafe(widget.item['title']),
      subtitle: sub,
      backdrop: backdrop,
      posSec: savePosSec,
      durSec: saveDurSec,
      epIdx: _epIdx,
      season: ep?.season ?? 0,
      episode: ep?.episode ?? 0,
      varIdx: useVarIdx,
      quality: v?.qualityLabel ?? '',
      serverSeasonIdx: widget.serverSeasonIndex,
    );
    if (ep != null && ep.isEpisode) {
      EpisodeProgressStore.saveEpisode(
        itemId: toStrSafe(widget.item['id']),
        season: ep.season,
        episode: ep.episode,
        posSec: savePosSec,
        durSec: saveDurSec,
      );
    }
  }

  Widget _trackRow({
    required String label,
    required bool selected,
    required VoidCallback onTap,
    bool autofocus = false,
  }) {
    return LiquidTap(
      autofocus: autofocus,
      onTap: () {
        if (!DeviceEnv.isDesktop) HapticFeedback.selectionClick();
        onTap();
      },
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        margin: const EdgeInsets.only(bottom: 4),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(11),
          color: selected ? const Color(0x33E50914) : Colors.transparent,
        ),
        child: Row(
          children: [
            Icon(
              selected ? Icons.check_circle_rounded : Icons.circle_outlined,
              size: 18,
              color: selected ? const Color(0xFFE50914) : Colors.white38,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
                  color: selected ? Colors.white : Colors.white70,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showAudioSubtitlesSheet() {
    if (_useNativeMedia3) {
      unawaited(_presentPlayerSheet(
        (ctx) => StatefulBuilder(
          builder: (_, setSheet) => RepaintBoundary(
            child: FastLiquidGlass(
              borderRadius: 24,
              tintColor: const Color(0xFF0C101B),
              tintAlpha: 0.92,
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Audio', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
                        const SizedBox(height: 8),
                        Expanded(
                          child: ListView.builder(
                            physics: const BouncingScrollPhysics(),
                            itemExtent: 48,
                            itemCount: _nativeAudioTracks.length,
                            itemBuilder: (_, idx) {
                              final a = _nativeAudioTracks[idx];
                              final id = a['id'] ?? '';
                              final label = (a['title'] ?? '').isNotEmpty ? a['title']! : id;
                              return _trackRow(
                                label: label,
                                selected: _nativeAudioId == id,
                                autofocus: DeviceEnv.isTv && (_nativeAudioId == id || (idx == 0 && _nativeAudioId.isEmpty)),
                                onTap: () {
                                  _nativeAudioId = id;
                                  setSheet(() {});
                                  _nativeChannel?.invokeMethod<void>('setAudioTrack', {'id': id}).catchError((_) {});
                                  Navigator.pop(ctx);
                                },
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                  Container(width: 1, color: Colors.white12, margin: const EdgeInsets.symmetric(horizontal: 12)),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Subtitles', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
                        const SizedBox(height: 8),
                        Expanded(
                          child: ListView.builder(
                            physics: const BouncingScrollPhysics(),
                            itemExtent: 48,
                            itemCount: _nativeSubTracks.length,
                            itemBuilder: (_, idx) {
                              final s = _nativeSubTracks[idx];
                              final id = s['id'] ?? 'no';
                              final label = id == 'no' ? 'Off' : ((s['title'] ?? '').isNotEmpty ? s['title']! : id);
                              return _trackRow(
                                label: label,
                                selected: _nativeSubId == id,
                                onTap: () {
                                  _nativeSubId = id;
                                  setSheet(() {});
                                  _nativeChannel?.invokeMethod<void>('setSubtitleTrack', {'id': id}).catchError((_) {});
                                  Navigator.pop(ctx);
                                },
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ));
      return;
    }

    final player = _player;
    if (player == null) return;
    final audios = player.state.tracks.audio;
    final subs = player.state.tracks.subtitle;
    unawaited(_presentPlayerSheet(
      (ctx) => RepaintBoundary(
        child: FastLiquidGlass(
          borderRadius: 24,
          tintColor: const Color(0xFF0C101B),
          tintAlpha: 0.92,
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Audio', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
                    const SizedBox(height: 8),
                    Expanded(
                      child: ListView.builder(
                        physics: const BouncingScrollPhysics(),
                        itemExtent: 48,
                        itemCount: audios.length,
                        itemBuilder: (_, idx) {
                          final a = audios[idx];
                          final label = a.title ?? a.language ?? a.id;
                          return _trackRow(
                            label: label,
                            selected: player.state.track.audio.id == a.id,
                            autofocus: DeviceEnv.isTv && (player.state.track.audio.id == a.id || idx == 0),
                            onTap: () {
                              player.setAudioTrack(a);
                              Navigator.pop(ctx);
                            },
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
              Container(width: 1, color: Colors.white12, margin: const EdgeInsets.symmetric(horizontal: 12)),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Subtitles', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
                    const SizedBox(height: 8),
                    Expanded(
                      child: ListView.builder(
                        physics: const BouncingScrollPhysics(),
                        itemExtent: 48,
                        itemCount: subs.length,
                        itemBuilder: (_, idx) {
                          final s = subs[idx];
                          final label = s.id == 'no' ? 'Off' : (s.title ?? s.language ?? s.id);
                          return _trackRow(
                            label: label,
                            selected: player.state.track.subtitle.id == s.id,
                            onTap: () {
                              player.setSubtitleTrack(s);
                              Navigator.pop(ctx);
                            },
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ));
  }

  void _showQualitySheet() {
    final ep = _currentEpisode;
    if (ep == null || ep.variants.isEmpty) return;
    unawaited(_presentPlayerSheet(
      (ctx) => RepaintBoundary(
        child: FastLiquidGlass(
          borderRadius: 24,
          tintColor: const Color(0xFF0C101B),
          tintAlpha: 0.92,
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Video Quality', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900)),
                const SizedBox(height: 10),
                ...List.generate(ep.variants.length, (i) {
                  final v = ep.variants[i];
                  final active = i == _varIdx;
                  return LiquidTap(
                    autofocus: DeviceEnv.isTv && active,
                    onTap: () {
                      HapticFeedback.selectionClick();
                      Navigator.pop(ctx);
                      if (i != _varIdx) {
                        int liveSec = 0;
                        if (_pendingSeek != null && !_seekApplied) {
                          liveSec = _pendingSeek!.inSeconds;
                        } else if (!_useNativeMedia3 && !_openingMedia && (_player?.state.position.inSeconds ?? 0) > 2) {
                          liveSec = _player!.state.position.inSeconds;
                        } else if (_pos.inSeconds > 2) {
                          liveSec = _pos.inSeconds;
                        } else {
                          liveSec = _lastGoodPosSec;
                        }
                        final livePos = liveSec > 2 ? Duration(seconds: liveSec) : null;
                        if (livePos != null) {
                          _pos = livePos;
                          _lastGoodPosSec = liveSec;
                          _persistProgressNow(overridePos: livePos, overrideVarIdx: i);
                        }
                        _openEpisode(_epIdx, variantIdx: i, resumeAt: livePos);
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                      margin: const EdgeInsets.only(bottom: 6),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(13),
                        color: active ? const Color(0x33E50914) : Colors.white.withAlpha(10),
                        border: Border.all(
                          color: active ? const Color(0x99E50914) : Colors.white.withAlpha(18),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            active ? Icons.check_circle_rounded : Icons.high_quality_rounded,
                            color: active ? const Color(0xFFE50914) : Colors.white60,
                            size: 20,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${v.qualityLabel}  (${fmtBytes(v.sizeBytes)})',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: active ? FontWeight.w900 : FontWeight.w600,
                                  ),
                                ),
                                if (v.extraTags.isNotEmpty)
                                  Text(v.extraTags, style: const TextStyle(color: Colors.white54, fontSize: 11)),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                }),
              ],
            ),
          ),
        ),
      ),
    ));
  }

  void _showSpeedSheet() {
    const speeds = [0.75, 1.0, 1.25, 1.5, 2.0];
    unawaited(_presentPlayerSheet(
      (ctx) => RepaintBoundary(
        child: FastLiquidGlass(
          borderRadius: 24,
          tintColor: const Color(0xFF0C101B),
          tintAlpha: 0.92,
          padding: const EdgeInsets.all(20),
          child: Wrap(
            spacing: 10,
            children: speeds.map((s) {
              final active = (_rate - s).abs() < 0.01;
              return ChoiceChip(
                label: Text('${s}x'),
                selected: active,
                selectedColor: const Color(0xFFE50914),
                onSelected: (_) {
                  HapticFeedback.selectionClick();
                  setState(() => _rate = s);
                  _setPlaybackRate(s);
                  Navigator.pop(ctx);
                },
              );
            }).toList(),
          ),
        ),
      ),
    ));
  }

  void _showStyleAndSyncSheet() {
    final sizeOpts = <MapEntry<String, double>>[
      const MapEntry<String, double>('Small', 20.0),
      const MapEntry<String, double>('Medium', 26.0),
      const MapEntry<String, double>('Large', 34.0),
    ];
    final colorOpts = <MapEntry<String, int>>[
      const MapEntry<String, int>('White', 0),
      const MapEntry<String, int>('Yellow', 1),
      const MapEntry<String, int>('Cyan', 2),
    ];
    unawaited(_presentPlayerSheet(
      (ctx) => StatefulBuilder(
        builder: (_, setSheet) => RepaintBoundary(
          child: FastLiquidGlass(
            borderRadius: 24,
            tintColor: const Color(0xFF0C101B),
            tintAlpha: 0.92,
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 22),
            child: SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Subtitle Style & Audio Sync',
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900)),
                  const SizedBox(height: 14),
                  const Text('Subtitle Size', style: TextStyle(fontSize: 12, color: Colors.white70, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    children: sizeOpts.map((entry) {
                      final active = (_subFontSize - entry.value).abs() < 1.0;
                      return ChoiceChip(
                        label: Text(entry.key),
                        selected: active,
                        selectedColor: const Color(0xFFE50914),
                        onSelected: (_) {
                          setState(() => _subFontSize = entry.value);
                          setSheet(() {});
                          _saveSubPrefs();
                        },
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 12),
                  const Text('Subtitle Color', style: TextStyle(fontSize: 12, color: Colors.white70, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    children: colorOpts.map((entry) {
                      final active = _subColorIdx == entry.value;
                      return ChoiceChip(
                        label: Text(entry.key),
                        selected: active,
                        selectedColor: const Color(0xFFE50914),
                        onSelected: (_) {
                          setState(() => _subColorIdx = entry.value);
                          setSheet(() {});
                          _saveSubPrefs();
                        },
                      );
                    }).toList(),
                  ),
                  if (!_useNativeMedia3) ...[
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Audio Delay: ${_audioDelay >= 0 ? "+" : ""}${_audioDelay.toStringAsFixed(1)}s',
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
                        ),
                        Row(
                          children: [
                            OutlinedButton(
                              onPressed: () {
                                _setAudioDelay(_audioDelay - 0.1);
                                setSheet(() {});
                              },
                              child: const Text('-0.1s'),
                            ),
                            const SizedBox(width: 6),
                            OutlinedButton(
                              onPressed: () {
                                _setAudioDelay(0.0);
                                setSheet(() {});
                              },
                              child: const Text('Reset'),
                            ),
                            const SizedBox(width: 6),
                            OutlinedButton(
                              onPressed: () {
                                _setAudioDelay(_audioDelay + 0.1);
                                setSheet(() {});
                              },
                              child: const Text('+0.1s'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    ));
  }

  void _showEpisodesDrawer() {
    if (_episodes.length <= 1) return;
    unawaited(_presentPlayerSheet(
      (ctx) => RepaintBoundary(
        child: FastLiquidGlass(
          borderRadius: 24,
          tintColor: const Color(0xFF0C101B),
          tintAlpha: 0.92,
          padding: const EdgeInsets.all(18),
          child: ListView.builder(
            physics: const BouncingScrollPhysics(),
            itemExtent: 64,
            itemCount: _episodes.length,
            itemBuilder: (_, i) {
              final ep = _episodes[i];
              final active = i == _epIdx;
              final displayTitle = _episodeDisplayTitle(ep);
              return LiquidTap(
                autofocus: DeviceEnv.isTv && active,
                onTap: () {
                  HapticFeedback.selectionClick();
                  Navigator.pop(ctx);
                  if (i != _epIdx) {
                    _openEpisode(i, keepQualityLabel: _currentVariant?.qualityLabel);
                  }
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  margin: const EdgeInsets.only(bottom: 4),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    color: active ? const Color(0x33E50914) : Colors.transparent,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        active ? Icons.play_circle_filled_rounded : Icons.play_circle_outline_rounded,
                        color: active ? const Color(0xFFE50914) : Colors.white60,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'S${ep.season} E${ep.episode} • $displayTitle',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontWeight: active ? FontWeight.w900 : FontWeight.w600),
                            ),
                            Text(
                              ep.variants.map((v) => v.qualityLabel).toSet().join(' • '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 11, color: Colors.white54),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    ));
  }

  @override
  void dispose() {
    TvRemoteController.popNavOverride(_tvNav);
    TvRemoteController.inPlayer = false;
    TvRemoteController.resetModal();
    TvRemoteController.playerControlsVisible = false;
    WidgetsBinding.instance.removeObserver(this);
    _openGen++;
    _nativeInitTimeout?.cancel();
    _stallWatchdogTimer?.cancel();
    _progressSaveTimer?.cancel();
    _hideTimer?.cancel();
    _hudTimer?.cancel();
    _tvSeekTimer?.cancel();
    _dtTimer?.cancel();
    _persistProgressNow();
    unawaited(CloudSyncEngine.instance.pushNow());
    _nativeChannel?.setMethodCallHandler(null);
    _nativeChannel = null;
    _player?.dispose();
    _playerRootFocus.dispose();
    _playPauseFocus.dispose();
    _backFocus.dispose();
    _rewFocus.dispose();
    _fwdFocus.dispose();
    for (final n in _pillFocusMap.values) {
      n.dispose();
    }
    _posNotifier.dispose();
    _bufNotifier.dispose();
    _durNotifier.dispose();
    final dir = _mpvCacheDir;
    if (dir != null) {
      dir.delete(recursive: true).catchError((_) => dir);
    }
    if (Platform.isWindows && DesktopWindowBridge.isFullscreen) {
      unawaited(DesktopWindowBridge.setFullscreen(false));
    }
    if ((Platform.isAndroid || Platform.isIOS) && !DeviceEnv.isTv) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    }
    if (Platform.isAndroid && !DeviceEnv.isTv) {
      unawaited(FlutterDisplayMode.setHighRefreshRate().catchError((_) {}));
    }
    super.dispose();
  }

  Widget _buildVideoSurface() {
    if (!_engineChecked) {
      return const ColoredBox(color: Colors.black);
    }
    if (_useNativeMedia3) {
      return _cachedNativeSurface ?? const ColoredBox(color: Colors.black);
    }

    final controller = _controller;
    if (controller == null) {
      return const ColoredBox(color: Colors.black);
    }

    final videoView = Video(
      controller: controller,
      controls: NoVideoControls,
      fit: _videoFit,
      subtitleViewConfiguration: SubtitleViewConfiguration(
        style: TextStyle(
          height: 1.35,
          fontSize: _subFontSize,
          color: _subPalette[_subColorIdx.clamp(0, _subPalette.length - 1).toInt()],
          fontWeight: FontWeight.w700,
          backgroundColor: const Color(0x88000000),
        ),
        textAlign: TextAlign.center,
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 26),
      ),
    );
    if (Platform.isAndroid && _isHdrOrDvActive) {
      return ColorFiltered(
        colorFilter: _hdrToSdrColorFilter,
        child: videoView,
      );
    }
    return videoView;
  }

  int _lastHoverWakeMs = 0;

  void _onDesktopMouseHover() {
    if (!DeviceEnv.isDesktop) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!_showControls) {
      _lastHoverWakeMs = now;
      setState(() => _showControls = true);
      _scheduleAutoHide();
    } else if (now - _lastHoverWakeMs > 450) {
      _lastHoverWakeMs = now;
      _scheduleAutoHide();
    }
  }

  /// TV remote navigation for the player controls (fixed layout, no geometry guessing):
  ///   [Back]
  ///   [-10] [Play/Pause] [+10]
  ///   [Lock] [Speed] [Quality] ... pills row
  bool _tvNav(TraversalDirection dir, FocusNode primary) {
    if (!mounted || !DeviceEnv.isTv || !_showControls || _locked) return false;
    final mid = <FocusNode>[_rewFocus, _playPauseFocus, _fwdFocus];
    final int mi = mid.indexOf(primary);
    final int pi = _pillOrder.indexOf(primary);
    final bool isBack = identical(primary, _backFocus);
    if (!isBack && mi < 0 && pi < 0) return false; // some other widget (sheet etc.) -> default navigation
    _scheduleAutoHide();

    FocusNode? target;
    if (isBack) {
      if (dir == TraversalDirection.down) target = _playPauseFocus;
    } else if (mi >= 0) {
      switch (dir) {
        case TraversalDirection.left:
          if (mi > 0) target = mid[mi - 1];
          break;
        case TraversalDirection.right:
          if (mi < mid.length - 1) target = mid[mi + 1];
          break;
        case TraversalDirection.up:
          target = _backFocus;
          break;
        case TraversalDirection.down:
          if (_pillOrder.isNotEmpty) target = _pillOrder[_lastPillIdx.clamp(0, _pillOrder.length - 1).toInt()];
          break;
      }
    } else {
      switch (dir) {
        case TraversalDirection.left:
          if (pi > 0) target = _pillOrder[pi - 1];
          break;
        case TraversalDirection.right:
          if (pi < _pillOrder.length - 1) target = _pillOrder[pi + 1];
          break;
        case TraversalDirection.up:
          target = _playPauseFocus;
          break;
        case TraversalDirection.down:
          break;
      }
      final int idxNow = target != null ? _pillOrder.indexOf(target) : pi;
      if (idxNow >= 0) _lastPillIdx = idxNow;
    }
    if (target != null && target.canRequestFocus) target.requestFocus();
    return true; // always consumed: focus never jumps to random places
  }

  KeyEventResult _handlePlayerKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final k = event.logicalKey;

    if (k == LogicalKeyboardKey.escape || k == LogicalKeyboardKey.goBack) {
      if (_showControls) {
        _hideControlsImmediately();
        return KeyEventResult.handled;
      }
      _persistProgressNow();
      Navigator.maybePop(context);
      return KeyEventResult.handled;
    }

    if (k == LogicalKeyboardKey.space || k == LogicalKeyboardKey.mediaPlayPause) {
      if (!_locked) {
        _togglePlayPause();
        if (!_showControls) setState(() => _showControls = true);
        _scheduleAutoHide();
      }
      return KeyEventResult.handled;
    }

    if (k == LogicalKeyboardKey.keyF || k == LogicalKeyboardKey.f11) {
      if (DeviceEnv.isDesktop) {
        unawaited(DesktopWindowBridge.toggleFullscreen().then((_) {
          if (mounted) setState(() {});
        }));
        return KeyEventResult.handled;
      }
    }

    if (k == LogicalKeyboardKey.keyM && DeviceEnv.isDesktop) {
      setState(() => _volume = _volume > 0.01 ? 0.0 : 1.0);
      _applyBoostedVolume();
      _flashHud(volume: true);
      return KeyEventResult.handled;
    }

    // When controls are HIDDEN, D-Pad / Arrow keys act as direct playback shortcuts!
    if (!_showControls) {
      if (k == LogicalKeyboardKey.select ||
          k == LogicalKeyboardKey.enter ||
          k == LogicalKeyboardKey.numpadEnter ||
          k == LogicalKeyboardKey.gameButtonA) {
        if (!_locked) {
          _togglePlayPause();
          _openControlsAndFocus();
        } else {
          _openControlsAndFocus();
        }
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowLeft || k == LogicalKeyboardKey.mediaRewind) {
        if (!_locked) _scheduleSmoothStepSeek(true);
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowRight || k == LogicalKeyboardKey.mediaFastForward) {
        if (!_locked) _scheduleSmoothStepSeek(false);
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowUp) {
        if (DeviceEnv.isDesktop) {
          setState(() => _volume = (_volume + 0.1).clamp(0.0, 1.0).toDouble());
          _applyBoostedVolume();
          _flashHud(volume: true);
        } else {
          _openControlsAndFocus();
        }
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowDown) {
        if (DeviceEnv.isDesktop) {
          setState(() => _volume = (_volume - 0.1).clamp(0.0, 1.0).toDouble());
          _applyBoostedVolume();
          _flashHud(volume: true);
        } else {
          _openControlsAndFocus();
        }
        return KeyEventResult.handled;
      }
    } else {
      // Controls visible: media rewind/ff still seek, other arrows move D-Pad focus naturally
      _scheduleAutoHide();
      if (k == LogicalKeyboardKey.mediaRewind) {
        if (!_locked) _triggerDoubleTapSeek(true);
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.mediaFastForward) {
        if (!_locked) _triggerDoubleTapSeek(false);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    TvRemoteController.playerControlsVisible = _showControls;
    _pillOrder.clear();
    final introEnd = toIntSafe(widget.item['intro_end'], 90);
    final ep = _currentEpisode;
    final nextEp = (widget.offlineFilePath == null && _epIdx + 1 < _episodes.length)
        ? _episodes[_epIdx + 1]
        : null;

    final titleText = (ep != null && ep.isEpisode)
        ? '${toStrSafe(widget.item['title'])} • S${ep.season} E${ep.episode} • ${_episodeDisplayTitle(ep)}'
        : toStrSafe(widget.item['title']);

    return Scaffold(
      backgroundColor: Colors.black,
      body: Focus(
        focusNode: _playerRootFocus,
        autofocus: true,
        onKeyEvent: _handlePlayerKeyEvent,
        child: MouseRegion(
          onHover: (_) => _onDesktopMouseHover(),
          child: Stack(
            fit: StackFit.expand,
        children: [
          _buildVideoSurface(),
          if (_brightness < 0.99)
            IgnorePointer(
              child: Container(
                color: Colors.black.withAlpha(((1.0 - _brightness) * 200).round().clamp(0, 200).toInt()),
              ),
            ),

          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _toggleControls,
            onDoubleTapDown: (d) {
              if (_locked) return;
              final w = MediaQuery.of(context).size.width;
              _triggerDoubleTapSeek(d.localPosition.dx < w / 2);
            },
            onLongPressStart: (_) => _startHold2x(),
            onLongPressEnd: (_) => _endHold2x(),
            onLongPressCancel: _endHold2x,
            onVerticalDragUpdate: _handleVerticalDrag,
            onHorizontalDragStart: _handleHorizontalDragStart,
            onHorizontalDragUpdate: _handleHorizontalDragUpdate,
            onHorizontalDragEnd: _handleHorizontalDragEnd,
          ),

          if (_pendingSeek != null && !_seekApplied)
            IgnorePointer(
              child: Container(
                color: Colors.black,
                child: Center(
                  child: FastLiquidGlass(
                    borderRadius: 20,
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2.5, color: Color(0xFFE50914)),
                        ),
                        const SizedBox(width: 12),
                        Text(
                          'Resuming at ${fmtDuration(_pendingSeek!)}...',
                          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            )
          else if (_buffering)
            const IgnorePointer(
              child: Center(
                child: CircularProgressIndicator(color: Color(0xFFE50914)),
              ),
            ),

          if (_showBrightnessHud)
            Positioned(
              left: 34,
              top: 0,
              bottom: 0,
              child: IgnorePointer(
                child: Center(
                  child: _VerticalGlassMeter(
                    icon: Icons.wb_sunny_rounded,
                    value: _brightness,
                    label: '${(_brightness * 100).round()}%',
                  ),
                ),
              ),
            ),

          if (_showVolumeHud)
            Positioned(
              right: 34,
              top: 0,
              bottom: 0,
              child: IgnorePointer(
                child: Center(
                  child: _VerticalGlassMeter(
                    icon: _volume <= 0.01 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                    value: _volume,
                    label: '${(_volume * 100 * _audioBoost).round()}%',
                  ),
                ),
              ),
            ),

          if (_scrubbing)
            IgnorePointer(
              child: Center(
                child: FastLiquidGlass(
                  borderRadius: 20,
                  tintColor: Colors.black,
                  tintAlpha: 0.65,
                  padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${fmtDuration(_scrubTargetPos)} / ${fmtDuration(_dur)}',
                        style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w900),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        () {
                          final diff = _scrubTargetPos.inSeconds - _scrubStartPos.inSeconds;
                          return diff >= 0 ? '+${diff}s' : '${diff}s';
                        }(),
                        style: const TextStyle(color: Color(0xFF38BDF8), fontWeight: FontWeight.w800, fontSize: 13),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          if (_doubleTapFeedback.isNotEmpty)
            IgnorePointer(
              child: Align(
                alignment: _doubleTapLeft ? const Alignment(-0.55, 0) : const Alignment(0.55, 0),
                child: FastLiquidGlass(
                  borderRadius: 24,
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                  child: Text(
                    _doubleTapFeedback,
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
                  ),
                ),
              ),
            ),

          // Isolated Skip Intro & Next Episode listener (does not rebuild root player or native surface!)
          ValueListenableBuilder<Duration>(
            valueListenable: _posNotifier,
            builder: (_, pos, __) {
              final showSkipIntro = !_locked && pos.inSeconds > 5 && pos.inSeconds < introEnd;
              final durSec = _durNotifier.value.inSeconds;
              final remSec = durSec - pos.inSeconds;
              final showNextEpCard = nextEp != null &&
                  !_locked &&
                  !_nextEpDismissed &&
                  durSec > 30 &&
                  remSec > 0 &&
                  remSec <= 15;
              if (!showSkipIntro && !showNextEpCard) return const SizedBox.shrink();
              return Stack(
                fit: StackFit.expand,
                children: [
                  if (showSkipIntro)
                    Positioned(
                      right: 26,
                      bottom: 94,
                      child: LiquidTap(
                        onTap: () {
                          _clearResumeGuard();
                          _seekTo(Duration(seconds: introEnd));
                        },
                        child: const FastLiquidGlass(
                          borderRadius: 12,
                          padding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                          child: Text('Skip Intro', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13)),
                        ),
                      ),
                    ),
                  if (showNextEpCard && nextEp != null)
                    Positioned(
                      right: 24,
                      bottom: _showControls ? 104 : 28,
                      child: FastLiquidGlass(
                        borderRadius: 20,
                        tintColor: const Color(0xFF101524),
                        tintAlpha: 0.90,
                        padding: const EdgeInsets.all(14),
                        child: SizedBox(
                          width: 270,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFE50914),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      'NEXT IN ${remSec}s',
                                      style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w900),
                                    ),
                                  ),
                                  const Spacer(),
                                  GestureDetector(
                                    onTap: () => setState(() => _nextEpDismissed = true),
                                    child: const Icon(Icons.close_rounded, size: 18, color: Colors.white70),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'S${nextEp.season} E${nextEp.episode} • ${_episodeDisplayTitle(nextEp)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800),
                              ),
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  Expanded(
                                    child: LiquidTap(
                                      onTap: () => _openEpisode(_epIdx + 1, keepQualityLabel: _currentVariant?.qualityLabel),
                                      child: Container(
                                        height: 36,
                                        decoration: BoxDecoration(
                                          color: Colors.white,
                                          borderRadius: BorderRadius.circular(10),
                                        ),
                                        child: const Row(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          children: [
                                            Icon(Icons.play_arrow_rounded, color: Colors.black, size: 20),
                                            SizedBox(width: 4),
                                            Text('Play Next', style: TextStyle(color: Colors.black, fontWeight: FontWeight.w900, fontSize: 12.5)),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  LiquidTap(
                                    onTap: () => setState(() => _nextEpDismissed = true),
                                    child: const FastLiquidGlass(
                                      borderRadius: 10,
                                      padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                      child: Text('Cancel', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),

          if (_isHold2x)
            Positioned(
              top: 22,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(
                  child: FastLiquidGlass(
                    borderRadius: 20,
                    tintColor: const Color(0xFFE50914),
                    tintAlpha: 0.45,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.fast_forward_rounded, size: 18, color: Colors.white),
                        SizedBox(width: 6),
                        Text('2.0x Speed', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 13)),
                      ],
                    ),
                  ),
                ),
              ),
            ),

          if (_showControls)
            RepaintBoundary(
              child: _locked
                  ? GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _hideControlsImmediately,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(left: 24),
                          child: LiquidTap(
                            onTap: () => setState(() => _locked = false),
                            child: const FastLiquidGlass(
                              borderRadius: 18,
                              padding: EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.lock_open_rounded, size: 18),
                                  SizedBox(width: 6),
                                  Text('Unlock', style: TextStyle(fontWeight: FontWeight.w800)),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    )
                  : GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _hideControlsImmediately,
                      onLongPressStart: (_) => _startHold2x(),
                      onLongPressEnd: (_) => _endHold2x(),
                      onLongPressCancel: _endHold2x,
                      onVerticalDragUpdate: _handleVerticalDrag,
                      onHorizontalDragStart: _handleHorizontalDragStart,
                      onHorizontalDragUpdate: _handleHorizontalDragUpdate,
                      onHorizontalDragEnd: _handleHorizontalDragEnd,
                      child: Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black.withAlpha(175),
                              Colors.black.withAlpha(40),
                              Colors.black.withAlpha(195),
                            ],
                          ),
                        ),
                        padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(
                              children: [
                                LiquidTap(
                                  focusNode: _backFocus,
                                  onTap: () {
                                    _persistProgressNow();
                                    Navigator.pop(context);
                                  },
                                  child: const FastLiquidGlass(
                                    borderRadius: 14,
                                    padding: EdgeInsets.all(9),
                                    child: Icon(Icons.arrow_back_ios_new_rounded, size: 18),
                                  ),
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Text(
                                    titleText,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                                  ),
                                ),
                                FastLiquidGlass(
                                  borderRadius: 18,
                                  tintColor: const Color(0xFFE50914),
                                  tintAlpha: 0.45,
                                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                                  child: Text(
                                    _detectedHdrTag.isNotEmpty
                                        ? '$_detectedHdrTag • $_routeBadge'
                                        : _routeBadge,
                                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800),
                                  ),
                                ),
                              ],
                            ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                LiquidTap(
                                  focusNode: _rewFocus,
                                  onTap: () {
                                    _triggerDoubleTapSeek(true);
                                    _scheduleAutoHide();
                                  },
                                  child: const FastLiquidGlass(
                                    borderRadius: 32,
                                    tintColor: Colors.black,
                                    tintAlpha: 0.45,
                                    padding: EdgeInsets.all(14),
                                    child: Icon(Icons.replay_10_rounded, size: 30, color: Colors.white),
                                  ),
                                ),
                                const SizedBox(width: 32),
                                Opacity(
                                  opacity: _buffering ? 0.0 : 1.0,
                                  child: IgnorePointer(
                                    ignoring: _buffering,
                                    child: LiquidTap(
                                      focusNode: _playPauseFocus,
                                      autofocus: DeviceEnv.isTv,
                                      onTap: _togglePlayPause,
                                      child: FastLiquidGlass(
                                        borderRadius: 42,
                                        tintColor: Colors.black,
                                        tintAlpha: 0.52,
                                        padding: const EdgeInsets.all(18),
                                        child: Icon(
                                          _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                          size: 42,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 32),
                                LiquidTap(
                                  focusNode: _fwdFocus,
                                  onTap: () {
                                    _triggerDoubleTapSeek(false);
                                    _scheduleAutoHide();
                                  },
                                  child: const FastLiquidGlass(
                                    borderRadius: 32,
                                    tintColor: Colors.black,
                                    tintAlpha: 0.45,
                                    padding: EdgeInsets.all(14),
                                    child: Icon(Icons.forward_10_rounded, size: 30, color: Colors.white),
                                  ),
                                ),
                              ],
                            ),
                            Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ValueListenableBuilder<Duration>(
                                  valueListenable: _posNotifier,
                                  builder: (_, livePos, __) {
                                    return ValueListenableBuilder<Duration>(
                                      valueListenable: _durNotifier,
                                      builder: (_, liveDur, __) {
                                        return ValueListenableBuilder<Duration>(
                                          valueListenable: _bufNotifier,
                                          builder: (_, liveBuf, __) {
                                            final double sMax = max(1, liveDur.inSeconds).toDouble();
                                            final Duration dispPos = _scrubbing ? _scrubTargetPos : livePos;
                                            final double sVal = dispPos.inSeconds.toDouble().clamp(0.0, sMax).toDouble();
                                            final double bVal = liveBuf.inSeconds.toDouble().clamp(sVal, sMax).toDouble();
                                            return Row(
                                              children: [
                                                Text(fmtDuration(dispPos),
                                                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                                                Expanded(
                                                  child: SliderTheme(
                                                    data: SliderTheme.of(context).copyWith(
                                                      trackHeight: 3.5,
                                                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                                                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 15),
                                                    ),
                                                    child: ExcludeFocus(
                                                      excluding: DeviceEnv.isTv,
                                                      child: Slider(
                                                      activeColor: const Color(0xFFE50914),
                                                      secondaryActiveColor: Colors.white54,
                                                      inactiveColor: Colors.white24,
                                                      value: sVal,
                                                      secondaryTrackValue: bVal,
                                                      max: sMax,
                                                  onChangeStart: (v) {
                                                    _stallWatchdogTimer?.cancel();
                                                    _clearResumeGuard();
                                                    setState(() {
                                                      _scrubbing = true;
                                                      _scrubStartPos = livePos;
                                                      _scrubTargetPos = Duration(seconds: v.round());
                                                    });
                                                  },
                                                  onChanged: (v) {
                                                    setState(() => _scrubTargetPos = Duration(seconds: v.round()));
                                                    _scheduleAutoHide();
                                                  },
                                                  onChangeEnd: (v) {
                                                    final target = Duration(seconds: v.round());
                                                    setState(() => _scrubbing = false);
                                                    _seekTo(target);
                                                    _persistProgressNow(overridePos: target);
                                                    _scheduleAutoHide();
                                                  },
                                                ),
                                                    ),
                                              ),
                                            ),
                                                Text(fmtDuration(liveDur),
                                                    style: const TextStyle(fontSize: 12, color: Colors.white70)),
                                              ],
                                            );
                                          },
                                        );
                                      },
                                    );
                                  },
                                ),
                                const SizedBox(height: 2),
                                SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  physics: const BouncingScrollPhysics(),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      _playerPill(Icons.lock_outline_rounded, 'Lock', () {
                                        setState(() => _locked = true);
                                      }),
                                      _playerPill(Icons.speed_rounded, '${_rate}x', _showSpeedSheet),
                                      if (widget.offlineFilePath == null && ep != null && ep.variants.isNotEmpty)
                                        _playerPill(
                                          Icons.high_quality_rounded,
                                          _currentVariant?.qualityLabel ?? 'Quality',
                                          _showQualitySheet,
                                        ),
                                      _playerPill(
                                        Icons.volume_up_rounded,
                                        _audioBoost > 1.05 ? 'Boost ${(_audioBoost * 100).round()}%' : 'Boost',
                                        _cycleAudioBoost,
                                      ),
                                      _playerPill(Icons.subtitles_rounded, 'Audio & Subtitles', _showAudioSubtitlesSheet),
                                      _playerPill(Icons.tune_rounded, 'Style & Sync', _showStyleAndSyncSheet),
                                      _playerPill(
                                        Icons.aspect_ratio_rounded,
                                        _videoFit == BoxFit.contain
                                            ? 'Fit'
                                            : (_videoFit == BoxFit.cover ? 'Zoom' : 'Fill'),
                                        () {
                                          setState(() {
                                            _videoFit = _videoFit == BoxFit.contain
                                                ? BoxFit.cover
                                                : (_videoFit == BoxFit.cover ? BoxFit.fill : BoxFit.contain);
                                          });
                                          _applyNativeFit();
                                        },
                                      ),
                                      if (_episodes.length > 1)
                                        _playerPill(Icons.playlist_play_rounded, 'Episodes', _showEpisodesDrawer),
                                      if (widget.offlineFilePath == null && _epIdx + 1 < _episodes.length)
                                        _playerPill(Icons.skip_next_rounded, 'Next Ep', () {
                                          _openEpisode(_epIdx + 1, keepQualityLabel: _currentVariant?.qualityLabel);
                                        }),
                                      if (DeviceEnv.isDesktop)
                                        _playerPill(
                                          DesktopWindowBridge.isFullscreen
                                              ? Icons.fullscreen_exit_rounded
                                              : Icons.fullscreen_rounded,
                                          DesktopWindowBridge.isFullscreen ? 'Exit Full' : 'Fullscreen',
                                          () {
                                            unawaited(DesktopWindowBridge.toggleFullscreen().then((_) {
                                              if (mounted) setState(() {});
                                            }));
                                          },
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
            ),
        ],
          ),
        ),
      ),
    );
  }

  Widget _playerPill(IconData icon, String label, VoidCallback onTap) {
    final FocusNode pillNode = _pillFocusMap.putIfAbsent(icon.codePoint, () => FocusNode());
    _pillOrder.add(pillNode);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5),
      child: LiquidTap(
        focusNode: pillNode,
        onTap: onTap,
        child: FastLiquidGlass(
          borderRadius: 14,
          tintAlpha: 0.16,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: Colors.white),
              const SizedBox(width: 5),
              Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
            ],
          ),
        ),
      ),
    );
  }
}

class _VerticalGlassMeter extends StatelessWidget {
  final IconData icon;
  final double value;
  final String label;

  const _VerticalGlassMeter({required this.icon, required this.value, required this.label});

  @override
  Widget build(BuildContext context) {
    return FastLiquidGlass(
      borderRadius: 20,
      tintColor: Colors.black,
      tintAlpha: 0.55,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 20, color: Colors.white),
          const SizedBox(height: 10),
          SizedBox(
            width: 6,
            height: 110,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: RotatedBox(
                quarterTurns: 3,
                child: LinearProgressIndicator(
                  value: value.clamp(0.0, 1.0).toDouble(),
                  backgroundColor: Colors.white24,
                  color: const Color(0xFFE50914),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800)),
        ],
      ),
    );
  }
}

// ================= DOWNLOADS TAB =================

class DownloadsTab extends StatelessWidget {
  final String deviceId;
  final String userName;
  final String phoneModel;

  const DownloadsTab({
    super.key,
    required this.deviceId,
    required this.userName,
    this.phoneModel = 'Android',
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: VaultManager.instance,
      builder: (_, __) {
        final active = VaultManager.instance.active.values.toList();
        final done = VaultManager.instance.completed;
        final totalOfflineBytes = done.fold<int>(0, (sum, d) => sum + toIntSafe(d['size'], 0));
        return SafeArea(
          bottom: false,
          child: ListView(
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 110),
            children: [
              const Text('Private Offline Vault',
                  style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900)),
              Text('Saved inside CineVault • ${fmtBytes(totalOfflineBytes)} used on device',
                  style: const TextStyle(color: Colors.white54, fontSize: 12)),
              const SizedBox(height: 16),
              if (active.isNotEmpty) ...[
                const Text('Downloading', style: TextStyle(fontWeight: FontWeight.w800)),
                const SizedBox(height: 8),
                ...active.map((t) => Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: FastLiquidGlass(
                        borderRadius: 18,
                        tintAlpha: 0.10,
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text('${t.title} (${t.quality})',
                                      style: const TextStyle(fontWeight: FontWeight.w800)),
                                ),
                                if (t.canRetry)
                                  IconButton(
                                    icon: const Icon(Icons.refresh_rounded, color: Color(0xFF4ADE80), size: 22),
                                    onPressed: () => VaultManager.instance.retry(t.id),
                                  ),
                                IconButton(
                                  icon: const Icon(Icons.close_rounded, size: 20),
                                  onPressed: () => VaultManager.instance.cancel(t.id),
                                ),
                              ],
                            ),
                            LinearProgressIndicator(
                              value: t.progress > 0 ? t.progress : null,
                              color: const Color(0xFFE50914),
                              backgroundColor: Colors.white12,
                            ),
                            const SizedBox(height: 6),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text('${fmtBytes(t.receivedBytes)} / ${fmtBytes(t.totalBytes)}',
                                    style: const TextStyle(fontSize: 11, color: Colors.white70)),
                                Text(
                                  '${fmtSpeed(t.bytesPerSec)}  ${fmtEta(t.totalBytes - t.receivedBytes, t.bytesPerSec)}',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFF4ADE80),
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                            Text(t.status, style: const TextStyle(fontSize: 10, color: Colors.white38)),
                          ],
                        ),
                      ),
                    )),
              ],
              const SizedBox(height: 6),
              Text('Saved Offline (${done.length})', style: const TextStyle(fontWeight: FontWeight.w800)),
              const SizedBox(height: 10),
              if (done.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(top: 50),
                  child: Center(
                    child: Text('No offline movies yet.', style: TextStyle(color: Colors.white54)),
                  ),
                )
              else
                ...done.map((d) => Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: FastLiquidGlass(
                        borderRadius: 16,
                        tintAlpha: 0.10,
                        padding: const EdgeInsets.all(10),
                        child: Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: CineImage(
                                url: toStrSafe(d['poster']),
                                width: 54,
                                height: 78,
                                fit: BoxFit.cover,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(toStrSafe(d['title']),
                                      style: const TextStyle(fontWeight: FontWeight.w800)),
                                  const SizedBox(height: 3),
                                  Text(
                                    '${toStrSafe(d['quality'], 'HD')} • ${fmtBytes(toIntSafe(d['size'], 0))}',
                                    style: const TextStyle(color: Colors.white54, fontSize: 12),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.play_circle_filled_rounded, color: Color(0xFFE50914), size: 34),
                              onPressed: () {
                                pushCinematic<void>(
                                  context,
                                  CinePlayerScreen(
                                    item: {'id': d['item_id'], 'title': d['title'], 'poster': d['poster']},
                                    episodes: const <EpisodeGroup>[],
                                    startEpisodeIndex: 0,
                                    token: '',
                                    relays: const <String>[],
                                    deviceId: deviceId,
                                    userName: userName,
                                    phoneModel: phoneModel,
                                    offlineFilePath: toStrSafe(d['path']),
                                  ),
                                );
                              },
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline_rounded, color: Colors.white54),
                              onPressed: () => VaultManager.instance.deleteOffline(toStrSafe(d['id'])),
                            ),
                          ],
                        ),
                      ),
                    )),
            ],
          ),
        );
      },
    );
  }
}

// ================= SETTINGS TAB =================

class SettingsTab extends StatefulWidget {
  final String userName;
  final String telegram;
  final String deviceId;
  final VoidCallback onRequest;
  final VoidCallback onCheckUpdate;
  final Future<void> Function()? onSyncUpdated;

  const SettingsTab({
    super.key,
    required this.userName,
    required this.telegram,
    required this.deviceId,
    required this.onRequest,
    required this.onCheckUpdate,
    this.onSyncUpdated,
  });

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  int _usedBytes = 0;
  int _limitMb = 1024;
  bool _syncBusy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    final bytes = await DiskCacheHelper.getCacheBytes();
    if (mounted) {
      setState(() {
        _limitMb = p.getInt('cache_limit_mb') ?? (DeviceEnv.isTv ? 250 : 1024);
        _usedBytes = bytes;
      });
    }
  }

  void _openLinkSyncDialog() {
    final nameCtrl = TextEditingController(text: widget.userName);
    final pinCtrl = TextEditingController(text: CloudSyncEngine.instance.syncPin);
    TvRemoteController.enterModal();
    showDialog<void>(
      context: context,
      builder: (dCtx) => AlertDialog(
        backgroundColor: const Color(0xFF121622),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: const Text('Link Phone ↔ TV ↔ Laptop'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Enter the exact same Name + 4-Digit PIN on Phone, Android TV, and Windows Laptop to continue movies from the exact second.',
              style: TextStyle(color: Colors.white70, fontSize: 12.5),
            ),
            const SizedBox(height: 12),
            TvTextField(
              controller: nameCtrl,
              autofocus: DeviceEnv.isTv,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                labelText: 'Name',
                hintText: 'e.g. Priyan',
              ),
            ),
            const SizedBox(height: 10),
            TvTextField(
              controller: pinCtrl,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.done,
              maxLength: 6,
              decoration: const InputDecoration(
                counterText: '',
                labelText: '4-Digit Sync PIN',
                hintText: 'e.g. 1234',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dCtx), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE50914)),
            onPressed: () async {
              final n = nameCtrl.text.trim();
              final pin = pinCtrl.text.trim();
              if (n.isEmpty || pin.length < 4) return;
              Navigator.pop(dCtx);
              if (mounted) setState(() => _syncBusy = true);
              await CloudSyncEngine.instance.linkNameAndPin(n, pin);
              if (widget.onSyncUpdated != null) await widget.onSyncUpdated!();
              if (mounted) {
                setState(() => _syncBusy = false);
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Linked as $n • PIN ${CloudSyncEngine.instance.syncPin} (${CloudSyncEngine.instance.statusLabel})')),
                );
              }
            },
            child: const Text('Link & Sync', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    ).whenComplete(TvRemoteController.exitModal);
  }

  Future<void> _setLimit(int mb) async {
    final p = await SharedPreferences.getInstance();
    await p.setInt('cache_limit_mb', mb);
    await DiskCacheHelper.enforceLimit(mb);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final limitBytes = _limitMb * 1024 * 1024;
    final double frac = (_usedBytes / max(1, limitBytes)).clamp(0.0, 1.0).toDouble();
    final shortDevId = widget.deviceId.length >= 12 ? widget.deviceId.substring(0, 12) : widget.deviceId;
    return SafeArea(
      bottom: false,
      child: ListView(
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 110),
        children: [
          const Text('Settings', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900)),
          const SizedBox(height: 14),
          FastLiquidGlass(
            borderRadius: 20,
            tintAlpha: 0.10,
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(widget.userName, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w900)),
                Text('${widget.telegram.isEmpty ? "No Telegram ID" : widget.telegram} • v$APP_VERSION (${DeviceEnv.platformLabel})',
                    style: const TextStyle(color: Colors.white60, fontSize: 12)),
                const SizedBox(height: 4),
                Text('Device ID: $shortDevId...', style: const TextStyle(color: Colors.white38, fontSize: 11)),
              ],
            ),
          ),
          const SizedBox(height: 14),
          FastLiquidGlass(
            borderRadius: 20,
            tintAlpha: 0.10,
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.sync_rounded, size: 19, color: Color(0xFF38BDF8)),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text('Cross-Device Continue Watching',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                    ),
                    Text(
                      _syncBusy ? 'Syncing...' : CloudSyncEngine.instance.statusLabel,
                      style: const TextStyle(fontSize: 11, color: Color(0xFF4ADE80), fontWeight: FontWeight.w700),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const Text(
                  'Enter this same Name & 4-Digit PIN on Android TV or Windows Laptop to auto-continue movies from the exact second.',
                  style: TextStyle(color: Colors.white60, fontSize: 12),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: Colors.white.withAlpha(18),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white24),
                      ),
                      child: Text(
                        '${widget.userName}  •  PIN: ${CloudSyncEngine.instance.syncPin}',
                        style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w900, letterSpacing: 1.2),
                      ),
                    ),
                    OutlinedButton.icon(
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: '${widget.userName} / PIN: ${CloudSyncEngine.instance.syncPin}'));
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Name & PIN copied!')),
                        );
                      },
                      icon: const Icon(Icons.copy_rounded, size: 16),
                      label: const Text('Copy'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE50914)),
                      onPressed: _syncBusy ? null : _openLinkSyncDialog,
                      icon: const Icon(Icons.link_rounded, size: 17, color: Colors.white),
                      label: const Text('Change Name / PIN', style: TextStyle(color: Colors.white)),
                    ),
                    OutlinedButton.icon(
                      onPressed: _syncBusy
                          ? null
                          : () async {
                              setState(() => _syncBusy = true);
                              await CloudSyncEngine.instance.pullAndMerge(force: true);
                              await CloudSyncEngine.instance.pushNow(force: true);
                              if (widget.onSyncUpdated != null) await widget.onSyncUpdated!();
                              if (mounted) {
                                setState(() => _syncBusy = false);
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('Sync: ${CloudSyncEngine.instance.statusLabel}')),
                                );
                              }
                            },
                      icon: const Icon(Icons.cloud_sync_rounded, size: 17),
                      label: const Text('Sync Now'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          FastLiquidGlass(
            borderRadius: 20,
            tintAlpha: 0.10,
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Smart Preload & Disk Cache',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                const SizedBox(height: 6),
                Text('${fmtBytes(_usedBytes)} / $_limitMb MB used (Posters, Episodes & Stream Buffer)',
                    style: const TextStyle(color: Colors.white60, fontSize: 12)),
                const SizedBox(height: 10),
                LinearProgressIndicator(value: frac, color: const Color(0xFFE50914), backgroundColor: Colors.white12),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  children: [250, 500, 1024].map((mb) {
                    return ChoiceChip(
                      label: Text(mb == 1024 ? '1 GB' : '$mb MB'),
                      selected: _limitMb == mb,
                      selectedColor: const Color(0xFFE50914),
                      onSelected: (_) => _setLimit(mb),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: () async {
                    await DiskCacheHelper.clearAllCache();
                    await _load();
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Temp Cache Cleared (Offline Vault & My List Safe)')),
                      );
                    }
                  },
                  icon: const Icon(Icons.cleaning_services_outlined),
                  label: const Text('Clear Temp Cache'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          LiquidTap(
            onTap: widget.onRequest,
            child: const FastLiquidGlass(
              borderRadius: 16,
              tintAlpha: 0.10,
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 15),
              child: Row(
                children: [
                  Icon(Icons.movie_filter_rounded),
                  SizedBox(width: 12),
                  Text('Request a Movie / Series', style: TextStyle(fontWeight: FontWeight.w700)),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          LiquidTap(
            onTap: widget.onCheckUpdate,
            child: const FastLiquidGlass(
              borderRadius: 16,
              tintAlpha: 0.10,
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 15),
              child: Row(
                children: [
                  Icon(Icons.system_update_rounded),
                  SizedBox(width: 12),
                  Text('Check for App Updates', style: TextStyle(fontWeight: FontWeight.w700)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
