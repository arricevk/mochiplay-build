import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models.dart';
import '../settings.dart';
import '../webdav.dart';
import 'cloud_drives.dart';
import 'secure_store.dart';

/// Encode [items] as a JSON array string in batches (v0.19).
///
/// The naive `jsonEncode(items.map(toJson).toList())` holds the
/// whole catalog three times at peak: the entries, their full
/// Map tree, and the output string. Batching through a
/// [StringBuffer] keeps only [chunkSize] maps alive at a time.
/// Output is byte-identical to the one-shot encode.
///
/// Note on sharding: catalogs stay single SharedPreferences
/// values on purpose. Splitting into chunk keys would not
/// reduce resident memory — SharedPreferences caches every value
/// in RAM regardless of key count — and would add migration /
/// stale-chunk cleanup risk. Actually avoiding the resident raw
/// string needs file-backed storage (no path_provider dep
/// today); that is a deliberate non-goal of this change.
String encodeJsonListChunked<T>(
  List<T> items,
  Map<String, dynamic> Function(T) toJson, {
  int chunkSize = 256,
}) {
  final buffer = StringBuffer('[');
  for (var start = 0; start < items.length; start += chunkSize) {
    if (start > 0) buffer.write(',');
    final end = start + chunkSize > items.length
        ? items.length
        : start + chunkSize;
    // Encode one batch as an array, then splice its elements in
    // without the brackets.
    final batch = jsonEncode([
      for (var i = start; i < end; i++) toJson(items[i]),
    ]);
    buffer.write(batch.substring(1, batch.length - 1));
  }
  buffer.write(']');
  return buffer.toString();
}

/// Lightweight local persistence on top of SharedPreferences (JSON blobs).
class Store {
  Store(this._prefs);
  final SharedPreferences _prefs;

  /// True when the last [loadCloudAccounts] found a stored blob
  /// it could not decrypt/parse (v0.28.11). Callers must not treat
  /// that as "logged out": syncing an empty registry would clear
  /// the spider credential channels and storm instance eviction,
  /// even though the login is probably still valid.
  bool cloudAccountsUnreadable = false;

  static Future<Store> open() async =>
      Store(await SharedPreferences.getInstance());

  static const _kSources = 'sources_v1';
  static const _kEntriesPrefix = 'entries_v1_';
  static const _kFavorites = 'favorites_v1';
  static const _kHistory = 'history_v1';
  static const _kDarkMode = 'dark_mode_v1';
  static const _kSeeded = 'seeded_v1';
  static const _kSettings = 'settings_v1';
  static const _kWebDav = 'webdav_servers_v1';
  static const _kHealth = 'entry_health_v1';
  static const _kSitesPrefix = 'sites_v1_';
  static const _kCloud = 'cloud_accounts_v1';
  static const _kParsesPrefix = 'parses_v1_';

  bool get seeded => _prefs.getBool(_kSeeded) ?? false;
  Future<void> markSeeded() => _prefs.setBool(_kSeeded, true);

  bool? get darkMode => _prefs.getBool(_kDarkMode);
  Future<void> setDarkMode(bool v) => _prefs.setBool(_kDarkMode, v);

  List<SubscriptionSource> loadSources() {
    final raw = _prefs.getString(_kSources);
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((e) => SubscriptionSource.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> saveSources(List<SubscriptionSource> sources) =>
      _prefs.setString(
        _kSources,
        jsonEncode(sources.map((s) => s.toJson()).toList()),
      );

  String? rawEntries(String sourceId) =>
      _prefs.getString('$_kEntriesPrefix$sourceId');

  String? rawSites(String sourceId) =>
      _prefs.getString('$_kSitesPrefix$sourceId');

  Future<void> saveEntriesRaw(String sourceId, String raw) =>
      _prefs.setString('$_kEntriesPrefix$sourceId', raw);

  List<MediaEntry> loadEntries(String sourceId) {
    final raw = _prefs.getString('$_kEntriesPrefix$sourceId');
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((e) => MediaEntry.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> saveEntries(String sourceId, List<MediaEntry> entries) =>
      _prefs.setString(
        '$_kEntriesPrefix$sourceId',
        encodeJsonListChunked(entries, (e) => e.toJson()),
      );

  Future<void> clearEntries(String sourceId) =>
      _prefs.remove('$_kEntriesPrefix$sourceId');

  List<VodSite> loadSites(String sourceId) {
    final raw = _prefs.getString('$_kSitesPrefix$sourceId');
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((e) => VodSite.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> saveSites(String sourceId, List<VodSite> sites) =>
      _prefs.setString(
        '$_kSitesPrefix$sourceId',
        encodeJsonListChunked(sites, (s) => s.toJson()),
      );

  Future<void> saveSitesRaw(String sourceId, String raw) =>
      _prefs.setString('$_kSitesPrefix$sourceId', raw);

  Future<void> clearSites(String sourceId) =>
      _prefs.remove('$_kSitesPrefix$sourceId');

  List<ParseInterface> loadParses(String sourceId) {
    final raw = _prefs.getString('$_kParsesPrefix$sourceId');
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((e) => ParseInterface.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> saveParses(String sourceId, List<ParseInterface> parses) =>
      _prefs.setString(
        '$_kParsesPrefix$sourceId',
        jsonEncode(parses.map((e) => e.toJson()).toList()),
      );

  List<MediaEntry> loadFavorites() {
    final raw = _prefs.getString(_kFavorites);
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((e) => MediaEntry.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> saveFavorites(List<MediaEntry> favs) => _prefs.setString(
    _kFavorites,
    jsonEncode(favs.map((e) => e.toJson()).toList()),
  );

  List<HistoryEntry> loadHistory() {
    final raw = _prefs.getString(_kHistory);
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((e) => HistoryEntry.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> saveHistory(List<HistoryEntry> history) => _prefs.setString(
    _kHistory,
    jsonEncode(history.map((e) => e.toJson()).toList()),
  );
}

extension StoreExtras on Store {
  AppSettings loadSettings() {
    final raw = _prefs.getString(Store._kSettings);
    if (raw == null) {
      // Migrate the old dark-mode flag.
      return AppSettings(darkMode: darkMode ?? false);
    }
    try {
      return AppSettings.fromJson(
        (jsonDecode(raw) as Map).cast<String, dynamic>(),
      );
    } catch (_) {
      return const AppSettings();
    }
  }

  Future<void> saveSettings(AppSettings settings) =>
      _prefs.setString(Store._kSettings, jsonEncode(settings.toJson()));

  /// WebDAV servers (carry passwords): same Keystore encryption and
  /// plaintext migration as cloud accounts.
  Future<List<WebDavServer>> loadWebDavServers() async {
    final raw = _prefs.getString(Store._kWebDav);
    if (raw == null || raw.isEmpty) return [];
    String plain;
    if (SecureStoreService.isEncrypted(raw)) {
      try {
        plain = await SecureStoreService().decrypt(raw);
      } catch (_) {
        return [];
      }
    } else {
      plain = raw;
    }
    List<WebDavServer> servers;
    try {
      servers = (jsonDecode(plain) as List)
          .whereType<Map>()
          .map((e) => WebDavServer.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
    if (!SecureStoreService.isEncrypted(raw) && servers.isNotEmpty) {
      try {
        await saveWebDavServers(servers);
      } catch (_) {}
    }
    return servers;
  }

  Future<void> saveWebDavServers(List<WebDavServer> servers) async {
    final plain = jsonEncode(servers.map((e) => e.toJson()).toList());
    final stored = servers.isEmpty
        ? plain
        : await SecureStoreService().encrypt(plain);
    await _prefs.setString(Store._kWebDav, stored);
  }

  /// entryId -> latency ms, -1 = dead.
  Map<String, int> loadHealth() {
    final raw = _prefs.getString(Store._kHealth);
    if (raw == null) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final e in decoded.entries)
          if (e.value is num) e.key.toString(): (e.value as num).toInt(),
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> saveHealth(Map<String, int> health) =>
      _prefs.setString(Store._kHealth, jsonEncode(health));

  /// Cloud accounts, encrypted at rest (v0.14): the whole JSON blob
  /// is AES-GCM encrypted with an Android Keystore key, so code
  /// running with app permissions (spider jars) only sees ciphertext.
  /// Legacy plaintext blobs are migrated on first load.
  Future<List<CloudAccount>> loadCloudAccounts() async {
    cloudAccountsUnreadable = false;
    final raw = _prefs.getString(Store._kCloud);
    if (raw == null || raw.isEmpty) return [];
    final secure = SecureStoreService();
    String plain;
    if (SecureStoreService.isEncrypted(raw)) {
      try {
        plain = await secure.decrypt(raw);
      } catch (_) {
        // Keystore can be briefly unavailable right after process
        // start (the v0.28.10 log showed startup 无登录, then the
        // quark credential synced moments later): retry once
        // before declaring the blob unreadable.
        try {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          plain = await secure.decrypt(raw);
        } catch (_) {
          // Ciphertext unreadable (key lost / data restored
          // elsewhere): keep it untouched, surface as no accounts
          // but flag it so startup does not clear the pan sync;
          // re-login will overwrite via saveCloudAccounts.
          cloudAccountsUnreadable = true;
          return [];
        }
      }
    } else {
      plain = raw; // legacy plaintext, migrate below
    }
    List<CloudAccount> accounts;
    try {
      accounts = (jsonDecode(plain) as List)
          .whereType<Map>()
          .map((e) => CloudAccount.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      cloudAccountsUnreadable = true;
      return [];
    }
    if (!SecureStoreService.isEncrypted(raw) && accounts.isNotEmpty) {
      try {
        await saveCloudAccounts(accounts);
      } catch (_) {
        // Migration is best-effort; plaintext remains until next save.
      }
    }
    return accounts;
  }

  Future<void> saveCloudAccounts(List<CloudAccount> accounts) async {
    final plain = jsonEncode(
      accounts.map((a) => a.toJson(includeCredential: true)).toList(),
    );
    final stored = accounts.isEmpty
        ? plain
        : await SecureStoreService().encrypt(plain);
    // Single-value write is atomic at the SharedPreferences level;
    // a false result must surface instead of letting the UI report
    // 登录成功 for a credential that was never persisted (the
    // account then showed 未登录 after leaving the page/restart).
    final ok = await _prefs.setString(Store._kCloud, stored);
    if (!ok) {
      throw Exception('网盘凭据保存失败（本地存储写入被拒绝），请重试登录');
    }
  }
}
