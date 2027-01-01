import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_state.dart';
import '../models.dart';
import '../services/crash_marker.dart';
import '../services/error_log.dart';
import '../services/perf_profile.dart';
import '../services/maccms.dart';
import '../services/pan_host_client.dart';
import '../services/site_health.dart';
import '../services/sniff_service.dart';
import '../services/spider_jar.dart';
import '../services/user_source_http.dart';
import '../theme.dart';
import 'search_page.dart';
import '../widgets/cancellable_resolve_dialog.dart';
import '../widgets/entry_card.dart';
import '../widgets/glass.dart';
import '../widgets/mochi_mascot.dart';

/// Sites split for the picker: browsable sites first-class,
/// jar/unknown sites folded away (never a full screen of grey).
final _siteLowerName = Expando<String>('siteLowerName');
final _siteNameWidth = Expando<double>('siteNameWidth');

typedef SitePickerGroups = ({
  List<VodSite> available,
  List<VodSite> unavailable,

  /// Auto-hidden sites （自动屏蔽不可用）: jar/JS sites whose
  /// support switch is off and health-confirmed dead sites.
  /// Excluded from the available
  /// list/count; shown folded so they can be viewed/restored.
  List<VodSite> shielded,
});

/// A jar site that declares a jar: browsable directly while
/// Spider jar support is on (default since v0.21, no
/// confirmation). Jar sites without a jar URL stay unavailable.
bool isUnlockableJarSite(VodSite site) =>
    site.kind == SiteKind.jar && site.jarUrl.isNotEmpty;

/// Group + order sites for the picker: query filters by name
/// (case-insensitive). Jar sites with a declared jar count as
/// available (tap to use directly) instead of greyed-out
/// unavailable; with the master switch off they are shielded
/// via [lockedKeys] under 自动屏蔽. With [healthOf], the available
/// group orders favorites > 已验证能播 > 有资源未验播 > 待测 >
/// 无资源 (latency inside the first two); [onlyPlayable] keeps
/// only fresh 已验证能播 sites and
/// hides the unavailable group. Pure so the grouping is
/// unit-testable without seeding an AppState.
SitePickerGroups groupSitesForPicker(
  List<VodSite> sites, {
  required Set<String> favoriteKeys,
  String query = '',
  bool jarEnabled = false,
  SiteHealthLookup? healthOf,
  bool onlyPlayable = false,
  DateTime? now,
  bool autoHideUnavailable = false,
  Set<String> lockedKeys = const {},
}) {
  final q = query.trim().toLowerCase();
  // v0.28.37: lowercased names cached per site instance; regrouping
  // on every health verdict re-lowercased up to ~1400 names.
  String lowerName(VodSite site) =>
      _siteLowerName[site] ??= site.name.toLowerCase();
  final at = now ?? DateTime.now();
  bool playable(VodSite site) =>
      healthOf != null &&
      siteHealthTier(healthOf(site), at, const Duration(hours: 6)) == 0;
  // Only a fresh noResource verdict shields a site; pending /
  // hasContent （超时、未验播） stay visible — never removed untested.
  bool confirmedDead(VodSite site) =>
      healthOf != null &&
      siteHealthTier(healthOf(site), at, const Duration(hours: 6)) ==
          SiteHealthLevel.noResource.index;
  final available = <VodSite>[];
  final unavailable = <VodSite>[];
  final shielded = <VodSite>[];
  for (final site in sites) {
    if (q.isNotEmpty && !lowerName(site).contains(q)) continue;
    final usable =
        site.supportedWhen(jarEnabled: jarEnabled) || isUnlockableJarSite(site);
    if (onlyPlayable && !playable(site)) {
      // Still surface shielded hits under search so a locked/dead
      // site remains findable and restorable.
      if (autoHideUnavailable &&
          (lockedKeys.contains(site.key) || confirmedDead(site))) {
        shielded.add(site);
      }
      continue;
    }
    if (autoHideUnavailable &&
        usable &&
        (lockedKeys.contains(site.key) || confirmedDead(site))) {
      shielded.add(site);
      continue;
    }
    (usable ? available : unavailable).add(site);
  }
  void favoritesFirst(List<VodSite> list) {
    // Dart's sort is not stable; decorate with the original index.
    final indexed = [for (var i = 0; i < list.length; i++) (i, list[i])]
      ..sort((a, b) {
        final fa = favoriteKeys.contains(a.$2.key) ? 0 : 1;
        final fb = favoriteKeys.contains(b.$2.key) ? 0 : 1;
        return fa != fb ? fa.compareTo(fb) : a.$1.compareTo(b.$1);
      });
    list.setAll(0, [for (final e in indexed) e.$2]);
  }

  if (healthOf != null) {
    final sorted = sortSitesByHealth(
      available,
      favoriteKeys: favoriteKeys,
      healthOf: healthOf,
      now: at,
    );
    available.setAll(0, sorted);
  } else {
    favoritesFirst(available);
  }
  favoritesFirst(unavailable);
  favoritesFirst(shielded);
  return (
    available: available,
    unavailable: onlyPlayable ? const <VodSite>[] : unavailable,
    shielded: shielded,
  );
}

/// Category chips to show for a site: the config-declared whitelist
/// (`categories`, matched by name or id) when non-empty, else all.
/// 「最新」 is added by the caller and always shown.
List<MacCmsCategory> visibleSiteCategories(
  List<MacCmsCategory> categories,
  List<String> whitelist,
) {
  if (whitelist.isEmpty) return categories;
  final allowed = whitelist.map((e) => e.trim()).toSet();
  return [
    for (final c in categories)
      if (allowed.contains(c.name) || allowed.contains(c.id)) c,
  ];
}

/// Sort dimension of the VOD content filter (v0.20). [latest]
/// keeps the site's own order (采集站 list order is recency).
enum VodSort {
  latest('最新'),
  rating('评分最高'),
  year('年份最新');

  const VodSort(this.label);
  final String label;
}

/// Content filter on top of the site category (v0.20): 类型 /
/// 地区 / 年份 / 排序. Sent to the site as extend hints when the
/// protocol carries them (see SiteClient.listFiltered) and always
/// re-applied locally via [applyVodContentFilter], so sites that
/// ignore the hints still filter correctly on loaded entries.
class VodContentFilter {
  const VodContentFilter({
    this.type,
    this.area,
    this.year,
    this.sort = VodSort.latest,
  });

  /// 类型： matched against MediaEntry.group (site type_name /
  /// vod_class), options derived from loaded entries.
  final String? type;

  /// 地区： matched against the 「地区：X」 description line the
  /// parsers keep from vod_area (plus group/description text).
  final String? area;

  /// 年份： '2024' exact, or [olderYearValue] for the ≤ bucket.
  final String? year;
  final VodSort sort;

  static const olderYearValue = 'older';

  bool get isActive =>
      type != null || area != null || year != null || sort != VodSort.latest;

  VodContentFilter copyWith({
    String? Function()? type,
    String? Function()? area,
    String? Function()? year,
    VodSort? sort,
  }) => VodContentFilter(
    type: type == null ? this.type : type(),
    area: area == null ? this.area : area(),
    year: year == null ? this.year : year(),
    sort: sort ?? this.sort,
  );

  /// Extend-style map for SiteClient.listFiltered. Keys are the
  /// common CatVod/drpy filter keys; sort travels as `by`
  /// (time/score/year are the usual drpy values) and only when it
  /// differs from the site default. The ≤ year bucket has no
  /// single server value, so it stays local-only.
  Map<String, String> toExtend() => {
    'class': ?type,
    'area': ?area,
    if (year != null && year != olderYearValue) 'year': year!,
    if (sort != VodSort.latest) 'by': sort == VodSort.rating ? 'score' : 'year',
  };

  String yearLabel(int currentYear) =>
      year == olderYearValue ? '${currentYear - 8}及以前' : (year ?? '');

  @override
  bool operator ==(Object other) =>
      other is VodContentFilter &&
      other.type == type &&
      other.area == area &&
      other.year == year &&
      other.sort == sort;

  @override
  int get hashCode => Object.hash(type, area, year, sort);
}

/// Preset 地区 options (sites write vod_area in these spellings;
/// synonyms are folded in [applyVodContentFilter]).
const vodAreaOptions = [
  '大陆',
  '香港',
  '台湾',
  '美国',
  '英国',
  '日本',
  '韩国',
  '泰国',
  '印度',
  '其他',
];

const _areaSynonyms = <String, List<String>>{
  '大陆': ['大陆', '内地', '国产', '中国'],
  '香港': ['香港', '港产', '港剧'],
  '台湾': ['台湾', '台剧'],
  '美国': ['美国', '美剧'],
  '英国': ['英国', '英剧'],
  '日本': ['日本', '日剧', '日漫'],
  '韩国': ['韩国', '韩剧'],
  '泰国': ['泰国', '泰剧'],
  '印度': ['印度'],
};

int? _entryYear(MediaEntry e) {
  final m = RegExp(r'(19|20)\d{2}').firstMatch(e.year);
  return m == null ? null : int.tryParse(m.group(0)!);
}

double? _entryRating(MediaEntry e) {
  final v = double.tryParse(e.rating.trim());
  return (v == null || v <= 0) ? null : v;
}

/// Local half of the content filter. An entry whose field for an
/// active dimension is missing/unknown is never dropped （不误杀）:
/// it is kept after the entries that positively match, in
/// original relative order, and the filter sheet says so. Only
/// entries that positively contradict a dimension are removed.
/// Sorting is stable; unknown rating/year sorts last.
List<MediaEntry> applyVodContentFilter(
  List<MediaEntry> items,
  VodContentFilter filter, {
  int? currentYear,
}) {
  if (!filter.isActive) return items;
  final nowYear = currentYear ?? DateTime.now().year;
  // Per dimension: 1 = matches, 0 = unknown (keep, after matches),
  // -1 = contradicts (drop).
  int verdict(MediaEntry e) {
    var v = 1;
    void fold(int d) {
      if (d < 0) {
        v = -1;
      } else if (d == 0 && v > 0) {
        v = 0;
      }
    }

    if (filter.type != null) {
      final g = e.group.trim();
      fold(
        g.isEmpty || g == '未分组'
            ? 0
            : (g.contains(filter.type!) || filter.type!.contains(g))
            ? 1
            : -1,
      );
    }
    if (filter.area != null) {
      final hay = '${e.group} ${e.description}';
      final known = _areaSynonyms.values.any((syns) => syns.any(hay.contains));
      if (!known) {
        fold(0);
      } else if (filter.area == '其他') {
        final inPreset = _areaSynonyms.entries
            .where((en) => en.key != '其他')
            .any((en) => en.value.any(hay.contains));
        fold(inPreset ? -1 : 1);
      } else {
        fold(
          (_areaSynonyms[filter.area] ?? [filter.area!]).any(hay.contains)
              ? 1
              : -1,
        );
      }
    }
    if (filter.year != null) {
      final y = _entryYear(e);
      if (y == null) {
        fold(0);
      } else if (filter.year == VodContentFilter.olderYearValue) {
        fold(y <= nowYear - 8 ? 1 : -1);
      } else {
        fold('$y' == filter.year ? 1 : -1);
      }
    }
    return v;
  }

  final scored = <(int, int, MediaEntry)>[];
  for (var i = 0; i < items.length; i++) {
    final v = verdict(items[i]);
    if (v >= 0) scored.add((v, i, items[i]));
  }
  int sortKeyCompare(MediaEntry a, MediaEntry b) => switch (filter.sort) {
    VodSort.latest => 0,
    VodSort.rating => (_entryRating(b) ?? -1).compareTo(_entryRating(a) ?? -1),
    VodSort.year => (_entryYear(b) ?? -1).compareTo(_entryYear(a) ?? -1),
  };
  scored.sort((a, b) {
    if (a.$1 != b.$1) return b.$1.compareTo(a.$1); // matches first
    final s = sortKeyCompare(a.$3, b.$3);
    return s != 0 ? s : a.$2.compareTo(b.$2); // stable
  });
  return [for (final s in scored) s.$3];
}

/// 类型 options from loaded entries: distinct groups by frequency
/// (site name / 未分组 excluded by the caller passing [exclude]).
List<String> vodTypeOptions(
  List<MediaEntry> items, {
  Set<String> exclude = const {},
  int limit = 12,
}) {
  final counts = <String, int>{};
  for (final e in items) {
    final g = e.group.trim();
    if (g.isEmpty || g == '未分组' || exclude.contains(g)) continue;
    counts[g] = (counts[g] ?? 0) + 1;
  }
  final sorted = counts.keys.toList()
    ..sort((a, b) {
      final c = counts[b]!.compareTo(counts[a]!);
      return c != 0 ? c : a.compareTo(b);
    });
  return sorted.take(limit).toList();
}

/// Horizontal swipe decision (v0.20), shared by the shell tab
/// swipe and the VOD category swipe: only a clearly horizontal
/// gesture counts — displacement > 60dp and the horizontal
/// component more than twice the vertical, so vertical scrolling
/// never triggers it. Returns +1 for a left swipe (advance to
/// the next tab/category), -1 for right, 0 for no swipe.
int horizontalSwipeDelta(Offset delta) {
  final dx = delta.dx;
  if (dx.abs() <= 60 || dx.abs() <= delta.dy.abs() * 2) return 0;
  return dx < 0 ? 1 : -1;
}

/// Next category id when swiping [delta] through [ids] (the chip
/// row order, 最新 = null first). Returns null when already at
/// the edge in that direction — the caller then lets the swipe
/// fall through to switching the bottom tab instead. Note the
/// return is a record because null is also a valid category id.
({String? id})? swipeCategoryTarget(
  List<String?> ids,
  String? current,
  int delta,
) {
  final i = ids.indexOf(current);
  if (i < 0) return null;
  final next = i + delta;
  if (next < 0 || next >= ids.length) return null;
  return (id: ids[next]);
}

/// 类型/地区/年份/排序 editor inside the filter sheet (v0.20).
/// Stateless: the sheet owns the draft and applies it on 应用.
class VodContentFilterEditor extends StatelessWidget {
  const VodContentFilterEditor({
    super.key,
    required this.filter,
    required this.typeOptions,
    required this.onChanged,
    this.currentYear,
  });

  final VodContentFilter filter;

  /// 类型 options derived from loaded entries (may be empty).
  final List<String> typeOptions;
  final ValueChanged<VodContentFilter> onChanged;
  final int? currentYear;

  @override
  Widget build(BuildContext context) {
    final nowYear = currentYear ?? DateTime.now().year;
    final types = [
      ...typeOptions,
      if (filter.type != null && !typeOptions.contains(filter.type))
        filter.type!,
    ];
    final years = [
      for (var y = nowYear; y > nowYear - 8; y--) '$y',
      VodContentFilter.olderYearValue,
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '内容筛选',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
          ),
          _section(
            context,
            '类型',
            types.isEmpty
                ? const Text(
                    '当前列表暂无类型信息',
                    style: TextStyle(fontSize: 12.5, color: Colors.grey),
                  )
                : Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      _pill(
                        context,
                        '全部',
                        filter.type == null,
                        () => onChanged(filter.copyWith(type: () => null)),
                      ),
                      for (final t in types)
                        _pill(
                          context,
                          t,
                          filter.type == t,
                          () => onChanged(filter.copyWith(type: () => t)),
                        ),
                    ],
                  ),
          ),
          _section(
            context,
            '地区',
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _pill(
                  context,
                  '全部',
                  filter.area == null,
                  () => onChanged(filter.copyWith(area: () => null)),
                ),
                for (final a in vodAreaOptions)
                  _pill(
                    context,
                    a,
                    filter.area == a,
                    () => onChanged(filter.copyWith(area: () => a)),
                  ),
              ],
            ),
          ),
          _section(
            context,
            '年份',
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _pill(
                  context,
                  '全部',
                  filter.year == null,
                  () => onChanged(filter.copyWith(year: () => null)),
                ),
                for (final y in years)
                  _pill(
                    context,
                    y == VodContentFilter.olderYearValue
                        ? '${nowYear - 8}及以前'
                        : y,
                    filter.year == y,
                    () => onChanged(filter.copyWith(year: () => y)),
                  ),
              ],
            ),
          ),
          _section(
            context,
            '排序',
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final s in VodSort.values)
                  _pill(
                    context,
                    s.label,
                    filter.sort == s,
                    () => onChanged(filter.copyWith(sort: s)),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          const Text(
            '站点支持时走站点筛选，不支持时在本地对已加载内容筛选；'
            '站点未提供类型/地区/年份的条目会保留并排在后面。',
            style: TextStyle(fontSize: 11.5, color: Colors.grey),
          ),
        ],
      ),
    );
  }

  Widget _section(BuildContext context, String label, Widget child) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 6),
          child,
        ],
      ),
    );
  }

  Widget _pill(
    BuildContext context,
    String label,
    bool selected,
    VoidCallback onTap,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? scheme.primary : scheme.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.7),
              width: 0.5,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: selected ? Colors.white : const Color(0xFFB3B3B3),
            ),
          ),
        ),
      ),
    );
  }
}

/// Selected-filter chips under the header (v0.20), shown only
/// while a filter is active. Each chip clears its dimension;
/// 全部清除 resets everything.
class VodFilterChipsRow extends StatelessWidget {
  const VodFilterChipsRow({
    super.key,
    required this.filter,
    required this.onChanged,
    this.currentYear,
  });

  final VodContentFilter filter;
  final ValueChanged<VodContentFilter> onChanged;
  final int? currentYear;

  @override
  Widget build(BuildContext context) {
    final nowYear = currentYear ?? DateTime.now().year;
    final chips = <(String, VodContentFilter)>[
      if (filter.type != null)
        ('类型：${filter.type}', filter.copyWith(type: () => null)),
      if (filter.area != null)
        ('地区：${filter.area}', filter.copyWith(area: () => null)),
      if (filter.year != null)
        ('年份：${filter.yearLabel(nowYear)}', filter.copyWith(year: () => null)),
      if (filter.sort != VodSort.latest)
        ('排序：${filter.sort.label}', filter.copyWith(sort: VodSort.latest)),
    ];
    return SizedBox(
      height: 32,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
        children: [
          for (final (label, cleared) in chips)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: InputChip(
                label: Text(label, style: const TextStyle(fontSize: 12)),
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onDeleted: () => onChanged(cleared),
              ),
            ),
          TextButton(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              textStyle: const TextStyle(fontSize: 12),
            ),
            onPressed: () => onChanged(const VodContentFilter()),
            child: const Text('全部清除'),
          ),
        ],
      ),
    );
  }
}

/// Header height budget (v0.19, banner removed v0.21):
/// title/mode row 34 + site row 32 + category row 32 = 98dp.
/// The display toggles （按剧名聚合 / 隐藏无封面） no longer take
/// a row: they live behind the filter icon in the site row.
/// v0.20: a long current site name wraps to two lines, growing
/// the site row by ~3dp — budget 101.
const vodHeaderMaxHeight = 101.0;

/// Compact VOD header (v0.19): 「点播」 + 站点/本地订阅 segmented
/// toggle on one 34dp row, one 32dp site row (name · available
/// count · filter · favorite ·
/// search) and one 32dp category chip row. Pure/presentational
/// so its height is widget-testable without seeding an AppState.
class VodCompactHeader extends StatefulWidget {
  const VodCompactHeader({
    super.key,
    required this.siteMode,
    required this.hasSites,
    required this.onSiteModeChanged,
    this.siteName,
    this.supportedCount = 0,
    this.isFavoriteSite = false,
    this.onPickSite,
    this.onToggleFavoriteSite,
    this.onSearch,
    this.onFilter,
    this.filterActive = false,
    this.categories = const [],
    this.selectedCategoryId,
    this.onCategoryChanged,
    this.keyword = '',
    this.onClearKeyword,
  });

  final bool siteMode;
  final bool hasSites;
  final ValueChanged<bool> onSiteModeChanged;

  /// Non-null in site mode with a browsable site: shows the site
  /// row (and the category row when [categories]/[keyword] say so).
  final String? siteName;
  final int supportedCount;
  final bool isFavoriteSite;
  final VoidCallback? onPickSite;
  final VoidCallback? onToggleFavoriteSite;

  /// Null hides the search button (site cannot search).
  final VoidCallback? onSearch;
  final VoidCallback? onFilter;
  final bool filterActive;
  final List<({String? id, String label})> categories;
  final String? selectedCategoryId;
  final ValueChanged<String?>? onCategoryChanged;
  final String keyword;
  final VoidCallback? onClearKeyword;

  @override
  State<VodCompactHeader> createState() => _VodCompactHeaderState();
}

class _VodCompactHeaderState extends State<VodCompactHeader> {
  // Field forwarders so the build below reads as before.
  bool get siteMode => widget.siteMode;
  bool get hasSites => widget.hasSites;
  ValueChanged<bool> get onSiteModeChanged => widget.onSiteModeChanged;
  String? get siteName => widget.siteName;
  int get supportedCount => widget.supportedCount;
  bool get isFavoriteSite => widget.isFavoriteSite;
  VoidCallback? get onPickSite => widget.onPickSite;
  VoidCallback? get onToggleFavoriteSite => widget.onToggleFavoriteSite;
  VoidCallback? get onSearch => widget.onSearch;
  VoidCallback? get onFilter => widget.onFilter;
  bool get filterActive => widget.filterActive;
  List<({String? id, String label})> get categories => widget.categories;
  String? get selectedCategoryId => widget.selectedCategoryId;
  ValueChanged<String?>? get onCategoryChanged => widget.onCategoryChanged;
  String get keyword => widget.keyword;
  VoidCallback? get onClearKeyword => widget.onClearKeyword;

  /// Category chip row scroll (v0.20): when the selected category
  /// changes by swipe, scroll its pill into view.
  final _categoryScroll = ScrollController();
  final _selectedPillKey = GlobalKey();

  @override
  void didUpdateWidget(VodCompactHeader old) {
    super.didUpdateWidget(old);
    if (old.selectedCategoryId != widget.selectedCategoryId) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = _selectedPillKey.currentContext;
        if (ctx != null) {
          Scrollable.ensureVisible(
            ctx,
            alignment: 0.5,
            duration: const Duration(milliseconds: 200),
          );
        }
      });
    }
  }

  @override
  void dispose() {
    _categoryScroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 12, 0),
          child: SizedBox(
            height: 30,
            child: Row(
              children: [
                const Text(
                  '点播',
                  style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800),
                ),
                const Spacer(),
                if (hasSites)
                  Container(
                    height: 28,
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(
                      color: scheme.surface,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.7),
                        width: 0.5,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _modePill(context, '站点', siteMode, true),
                        _modePill(context, '本地订阅', !siteMode, false),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (siteName != null)
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 32),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: onPickSite,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 32),
                        child: Row(
                          children: [
                            Icon(
                              Icons.dns_rounded,
                              color: scheme.primary,
                              size: 17,
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                siteName!,
                                // Single line (v0.28.12): decorated
                                // names like 🐮【更新日期:…】🐮 used
                                // to wrap and push the grid down.
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 14.5,
                                  height: 1.2,
                                ),
                              ),
                            ),
                            const Icon(Icons.arrow_drop_down_rounded, size: 18),
                            Text(
                              '共 $supportedCount 个可用',
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                fontSize: 11,
                                color: scheme.onSurface.withValues(alpha: 0.65),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (onFilter != null)
                    VodHeaderIconButton(
                      tooltip: '筛选（类型 / 地区 / 年份 / 排序 / 显示）',
                      icon: Icons.tune_rounded,
                      active: filterActive,
                      onPressed: onFilter,
                    ),
                  VodHeaderIconButton(
                    tooltip: isFavoriteSite ? '取消常用' : '设为常用置顶',
                    icon: isFavoriteSite
                        ? Icons.star_rounded
                        : Icons.star_border_rounded,
                    iconColor: isFavoriteSite ? const Color(0xFFB9974F) : null,
                    onPressed: onToggleFavoriteSite,
                  ),
                  // Aggregate search entry (v0.28.23): search one
                  // film/series across all sites, distinct from
                  // the in-site keyword search below.
                  VodHeaderIconButton(
                    tooltip: '聚合搜索（跨站搜电影/电视剧）',
                    icon: Icons.travel_explore_rounded,
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const SearchPage()),
                    ),
                  ),
                  if (onSearch != null)
                    VodHeaderIconButton(
                      tooltip: '站内搜索',
                      icon: Icons.search_rounded,
                      onPressed: onSearch,
                    ),
                ],
              ),
            ),
          ),
        if (siteName != null && (keyword.isNotEmpty || categories.isNotEmpty))
          Container(
            height: 32,
            margin: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: const Color(0xFF1A1A1A),
              borderRadius: BorderRadius.circular(10),
            ),
            child: ListView(
              controller: _categoryScroll,
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 2),
              children: [
                if (keyword.isNotEmpty)
                  _pill(
                    context,
                    '搜索：$keyword',
                    selected: true,
                    onTap: onClearKeyword,
                    trailingIcon: Icons.close_rounded,
                  )
                else
                  for (final c in categories)
                    _pill(
                      context,
                      c.label,
                      key: selectedCategoryId == c.id ? _selectedPillKey : null,
                      selected: selectedCategoryId == c.id,
                      onTap: () => onCategoryChanged?.call(c.id),
                    ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _modePill(
    BuildContext context,
    String label,
    bool selected,
    bool value,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: () => onSiteModeChanged(value),
        child: Container(
          height: 24,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          decoration: BoxDecoration(
            color: selected ? const Color(0xFF333333) : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: selected ? Colors.white : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }

  Widget _pill(
    BuildContext context,
    String label, {
    Key? key,
    required bool selected,
    VoidCallback? onTap,
    IconData? trailingIcon,
  }) {
    return Padding(
      key: key,
      padding: const EdgeInsets.only(right: 16),
      child: Semantics(
        button: true,
        selected: selected,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Container(
            height: 32,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 2),
            // v0.28.26 Netflix 风二：文字标签，选中白色 + 红色下划线，
            // 未选中灰色，无色块无阴影。
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: selected ? MochiColors.netflixRed : Colors.transparent,
                  width: 2.5,
                ),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: selected ? Colors.white : const Color(0xFFB3B3B3),
                  ),
                ),
                if (trailingIcon != null) ...[
                  const SizedBox(width: 3),
                  Icon(
                    trailingIcon,
                    size: 13,
                    color: selected ? Colors.white : const Color(0xFFB3B3B3),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 32dp header icon button (v0.19; MochiIconButton is 40dp).
/// [active] shows a dot, e.g. a display filter is on.
class VodHeaderIconButton extends StatelessWidget {
  const VodHeaderIconButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.iconColor,
    this.active = false,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;
  final Color? iconColor;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final button = InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onPressed,
      child: SizedBox(
        width: 32,
        height: 32,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Icon(icon, size: 19, color: iconColor ?? scheme.onSurface),
            if (active)
              Positioned(
                right: 5,
                top: 5,
                child: Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: scheme.primary,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
  }
}

/// Browsing-context snapshot taken before opening an entry
/// from the 点播 tab. Playback / cross-source resolution can
/// change the effective current site behind the player's back
/// (a fresh noResource verdict makes [AppState.currentSite]
/// fall back to another site; a rebuild under the player then
/// reloads that site and the category the user was browsing
/// is gone). The snapshot is restored verbatim when the
/// player / resolve dialog returns, so a failed playback
/// lands back on the same site, category, keyword and page.
class VodBrowseSnapshot {
  VodBrowseSnapshot({
    required this.siteKey,
    required this.loadedSiteKey,
    required this.categoryId,
    required List<MacCmsCategory> categories,
    required List<MediaEntry> items,
    required this.page,
    required this.pageCount,
    required this.keyword,
    required this.siteMode,
    required this.group,
    required this.sourceId,
    required this.siteError,
  }) : categories = List.of(categories),
       items = List.of(items);

  /// Effective current site at tap time (null in local mode
  /// with no browsable site).
  final String? siteKey;

  /// Site whose list is currently loaded; restoring it keeps
  /// the lazy-load guard from reloading (and clearing) the
  /// restored grid.
  final String? loadedSiteKey;
  final String? categoryId;
  final List<MacCmsCategory> categories;
  final List<MediaEntry> items;
  final int page;
  final int pageCount;
  final String keyword;
  final bool siteMode;

  /// Local-mode grouping, restored alongside the site context.
  final String? group;
  final String? sourceId;
  final String? siteError;
}

/// Whether the live browsing context drifted away from
/// [snapshot] while an entry was open (site switched by
/// cross-source / health fallback, category or keyword
/// cleared, loaded marker lost). Pure for unit tests.
bool vodBrowseNeedsRestore(
  VodBrowseSnapshot snapshot, {
  required String? currentSiteKey,
  required String? loadedSiteKey,
  required String? categoryId,
  required String keyword,
  required bool siteMode,
}) =>
    snapshot.siteKey != currentSiteKey ||
    snapshot.loadedSiteKey != loadedSiteKey ||
    snapshot.categoryId != categoryId ||
    snapshot.keyword != keyword ||
    snapshot.siteMode != siteMode;

/// VOD tab. When the user's TVBox source carries browsable sites
/// (采集/远程/XPath/JS规则/探测 — everything except spider jars),
/// this browses the current site for real: categories, paged poster
/// grid, in-site search, detail episodes on tap. Sites load lazily —
/// only the selected one is ever requested. Plain subscription VOD
/// remains available via the 本地订阅 toggle.
class VodTab extends StatefulWidget {
  const VodTab({super.key, required this.onGoSources, this.swipeRegistrar});
  final VoidCallback onGoSources;

  /// Shell tab-swipe integration (v0.20): the shell owns the
  /// horizontal-swipe listener for the whole body; while 点播 is
  /// the visible tab it first offers the swipe to the handler
  /// registered here (switch category chip), and only switches
  /// the bottom tab when the handler declines (local mode,
  /// searching, or already at the first/last category).
  final void Function(bool Function(int delta)? handler)? swipeRegistrar;

  @override
  State<VodTab> createState() => _VodTabState();
}

class _VodTabState extends State<VodTab> {
  bool _siteMode = true;
  String? _group;
  String? _sourceId;

  // Site browsing state
  String? _loadedSiteKey;
  List<MacCmsCategory> _categories = [];
  String? _categoryId;
  List<MediaEntry> _items = [];
  int _page = 1;
  int _pageCount = 1;
  bool _loadingSite = false;
  bool _loadingMore = false;

  /// Load generation (v0.28.11): every site load (manual pick,
  /// category/filter reload, auto-fallback step) takes the next
  /// generation; async completions from an older generation are
  /// discarded instead of writing the previous site's items /
  /// error / auto-switch over the site the user just picked.
  /// Switching while a load is in flight supersedes it — the old
  /// code dropped the new load entirely (`if (_loadingSite)
  /// return`) and let the stale load finish into the new site.
  int _siteLoadGen = 0;
  String? _loadingSiteKey;
  String? _siteError;

  /// 「X 加载失败，已切换到 Y」 after an automatic fallback; stays
  /// until dismissed or the user picks a site manually.
  String? _autoSwitchNotice;
  bool _suspectNoticeDismissed = false;

  /// Site the user just picked manually: its first load must not
  /// auto-switch away (explicit choice wins; the error page offers
  /// 换站点 instead). Auto-fallback is for a dead current site on
  /// entry, not for overriding a deliberate pick.
  String? _manualSiteKey;

  /// Auto-switch circuit breaker (v0.28.17): the v0.28.16 log
  /// shows collectProbe fail → auto-switch → empty home →
  /// restart, repeatedly. After an auto-switch chain fails
  /// outright, auto-fallback cools down for 5 minutes (error
  /// page instead of another chain); a collectProbe first
  /// failure gets exactly one switch, never a chain.
  DateTime? _autoSwitchCooldownUntil;
  String _keyword = '';
  final _scroll = ScrollController();

  /// Entries currently open above this tab (resolve dialog /
  /// player). While > 0 the lazy site load must not fire from
  /// a rebuild under the player: a health-verdict change can
  /// move [AppState.currentSite] mid-playback, and reloading
  /// then would clear the category grid (and compete with
  /// playback for the serial jar queue). The snapshot taken
  /// at tap time is restored when the entry closes.
  int _entryOpenDepth = 0;

  /// 类型/地区/年份/排序 content filter (v0.20), shared by site
  /// and local mode; committed from the filter sheet or cleared
  /// from the chip row under the header.
  VodContentFilter _contentFilter = const VodContentFilter();

  /// Pages auto-loaded because the local filter left the grid
  /// too short to scroll (capped, reset on filter/category/site
  /// change) — otherwise a strict filter on page 1 would strand
  /// the user with no way to reach page 2.
  int _filterAutoLoads = 0;

  @override
  void initState() {
    super.initState();
    widget.swipeRegistrar?.call(_handleCategorySwipe);
    _scroll.addListener(() {
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 600) {
        _loadMore();
      }
    });
  }

  @override
  void dispose() {
    widget.swipeRegistrar?.call(null);
    _scroll.dispose();
    super.dispose();
  }

  /// Offered a shell horizontal swipe (v0.20): switch to the
  /// neighbouring category chip. Declines (false → shell switches
  /// the bottom tab) in local mode, while searching, with no
  /// categories, or at the first/last category — so swiping past
  /// the last category lands on 直播， and right from 最新 lands
  /// on 首页.
  bool _handleCategorySwipe(int delta) {
    if (!mounted || !_siteMode || _keyword.isNotEmpty) return false;
    final site = context.read<AppState>().currentSite;
    if (site == null) return false;
    final visible = visibleSiteCategories(_categories, site.categories);
    if (visible.isEmpty && site.categories.isEmpty) return false;
    final ids = <String?>[null, for (final c in visible) c.id];
    final target = swipeCategoryTarget(ids, _categoryId, delta);
    if (target == null) return false;
    _siteLoadGen++; // supersede in-flight load (v0.28.11)
    setState(() {
      _categoryId = target.id;
      _loadedSiteKey = null;
      _loadingSite = false;
      _loadingSiteKey = null;
      _filterAutoLoads = 0;
    });
    return true;
  }

  /// Commit a content-filter change: site mode reloads page 1 so
  /// the extend hints reach the site; local mode just re-filters.
  void _commitContentFilter(VodContentFilter filter) {
    if (filter == _contentFilter) return;
    if (_siteMode && _keyword.isEmpty) _siteLoadGen++;
    setState(() {
      _contentFilter = filter;
      _filterAutoLoads = 0;
      if (_siteMode && _keyword.isEmpty) {
        _loadedSiteKey = null;
        _loadingSite = false;
        _loadingSiteKey = null;
      }
    });
  }

  /// Load the current site's home. On failure (home load only —
  /// category/search failures keep their context and error page),
  /// automatically switch to the best fallback: fresh verified-ok
  /// sites first, else supported sites in list order, at most 3
  /// automatic attempts total. The error page shows only when
  /// every attempt failed. Real load results feed site health.
  Future<void> _loadSite(AppState state, VodSite site) async {
    final gen = ++_siteLoadGen;
    bool stale() => !mounted || gen != _siteLoadGen;
    // A content-filter reload is a deliberate interaction with
    // this site: never auto-switch away from it (v0.20).
    final autoFallback =
        _keyword.isEmpty &&
        _categoryId == null &&
        _manualSiteKey != site.key &&
        !_contentFilter.isActive &&
        (_autoSwitchCooldownUntil == null ||
            DateTime.now().isAfter(_autoSwitchCooldownUntil!));
    setState(() {
      _loadingSite = true;
      _loadingSiteKey = site.key;
      _siteError = null;
      _items = [];
      _page = 1;
      _pageCount = 1;
    });
    final tried = <String>{};
    final failures = <String>[];
    var current = site;
    try {
      while (true) {
        tried.add(current.key);
        // Non-content pseudo-site on entry （配置中心/更新日期）:
        // skip straight to a real candidate without recording a
        // failure or showing a switch notice (v0.28.12). Manual
        // picks (autoFallback false) still open it.
        if (autoFallback && isNonContentSite(current)) {
          final candidates = fallbackCandidates(
            state.supportedSites,
            excludeKeys: {
              ...tried,
              if (state.crashSuspectSiteKey != null) state.crashSuspectSiteKey!,
            },
            healthOf: state.siteHealth.healthOf,
            now: DateTime.now(),
            limit: 1,
          );
          if (candidates.isEmpty) {
            setState(() => _siteError = '当前是「${current.name}」，没有可浏览的站点');
            return;
          }
          ErrorLog.breadcrumb(
            'site-load',
            '跳过非内容站点「${current.name}」→「${candidates.first.name}」',
          );
          await state.selectSite(candidates.first);
          if (stale()) return;
          current = candidates.first;
          continue;
        }
        if (mounted) setState(() => _loadedSiteKey = current.key);
        ErrorLog.breadcrumb(
          'site-load',
          '开始加载「${current.name}」kind=${current.kind.name} '
              'key=${current.key} gen=$gen',
        );
        final attemptKey = current.key;
        CrashMarker.begin('site', attemptKey, current.name, 'home');
        final start = DateTime.now();
        try {
          final client = state.siteClient(current);
          CrashMarker.stage('site', attemptKey, 'categories');
          // Categories are optional chrome: 3s cap, never block
          // the home list behind them (v0.28.12).
          final cats = await client
              .categories()
              .timeout(const Duration(seconds: 3))
              .catchError((_) => <MacCmsCategory>[]);
          if (stale()) return;
          CrashMarker.stage('site', attemptKey, 'home-list');
          // Per-attempt budget (v0.28.12): jar first load gets
          // 25s (download+Init), HTTP 12s; the chain no longer
          // spins for minutes across 3 sites.
          final page = await _fetchPage(
            client,
            1,
          ).timeout(Duration(seconds: isCodeExecSite(current) ? 25 : 12));
          if (stale()) return;
          if (autoFallback && page.items.isEmpty) {
            // An empty home page is a dead site for browsing
            // purposes; fall through to the fallback path.
            throw Exception('首页无内容');
          }
          state.siteHealth.recordResult(
            current,
            ok: true,
            latencyMs: DateTime.now().difference(start).inMilliseconds,
          );
          // Persist only the site that actually loaded.
          if (autoFallback) await state.selectSite(current);
          ErrorLog.breadcrumb(
            'site-load',
            '「${current.name}」加载完成 ${page.items.length} 条 '
                '${DateTime.now().difference(start).inMilliseconds}ms',
          );
          setState(() {
            _categories = cats.isNotEmpty ? cats : page.categories;
            _items = page.items;
            _page = page.page;
            _pageCount = page.pageCount;
          });
          return;
        } catch (e) {
          if (stale()) return;
          // MyPan host errors carry the drive diagnostic
          // (HTTP/code/form) — 48 chars hid exactly the part
          // needed to tell 未登录 from 接口拒绝 (v0.28.32).
          final reason = readableHealthReason(
            e,
            maxLength: isMyPanSite(current) ? 240 : 48,
          );
          ErrorLog.breadcrumb('site-load', '「${current.name}」加载失败：$reason');
          failures.add('「${current.name}」$reason');
          state.siteHealth.recordResult(current, ok: false, reason: reason);
          // v0.28.17: collectProbe first failure → one switch
          // max (tried cap 2), other sites keep the 3-attempt
          // chain. A chain that still fails trips the cooldown.
          final maxTried = site.kind == SiteKind.collectProbe ? 2 : 3;
          final candidates = autoFallback && tried.length < maxTried
              ? fallbackCandidates(
                  state.supportedSites,
                  excludeKeys: {
                    ...tried,
                    // Never auto-fall-back into the site the last
                    // process died loading (crash-loop breaker).
                    if (state.crashSuspectSiteKey != null)
                      state.crashSuspectSiteKey!,
                    // Never auto-switch INTO a collectProbe site:
                    // probing is the slowest, least certain kind
                    // and was the head of the crash chain.
                    for (final s in state.supportedSites)
                      if (s.kind == SiteKind.collectProbe) s.key,
                  },
                  healthOf: state.siteHealth.healthOf,
                  now: DateTime.now(),
                  limit: maxTried - tried.length,
                )
              : const <VodSite>[];
          if (candidates.isEmpty) {
            if (autoFallback && tried.length > 1) {
              _autoSwitchCooldownUntil = DateTime.now().add(
                const Duration(minutes: 5),
              );
              ErrorLog.breadcrumb('site-load', '自动切换链失败，熔断 5 分钟（不再连环切换）');
            }
            setState(
              () => _siteError = failures.length == 1
                  ? '站点「${current.name}」加载失败：$reason'
                  : '已自动尝试 ${failures.length} 个站点均加载失败：'
                        '${failures.join('；')}',
            );
            return;
          }
          final next = candidates.first;
          final notice = '「${current.name}」加载失败，已切换到「${next.name}」';
          ErrorLog.breadcrumb('site-load', '自动切换：$notice');
          setState(() {
            _autoSwitchNotice = notice;
            _categories = [];
          });
          // Notice row only (v0.28.12): the duplicate SnackBar
          // stacked with the row + screening bar in screenshots.
          await state.selectSite(next, persist: false);
          if (stale()) return;
          current = next;
        } finally {
          CrashMarker.end('site', attemptKey);
        }
      }
    } finally {
      // Only the current generation owns the loading flag; a
      // superseded load must not clear the new load's spinner.
      if (mounted && gen == _siteLoadGen) {
        setState(() {
          _loadingSite = false;
          _loadingSiteKey = null;
        });
      }
    }
  }

  /// One page of the current view: search, or category list with
  /// the content filter as extend hints (v0.20). If a filtered
  /// request comes back empty, retry once without the hints —
  /// some sites reject filter keys/values they don't define, and
  /// the local filter still applies to the unfiltered page. (A
  /// genuinely empty filtered result costs one extra request.)
  Future<MacCmsPage> _fetchPage(SiteClient client, int page) async {
    if (_keyword.isNotEmpty) return client.search(_keyword, page: page);
    final extend = _contentFilter.toExtend();
    final result = await client.listFiltered(
      typeId: _categoryId,
      page: page,
      filter: extend.isEmpty ? null : extend,
    );
    if (result.items.isEmpty && extend.isNotEmpty) {
      return client.list(typeId: _categoryId, page: page);
    }
    return result;
  }

  Future<void> _loadMore() async {
    final state = context.read<AppState>();
    final site = state.currentSite;
    if (site == null ||
        _loadingMore ||
        _loadingSite ||
        _page >= _pageCount ||
        !_siteMode) {
      return;
    }
    setState(() => _loadingMore = true);
    final gen = _siteLoadGen;
    final siteKey = site.key;
    try {
      final client = state.siteClient(site);
      final next = await _fetchPage(client, _page + 1);
      // Site switched mid-page: never append the old site's page
      // to the new site's grid (v0.28.11).
      if (!mounted || gen != _siteLoadGen || _loadedSiteKey != siteKey) {
        return;
      }
      setState(() {
        _items = [..._items, ...next.items];
        _page = next.page;
        _pageCount = next.pageCount;
      });
    } catch (_) {
      // Keep what we have; user can scroll again to retry.
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  VodBrowseSnapshot _captureBrowseSnapshot(AppState state) => VodBrowseSnapshot(
    siteKey: state.currentSite?.key,
    loadedSiteKey: _loadedSiteKey,
    categoryId: _categoryId,
    categories: _categories,
    items: _items,
    page: _page,
    pageCount: _pageCount,
    keyword: _keyword,
    siteMode: _siteMode,
    group: _group,
    sourceId: _sourceId,
    siteError: _siteError,
  );

  /// Run [open] (resolve dialog and/or player) with the
  /// browsing context snapshotted first and restored after,
  /// however it ends — success, playback failure, cancel.
  Future<void> _openWithBrowseRestore(
    AppState state,
    Future<void> Function() open,
  ) async {
    final snapshot = _captureBrowseSnapshot(state);
    _entryOpenDepth++;
    try {
      await open();
    } finally {
      try {
        await _restoreBrowseSnapshot(state, snapshot);
      } finally {
        _entryOpenDepth--;
        // Let build re-evaluate the lazy load now the guard
        // is down (only fires when the snapshot itself had
        // nothing loaded yet).
        if (mounted) setState(() {});
      }
    }
  }

  Future<void> _restoreBrowseSnapshot(
    AppState state,
    VodBrowseSnapshot snapshot,
  ) async {
    if (!mounted) return;
    // The snapshot site left the catalog while playing
    // (source removed): keep whatever is current instead of
    // resurrecting a dead grid.
    VodSite? site;
    if (snapshot.siteKey != null) {
      site = state.allSites.where((s) => s.key == snapshot.siteKey).firstOrNull;
      if (site == null) return;
    }
    final drifted = vodBrowseNeedsRestore(
      snapshot,
      currentSiteKey: state.currentSite?.key,
      loadedSiteKey: _loadedSiteKey,
      categoryId: _categoryId,
      keyword: _keyword,
      siteMode: _siteMode,
    );
    // Supersede any load a rebuild under the player started;
    // its late completion must not overwrite the restore.
    _siteLoadGen++;
    if (site != null && state.currentSite?.key != site.key) {
      // Session override, not persist: the site may have been
      // dropped as current by a fresh noResource verdict, in
      // which case re-persisting the same key still falls
      // back in the currentSite getter. The override pins
      // the site the user was browsing for this session; a
      // manual pick later clears it as usual.
      _manualSiteKey = site.key;
      await state.selectSite(site, persist: false);
      if (!mounted) return;
    }
    setState(() {
      _siteMode = snapshot.siteMode;
      _group = snapshot.group;
      _sourceId = snapshot.sourceId;
      _categoryId = snapshot.categoryId;
      _categories = List.of(snapshot.categories);
      _items = List.of(snapshot.items);
      _page = snapshot.page;
      _pageCount = snapshot.pageCount;
      _keyword = snapshot.keyword;
      // Restored loaded marker == restored site: build's
      // lazy-load guard stays quiet, no reload, no clearing.
      _loadedSiteKey = snapshot.loadedSiteKey;
      _siteError = snapshot.siteError;
      _loadingSite = false;
      _loadingSiteKey = null;
      _loadingMore = false;
      _filterAutoLoads = 0;
    });
    if (drifted) {
      ErrorLog.breadcrumb(
        'browse-restore',
        '播放返回后恢复点播上下文 site=${snapshot.siteKey} '
            'category=${snapshot.categoryId} keyword=${snapshot.keyword}',
      );
    }
  }

  Future<void> _openSiteEntry(AppState state, MediaEntry entry) async {
    // 配置中心 card (Vod action): never detail/playback — hand
    // the action string to spider.action() (TVBox contract).
    // Its list result intentionally replaces the grid, so no
    // browse snapshot/restore wraps it.
    if (entry.isAction) {
      await _openActionEntry(state, entry);
      return;
    }
    await _openWithBrowseRestore(state, () async {
      if (entry.hasPlayableAddress) {
        await openPlayer(context, entry);
        return;
      }
      // Cancellable (v0.28.29): 取消/返回只关弹窗，底层 detail
      // 结果丢弃，不误 pop 列表页；弹窗先画一帧再解析。
      try {
        final full = await showCancellableResolveDialog<MediaEntry>(
          context,
          label: '正在获取播放地址，失败将搜寻其它源…',
          task: () => state.resolveEntryWithCrossSource(entry),
        );
        if (!mounted || full == null) return;
        await openPlayer(context, full);
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已搜寻其它源仍失败：${humanizeNetworkError(e)}')),
        );
      }
    });
  }

  /// spider.action() dispatch for a 配置中心 card. Result
  /// priority web > list > msg (msg also shown alongside the
  /// others when present). The web page （扫码登录） opens in the
  /// existing native WebView (SniffActivity via SniffService —
  /// CloudLoginActivity is allow-listed to official drive hosts
  /// only, so it cannot take a spider-supplied URL); media hits
  /// it records are irrelevant here and discarded. Result.web
  /// cookie/mode are parsed but not injectable through that
  /// channel yet.
  Future<void> _openActionEntry(AppState state, MediaEntry entry) async {
    void snack(String message) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }

    final site = entry.siteKey.isNotEmpty
        ? state.allSites.where((s) => s.key == entry.siteKey).firstOrNull ??
              state.currentSite
        : state.currentSite;
    if (site == null) {
      snack('没有可用的站点，无法打开「${entry.title}」');
      return;
    }
    final client = state.siteClient(site);
    if (client is! SpiderJarClient) {
      snack('「${entry.title}」需要 spider jar 站点，当前站点不支持配置中心');
      return;
    }
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 16),
            Text('正在打开配置中心…'),
          ],
        ),
      ),
    );
    SpiderActionResult result;
    try {
      result = await client.action(entry.action);
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context).pop();
      snack('配置中心打开失败：${humanizeNetworkError(e)}');
      return;
    }
    if (!mounted) return;
    Navigator.of(context).pop();
    final web = result.web;
    if (web != null) {
      if (result.msg.isNotEmpty) snack(result.msg);
      try {
        await SniffService().webViewScrape(web.url, userAgent: web.userAgent);
      } catch (e) {
        snack('打开登录页失败：${humanizeNetworkError(e)}');
      }
      return;
    }
    if (result.hasList) {
      // Refresh the grid with the returned Vod list (folder-style
      // 配置中心 navigation); single page, no pagination.
      _siteLoadGen++;
      setState(() {
        _items = result.items;
        _page = 1;
        _pageCount = 1;
        _siteError = null;
      });
      if (result.msg.isNotEmpty) snack(result.msg);
      return;
    }
    snack(result.msg.isNotEmpty ? result.msg : '「${entry.title}」没有返回内容');
  }

  Future<void> _showSitePicker(AppState state) async {
    // Recent picks + remembered scroll position (v0.21) must be
    // loaded before the sheet's first frame so it opens already
    // positioned (remembered spot, else at the current site).
    await SitePickerSession.ensureLoaded();
    if (!mounted) return;
    final chosen = await showModalBottomSheet<VodSite>(
      context: context,
      isScrollControlled: true,
      // Keep the sheet (and its title) below the status bar even
      // when it grows to full height.
      useSafeArea: true,
      builder: (_) => _SitePickerSheet(state: state),
    );
    // No automatic probing on picker open/close: site checks
    // run only from the explicit 测速 tap inside the picker.
    if (chosen != null && mounted) {
      _manualSiteKey = chosen.key;
      // Supersede any in-flight load now (v0.28.11): its late
      // completion/fallback must not overwrite this pick.
      _siteLoadGen++;
      await state.selectSite(chosen);
      if (!mounted) return;
      setState(() {
        _categoryId = null;
        _keyword = '';
        _loadedSiteKey = null;
        _autoSwitchNotice = null;
        _loadingSite = false;
        _loadingSiteKey = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final site = state.currentSite;
    final hasSites = state.allSites.isNotEmpty;
    if (hasSites &&
        _siteMode &&
        site != null &&
        _entryOpenDepth == 0 &&
        _loadedSiteKey != site.key) {
      // Lazy: only the current site is requested, on first view.
      // (_loadingSite guard: auto-fallback changes the current site
      // mid-load and drives the next attempt itself. The
      // _entryOpenDepth guard keeps a rebuild under the player
      // from reloading — and clearing — the browsed category
      // when playback moves the effective current site.)
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            _entryOpenDepth == 0 &&
            _loadedSiteKey != site.key &&
            _loadingSiteKey != site.key) {
          _loadSite(state, site);
        }
      });
    }
    final showSite = hasSites && _siteMode && site != null;
    // Config whitelist (`categories`) narrows the chips; 最新 stays.
    final visibleCategories = showSite
        ? visibleSiteCategories(_categories, site.categories)
        : const <MacCmsCategory>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        VodCompactHeader(
          siteMode: _siteMode,
          hasSites: hasSites,
          onSiteModeChanged: (v) => setState(() => _siteMode = v),
          siteName: showSite ? site.name : null,
          supportedCount: state.supportedSites.length,
          isFavoriteSite: showSite && state.isFavoriteSite(site),
          onPickSite: () => _showSitePicker(state),
          onToggleFavoriteSite: showSite
              ? () => state.toggleFavoriteSite(site)
              : null,
          // Config says this site cannot search: no button at all
          // rather than a search that always comes back empty.
          onSearch: showSite && site.searchable
              ? () async {
                  final kw = await showDialog<String>(
                    context: context,
                    builder: (_) => _KeywordDialog(initial: _keyword),
                  );
                  if (kw != null && mounted) {
                    _siteLoadGen++;
                    setState(() {
                      _keyword = kw.trim();
                      _loadedSiteKey = null;
                      _loadingSite = false;
                      _loadingSiteKey = null;
                    });
                  }
                }
              : null,
          onFilter: () => _showFilterSheet(state),
          filterActive:
              _contentFilter.isActive ||
              state.settings.aggregateByTitle ||
              state.settings.hideNoPosterOrDead,
          categories: [
            if (visibleCategories.isNotEmpty ||
                site?.categories.isNotEmpty == true)
              (id: null, label: '最新'),
            for (final c in visibleCategories) (id: c.id, label: c.name),
          ],
          selectedCategoryId: _categoryId,
          onCategoryChanged: (id) {
            _siteLoadGen++;
            setState(() {
              _categoryId = id;
              _loadedSiteKey = null;
              _loadingSite = false;
              _loadingSiteKey = null;
              _filterAutoLoads = 0;
            });
          },
          keyword: _keyword,
          onClearKeyword: () {
            _siteLoadGen++;
            setState(() {
              _keyword = '';
              _loadedSiteKey = null;
              _loadingSite = false;
              _loadingSiteKey = null;
            });
          },
        ),
        // Selected content-filter chips (v0.20): only while a
        // filter is active, so the header keeps its v0.19 height
        // budget in the common case. Each chip clears its own
        // dimension; 全部清除 resets.
        if (_contentFilter.isActive)
          VodFilterChipsRow(
            filter: _contentFilter,
            onChanged: _commitContentFilter,
          ),
        if (!_suspectNoticeDismissed &&
            state.crashSuspectSiteName != null &&
            _siteMode)
          SizedBox(
            height: 28,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  const Icon(
                    Icons.warning_amber_rounded,
                    size: 15,
                    color: MochiColors.teal,
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      '上次在加载「${state.crashSuspectSiteName}」时闪退，'
                      '已跳过自动加载；可手动选择该站点重试',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  VodHeaderIconButton(
                    icon: Icons.close_rounded,
                    onPressed: () =>
                        setState(() => _suspectNoticeDismissed = true),
                  ),
                ],
              ),
            ),
          ),
        // One notice row at a time (v0.28.12): crash-suspect
        // outranks auto-switch; dismissing it reveals the next.
        if (_autoSwitchNotice != null &&
            _siteMode &&
            (_suspectNoticeDismissed || state.crashSuspectSiteName == null))
          SizedBox(
            height: 28,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  const Icon(
                    Icons.swap_horiz_rounded,
                    size: 15,
                    color: MochiColors.teal,
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      _autoSwitchNotice!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  VodHeaderIconButton(
                    icon: Icons.close_rounded,
                    onPressed: () => setState(() => _autoSwitchNotice = null),
                  ),
                ],
              ),
            ),
          ),
        Expanded(
          child: hasSites && _siteMode
              ? _buildSiteMode(context, state, site)
              : _buildLocalMode(context, state),
        ),
      ],
    );
  }

  /// Filter sheet behind the header filter icon (v0.19 entry,
  /// v0.20 content): 类型/地区/年份/排序 as a draft applied with
  /// 应用 (one reload, not one per chip tap), plus the v0.18
  /// display switches （按剧名聚合 / 隐藏无封面失效）, which keep
  /// applying immediately.
  void _showFilterSheet(AppState state) {
    var draft = _contentFilter;
    final typeOptions = vodTypeOptions(
      _siteMode ? _items : _memoScoped,
      exclude: {if (state.currentSite != null) state.currentSite!.name},
    );
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) {
          final settings = state.settings;
          return SafeArea(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  VodContentFilterEditor(
                    filter: draft,
                    typeOptions: typeOptions,
                    onChanged: (f) => setSheetState(() => draft = f),
                  ),
                  const Divider(height: 1),
                  SwitchListTile(
                    title: const Text('按剧名聚合'),
                    subtitle: const Text('同名内容合并，点开选源'),
                    value: settings.aggregateByTitle,
                    onChanged: (v) {
                      state.updateSettings(
                        settings.copyWith(aggregateByTitle: v),
                      );
                      setSheetState(() {});
                    },
                  ),
                  SwitchListTile(
                    title: const Text('隐藏无封面/失效'),
                    subtitle: const Text('无封面或已确认失效的内容不显示'),
                    value: settings.hideNoPosterOrDead,
                    onChanged: (v) {
                      state.updateSettings(
                        settings.copyWith(hideNoPosterOrDead: v),
                      );
                      setSheetState(() {});
                    },
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    child: Row(
                      children: [
                        TextButton(
                          onPressed: draft.isActive
                              ? () => setSheetState(
                                  () => draft = const VodContentFilter(),
                                )
                              : null,
                          child: const Text('清除筛选'),
                        ),
                        const Spacer(),
                        FilledButton(
                          onPressed: () {
                            Navigator.of(sheetContext).pop();
                            _commitContentFilter(draft);
                          },
                          child: const Text('应用筛选'),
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
    );
  }

  /// Poster card for a (possibly aggregated) entry; aggregated
  /// cards open a 选源 sheet (best source first), single cards keep
  /// the existing navigation.
  Widget _aggregatedCard(
    BuildContext context,
    AppState state,
    AggregatedEntry agg, {
    required Future<void> Function(MediaEntry entry) open,
  }) {
    return PosterCard(
      entry: agg.cardEntry,
      onTap: () async {
        if (!agg.isAggregated) {
          await open(agg.representative);
          return;
        }
        final chosen = await showModalBottomSheet<MediaEntry>(
          context: context,
          builder: (sheetContext) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                  child: Text(
                    '${agg.representative.title} · ${agg.sourceCount} 个源',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (var i = 0; i < agg.entries.length; i++)
                        ListTile(
                          leading: Icon(
                            i == 0
                                ? Icons.star_rounded
                                : Icons.play_circle_outline_rounded,
                            color: i == 0 ? MochiColors.coral : null,
                          ),
                          title: Text(
                            agg.entries[i].siteKey.isNotEmpty
                                ? state.allSites
                                          .where(
                                            (s) =>
                                                s.key == agg.entries[i].siteKey,
                                          )
                                          .firstOrNull
                                          ?.name ??
                                      state.sourceName(agg.entries[i].sourceId)
                                : state.sourceName(agg.entries[i].sourceId),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            [
                              agg.entries[i].group,
                              if (agg.entries[i].episodes.length > 1)
                                '${agg.entries[i].episodes.length} 集',
                              if (i == 0) '推荐源',
                            ].join(' · '),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () =>
                              Navigator.of(sheetContext).pop(agg.entries[i]),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
        if (chosen != null && mounted) await open(chosen);
      },
    );
  }

  Widget _buildSiteMode(BuildContext context, AppState state, VodSite? site) {
    if (site == null) {
      // Sites exist but none is browsable yet (all jar/unknown):
      // the picker is where 尝试探测 lives, so offer it directly.
      return MochiEmpty(
        message: state.allSites.isEmpty
            ? '你的源里还没有点播站点\n添加一个带站点的订阅源吧'
            : '你的源里暂时没有可直接浏览的站点\n'
                  '（可在站点列表查看，或到设置里开启 jar/JS 支持）',
        action: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (state.allSites.isNotEmpty) ...[
              MochiButton(
                label: '选择站点',
                icon: Icons.dns_rounded,
                onPressed: () => _showSitePicker(state),
              ),
              const SizedBox(width: 10),
            ],
            MochiButton(
              label: '去添加订阅源',
              icon: Icons.add_rounded,
              onPressed: widget.onGoSources,
            ),
          ],
        ),
      );
    }
    // Site row + category chips live in VodCompactHeader (v0.19);
    // only the grid remains here.
    return _siteBody(context, state, site);
  }

  Widget _siteBody(BuildContext context, AppState state, VodSite site) {
    if (_loadingSite && _items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 14),
            Text(
              '正在加载「${site.name}」…',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            const Text(
              'jar 站点首次加载需下载并初始化，可能需要十几秒',
              style: TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 12),
            MochiButton(
              label: '换站点',
              icon: Icons.swap_horiz_rounded,
              onPressed: () => _showSitePicker(state),
            ),
          ],
        ),
      );
    }
    if (_siteError != null && _items.isEmpty) {
      return MochiEmpty(
        message: '$_siteError\n换个站点试试',
        action: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            MochiButton(
              label: '重试',
              icon: Icons.refresh_rounded,
              onPressed: () => _loadSite(state, site),
            ),
            const SizedBox(width: 10),
            MochiButton(
              label: '换站点',
              icon: Icons.swap_horiz_rounded,
              onPressed: () => _showSitePicker(state),
            ),
          ],
        ),
      );
    }
    // v0.20 content filter (local half), then v0.18 hide
    // no-poster/dead + optional aggregate by title.
    final cards = state.displayEntries(
      applyVodContentFilter(
        // 配置中心 cards often have no poster; never hide them.
        _items
            .where((e) => e.isAction || !state.isHiddenNoPosterOrDead(e))
            .toList(),
        _contentFilter,
      ),
    );
    // A strict filter can leave page 1 too short to scroll, so
    // pull further pages automatically (capped) until the grid
    // fills or the site runs out.
    if (_contentFilter.isActive &&
        cards.length < 9 &&
        _page < _pageCount &&
        !_loadingMore &&
        !_loadingSite &&
        _filterAutoLoads < 5) {
      _filterAutoLoads++;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadMore();
      });
    }
    if (cards.isEmpty) {
      if (_contentFilter.isActive && _items.isNotEmpty) {
        return MochiEmpty(
          message: '当前筛选下没有内容\n放宽或清除筛选试试',
          action: MochiButton(
            label: '清除筛选',
            icon: Icons.filter_alt_off_rounded,
            onPressed: () => _commitContentFilter(const VodContentFilter()),
          ),
        );
      }
      return const MochiEmpty(message: '这个站点暂时没有内容\n换个分类或站点看看');
    }
    return GridView.builder(
      controller: _scroll,
      scrollCacheExtent: ScrollCacheExtent.pixels(
        PerfProfileService.instance.current.listCacheExtent,
      ),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 96),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: posterCardAspectRatio,
      ),
      itemCount: cards.length + (_loadingMore ? 1 : 0),
      itemBuilder: (context, i) {
        if (i >= cards.length) {
          return const Center(child: CircularProgressIndicator());
        }
        return _aggregatedCard(
          context,
          state,
          cards[i],
          open: (entry) => _openSiteEntry(state, entry),
        );
      },
    );
  }

  List<MediaEntry>? _memoSource;
  String? _memoGroup;
  List<MediaEntry> _memoScoped = const [];
  List<String> _memoGroups = const [];
  List<MediaEntry> _memoItems = const [];

  Widget _buildLocalMode(BuildContext context, AppState state) {
    final sourceEntries = state.entriesOfSource(_sourceId);
    if (!identical(sourceEntries, _memoSource)) {
      _memoSource = sourceEntries;
      _memoScoped = sourceEntries.where((e) => !e.isLive).toList();
      _memoGroups = _memoScoped.map((e) => e.group).toSet().toList()..sort();
      _memoGroup = null;
      _memoItems = _memoScoped;
    }
    if (_group != _memoGroup) {
      _memoGroup = _group;
      _memoItems = _group == null
          ? _memoScoped
          : _memoScoped.where((e) => e.group == _group).toList();
    }
    final scoped = _memoScoped;
    final groups = _memoGroups;
    final items = _memoItems;
    // v0.20 content filter applies to local subscriptions too
    // (local-only here; there is no site to send hints to).
    final cards = state.displayEntries(
      applyVodContentFilter(items, _contentFilter),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Count + display-filter icon on one 32dp row (v0.19).
        SizedBox(
          height: 32,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${scoped.length} 部内容 · ${groups.length} 个分组',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurface
                          .withValues(alpha: 0.75),
                    ),
                  ),
                ),
                VodHeaderIconButton(
                  tooltip: '筛选（类型 / 地区 / 年份 / 排序 / 显示）',
                  icon: Icons.tune_rounded,
                  active:
                      _contentFilter.isActive ||
                      state.settings.aggregateByTitle ||
                      state.settings.hideNoPosterOrDead,
                  onPressed: () => _showFilterSheet(state),
                ),
              ],
            ),
          ),
        ),
        SizedBox(
          height: 32,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
            children: [
              _chip(
                '全部源',
                _sourceId == null,
                () => setState(() {
                  _sourceId = null;
                  _group = null;
                }),
              ),
              for (final src in state.sources)
                _chip(
                  src.name,
                  _sourceId == src.id,
                  () => setState(() {
                    _sourceId = src.id;
                    _group = null;
                  }),
                ),
            ],
          ),
        ),
        if (groups.isNotEmpty)
          SizedBox(
            height: 32,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
              children: [
                _chip(
                  '全部',
                  _group == null,
                  () => setState(() => _group = null),
                ),
                for (final g in groups)
                  _chip(g, _group == g, () => setState(() => _group = g)),
              ],
            ),
          ),
        Expanded(
          child: cards.isEmpty
              ? _contentFilter.isActive && items.isNotEmpty
                    ? MochiEmpty(
                        message: '当前筛选下没有内容\n放宽或清除筛选试试',
                        action: MochiButton(
                          label: '清除筛选',
                          icon: Icons.filter_alt_off_rounded,
                          onPressed: () =>
                              _commitContentFilter(const VodContentFilter()),
                        ),
                      )
                    : MochiEmpty(
                        message: '还没有点播内容\n添加一个订阅源吧',
                        action: MochiButton(
                          label: '去添加订阅源',
                          icon: Icons.add_rounded,
                          onPressed: widget.onGoSources,
                        ),
                      )
              : GridView.builder(
                  scrollCacheExtent: ScrollCacheExtent.pixels(
                    PerfProfileService.instance.current.listCacheExtent,
                  ),
                  padding: const EdgeInsets.fromLTRB(10, 6, 10, 96),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 12,
                    childAspectRatio: posterCardAspectRatio,
                  ),
                  itemCount: cards.length,
                  itemBuilder: (context, i) => _aggregatedCard(
                    context,
                    state,
                    cards[i],
                    open: (entry) => _openWithBrowseRestore(
                      state,
                      () => openPlayer(context, entry),
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  /// Compact 28dp pill (v0.19; ChoiceChip was ~40dp tall).
  Widget _chip(String label, bool selected, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 16),
      child: Semantics(
        button: true,
        selected: selected,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Container(
            height: 32,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 2),
            // v0.28.26 Netflix 风二：文字标签，选中白色 + 红色下划线，
            // 未选中灰色，无色块无阴影。
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: selected ? MochiColors.netflixRed : Colors.transparent,
                  width: 2.5,
                ),
              ),
            ),
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: selected ? Colors.white : const Color(0xFFB3B3B3),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _KeywordDialog extends StatefulWidget {
  const _KeywordDialog({required this.initial});
  final String initial;
  @override
  State<_KeywordDialog> createState() => _KeywordDialogState();
}

class _KeywordDialogState extends State<_KeywordDialog> {
  late final _ctrl = TextEditingController(text: widget.initial);
  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('站内搜索'),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        decoration: const InputDecoration(hintText: '输入片名关键词'),
        onSubmitted: (v) => Navigator.of(context).pop(v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_ctrl.text),
          child: const Text('搜索'),
        ),
      ],
    );
  }
}

/// Site-picker row extents (v0.20): the name gets the full row
/// width (kind/health chips moved under it) and may wrap to two
/// lines, so names like 「优质资源｜高清…」 are no longer cut to
/// 「优质资源｜...」 by the chips beside them. Two fixed tiers
/// chosen by a cheap width estimate keep the 1414-site list on
/// SliverVariedExtentList: extents are known without laying out
/// off-screen rows, so scrolling stays virtualized and the
/// scrollbar/jump math stays exact.
const double siteRowExtentOneLine = 76;
const double siteRowExtentTwoLines = 96;
const double siteRowExtentThreeLines = 116;

/// v0.28.38 picker rows are one fixed height: varied extents
/// forced extent estimation per row and reshaped the list;
/// a single tier on SliverFixedExtentList is the cheapest
/// scroll layout Flutter has. Name is one line (long-press
/// shows the full name), meta is one plain-text line.
const double sitePickerFixedRowExtent = 64;

/// Display name without emoji/symbols (v0.28.38): colour-emoji
/// rasterisation per unique glyph is a known Android scroll
/// jank source in long lists; site names are wrapped in emoji
/// decoration. CJK/ASCII/punctuation stay.
String sitePickerDisplayName(String name) {
  final buf = StringBuffer();
  for (final rune in name.runes) {
    if (rune >= 0x1F000 || // emoji planes
        (rune >= 0x2600 && rune <= 0x27BF) || // dingbats/symbols
        rune == 0xFE0F ||
        rune == 0x200D) {
      continue;
    }
    buf.writeCharCode(rune);
  }
  final cleaned = buf.toString().trim();
  return cleaned.isEmpty ? name : cleaned;
}

/// Estimated rendered width of [text] at [fontSize], in logical
/// pixels. CJK/fullwidth/emoji runes count a full em, ASCII about
/// half; a 12% safety factor covers bold weights so the estimate
/// errs toward the taller tier (a too-short extent would overflow
/// the row, a too-tall one only leaves a little whitespace).
double estimateSiteNameWidth(String text, double fontSize) {
  var ems = 0.0;
  for (final rune in text.runes) {
    ems += switch (rune) {
      0x20 => 0.3, // space
      >= 0x1100 => 1.0, // CJK, fullwidth, emoji, Hangul, kana…
      >= 0x41 && <= 0x5a => 0.68, // A-Z
      >= 0x30 && <= 0x39 => 0.58, // 0-9
      >= 0x61 && <= 0x7a => 0.56, // a-z
      _ => 0.42, // ASCII punctuation, |, ·, -, …
    };
  }
  return ems * fontSize * 1.12;
}

/// Row extent for [site] in a list [crossWidth] wide.
/// [trailingReserve] is the width the row's trailing buttons take
/// (star, plus current-check / 恢复 / 尝试探测 when present).
double siteRowExtent(
  VodSite site, {
  required double crossWidth,
  required double textScale,
  double trailingReserve = 44,
}) {
  final scale = textScale.clamp(0.85, 1.6);
  // Padding 16×2 + leading icon 24 + gap 12.
  final nameWidth = crossWidth - 68 - trailingReserve;
  // Up to three name lines (v0.28): very long site names were
  // still ellipsised at two; the long-press detail remains the
  // full-name fallback for anything longer.
  final estimated =
      (_siteNameWidth[site] ??= estimateSiteNameWidth(site.name, 15)) * scale;
  final base = nameWidth <= 0 || estimated > nameWidth * 2
      ? siteRowExtentThreeLines
      : estimated > nameWidth
      ? siteRowExtentTwoLines
      : siteRowExtentOneLine;
  // Text parts scale with the system font size; padding/gaps don't.
  return 21 + (base - 21) * scale;
}

/// Interface host for the long-press detail: domain only, never
/// the full URL (paths/queries can carry tokens). Falls back
/// probedApi → api → ext (URL or JSON url/host fields) → jarUrl;
/// '—' when the config declares no http(s) endpoint (pure jar
/// class names, inline rules).
String siteHostLabel(VodSite site) {
  String? hostOf(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return null;
    }
    return uri.host.isEmpty ? null : uri.host;
  }

  for (final candidate in [site.probedApi, site.api, site.ext, site.jarUrl]) {
    final host = hostOf(candidate);
    if (host != null) return host;
  }
  final extJson = site.extJson;
  if (extJson != null) {
    for (final key in const [
      'url',
      'host',
      'api',
      'siteUrl',
      'site',
      'domain',
      'baseUrl',
      'homeUrl',
    ]) {
      final value = extJson[key]?.toString() ?? '';
      final host = hostOf(value);
      if (host != null) return host;
      // Bare domain without scheme, e.g. "host": "example.com".
      if (value.contains('.') && !value.contains(' ') && !value.contains('/')) {
        return value;
      }
    }
  }
  return '—';
}

/// Health line for the long-press detail: verdict + latency /
/// stage / reason / check time, in words (the row chip is terse).
String siteHealthDetailLabel(SiteHealth health, {required bool fresh}) {
  if (health.isChecking) {
    final stage = health.stage;
    return stage == null ? '检测中' : '检测中（${stage.label}）';
  }
  if (!fresh) return '待测（尚未检测）';
  final parts = <String>[health.effectiveLevel.label];
  if (health.latencyMs != null) parts.add('${health.latencyMs}ms');
  if (health.stage != null &&
      health.effectiveLevel == SiteHealthLevel.noResource) {
    parts.add('卡在${health.stage!.label}');
  }
  final reason = health.reason?.trim() ?? '';
  if (reason.isNotEmpty) parts.add(reason);
  final at = health.checkedAt;
  if (at != null) {
    String two(int v) => v.toString().padLeft(2, '0');
    parts.add(
      '${two(at.month)}/${two(at.day)} ${two(at.hour)}:${two(at.minute)} 检测',
    );
  }
  return parts.join(' · ');
}

/// 「最近使用」 cap in the picker (v0.21): enough to cover the
/// handful of sites a user actually rotates between, small
/// enough that the pinned section never pushes 全部站点 far.
const int sitePickerRecentMax = 8;

/// Fixed header extents in the picker list (v0.21), so the
/// scroll-offset math for locating the current site in a
/// 1339-site virtualized list is exact: label headers
/// （最近使用 / 全部站点） and the foldable section headers
/// （已屏蔽 / 不可用， title + subtitle) never size to content.
const double sitePickerLabelHeaderExtent = 40;
const double sitePickerSectionHeaderExtent = 56;

/// Move [key] to the front of the recent-pick list (v0.21):
/// most-recent first, de-duplicated, capped at [max]. Pure.
List<String> pushRecentSiteKey(
  List<String> existing,
  String key, {
  int max = sitePickerRecentMax,
}) {
  if (key.isEmpty || max <= 0) return List.of(existing);
  return [
    key,
    for (final k in existing)
      if (k != key) k,
  ].take(max).toList();
}

/// Recent picks that are still browsable (v0.21): [recentKeys]
/// order (most-recent first), restricted to [available] — a
/// pick that has since been shielded / turned unavailable drops
/// out of the pinned section (it stays reachable in its own
/// section). Sites also remain in the main list; favorites
/// ordering there is untouched. Pure.
List<VodSite> recentSitesForPicker(
  List<VodSite> available,
  List<String> recentKeys,
) {
  if (recentKeys.isEmpty || available.isEmpty) return const [];
  final wanted = recentKeys.toSet();
  final byKey = <String, VodSite>{
    for (final site in available)
      if (wanted.contains(site.key)) site.key: site,
  };
  final seen = <String>{};
  return [
    for (final key in recentKeys)
      if (byKey[key] != null && seen.add(key)) byKey[key]!,
  ];
}

/// Exact scroll offset of [key]'s row top in the picker list
/// (v0.21), or null when the site is not in a currently shown
/// section (absent, or inside a collapsed 已屏蔽 / 不可用 fold —
/// the caller expands the fold and retries). Layout order must
/// match the sheet: [recents] label + rows + 全部站点 label
/// (only when [recents] is non-empty), available rows, shielded
/// header + rows, unavailable header + rows. Row extents come
/// from [extentOf] (the two VariedExtent tiers), so locating a
/// site deep in a 1339-site list needs no layout of off-screen
/// rows. A site in [recents] resolves to that pinned copy.
double? sitePickerOffsetForSite({
  required List<VodSite> recents,
  required SitePickerGroups groups,
  required String key,
  required bool shieldedExpanded,
  required bool unavailableExpanded,
  required double Function(VodSite site, bool shielded) extentOf,
}) {
  var offset = 0.0;
  double? scan(List<VodSite> sites, {bool shielded = false}) {
    for (final site in sites) {
      if (site.key == key) return offset;
      offset += extentOf(site, shielded);
    }
    return null;
  }

  if (recents.isNotEmpty) {
    offset += sitePickerLabelHeaderExtent; // 最近使用
    final hit = scan(recents);
    if (hit != null) return hit;
    offset += sitePickerLabelHeaderExtent; // 全部站点
  }
  final hit = scan(groups.available);
  if (hit != null) return hit;
  if (groups.shielded.isNotEmpty) {
    offset += sitePickerSectionHeaderExtent;
    if (shieldedExpanded) {
      final hit = scan(groups.shielded, shielded: true);
      if (hit != null) return hit;
    }
  }
  if (groups.unavailable.isNotEmpty) {
    offset += sitePickerSectionHeaderExtent;
    if (unavailableExpanded) return scan(groups.unavailable);
  }
  return null;
}

/// Picker session memory (v0.21): recent picks + last scroll
/// position, kept in memory for the session and persisted
/// directly in SharedPreferences (no settings field). The
/// remembered
/// offset is tagged with the current-site key at save time: it
/// is restored on reopen only while the current site is still
/// that site; once the current site changes elsewhere
/// (auto-fallback, another pick path) the stale position is
/// dropped and the picker locates the new current site instead.
class SitePickerSession {
  static List<String> recentKeys = [];
  static double? scrollOffset;
  static String? scrollCurrentKey;
  static bool shieldedExpanded = false;
  static bool unavailableExpanded = false;

  static bool _loaded = false;
  static Future<void>? _loading;

  static const _recentKeysPref = 'site_picker_recent_keys_v1';
  static const _scrollOffsetPref = 'site_picker_scroll_offset_v1';
  static const _scrollCurrentKeyPref = 'site_picker_scroll_current_key_v1';
  static const _shieldedExpandedPref = 'site_picker_shielded_expanded_v1';
  static const _unavailableExpandedPref = 'site_picker_unavailable_expanded_v1';

  /// Load persisted state once per process. Awaited before the
  /// sheet opens so the initial scroll position (remembered
  /// offset, else current-site locate) and the 最近使用 section
  /// are right on the first frame, with no layout shift after.
  static Future<void> ensureLoaded() {
    if (_loaded) return Future.value();
    return _loading ??= () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        recentKeys = prefs.getStringList(_recentKeysPref) ?? [];
        scrollOffset = prefs.getDouble(_scrollOffsetPref);
        scrollCurrentKey = prefs.getString(_scrollCurrentKeyPref);
        shieldedExpanded = prefs.getBool(_shieldedExpandedPref) ?? false;
        unavailableExpanded = prefs.getBool(_unavailableExpandedPref) ?? false;
      } catch (_) {
        // No prefs: session memory only, defaults above stand.
      }
      _loaded = true;
    }();
  }

  static void recordPick(String key) {
    recentKeys = pushRecentSiteKey(recentKeys, key);
    unawaited(
      _persist((prefs) async {
        await prefs.setStringList(_recentKeysPref, recentKeys);
      }),
    );
  }

  static void rememberScroll({
    required double offset,
    required String? currentKey,
    required bool shieldedExpanded,
    required bool unavailableExpanded,
  }) {
    scrollOffset = offset;
    scrollCurrentKey = currentKey;
    SitePickerSession.shieldedExpanded = shieldedExpanded;
    SitePickerSession.unavailableExpanded = unavailableExpanded;
    unawaited(
      _persist((prefs) async {
        await prefs.setDouble(_scrollOffsetPref, offset);
        if (currentKey == null) {
          await prefs.remove(_scrollCurrentKeyPref);
        } else {
          await prefs.setString(_scrollCurrentKeyPref, currentKey);
        }
        await prefs.setBool(_shieldedExpandedPref, shieldedExpanded);
        await prefs.setBool(_unavailableExpandedPref, unavailableExpanded);
      }),
    );
  }

  static Future<void> _persist(
    Future<void> Function(SharedPreferences prefs) write,
  ) async {
    try {
      await write(await SharedPreferences.getInstance());
    } catch (_) {
      // Session memory above still holds.
    }
  }

  @visibleForTesting
  static void resetForTest() {
    recentKeys = [];
    scrollOffset = null;
    scrollCurrentKey = null;
    shieldedExpanded = false;
    unavailableExpanded = false;
    _loaded = false;
    _loading = null;
  }
}

/// Searchable site picker (v0.13, v0.15 health/shielding):
/// favorites > verified-ok (latency) > 待测 > failed; locked jar
/// sites are tappable and unlock in place (confirm = enable +
/// approve + select, no settings detour); with 自动屏蔽不可用 on,
/// locked jar/JS and confirmed-dead sites fold into 「已屏蔽」
/// (view/restore/unlock there) and leave the available count.
/// Opening/scrolling the picker never probes — verdicts from
/// the last manual 测速 persist and simply render. Probing
/// happens only from the 测速 tap. Two-tier row extents
/// (name wraps to two lines, chips below it) + slivers keep
/// large lists scrollable; long-press a row for full name /
/// type / interface domain / health. Search is debounced and auto-expands
/// folded sections so hits stay visible.
/// v0.21: opens positioned — at the remembered scroll spot
/// while the current site is unchanged, otherwise auto-located
/// at the current site (highlighted, exact offset math over the
/// two extent tiers); 「最近使用」 picks pin above 全部站点 and
/// 「定位当前」 jumps back to the current row any time.
/// Precomputed per-row display state (v0.28.37): subtitle, health
/// chip and flags computed once per health/favorite/current
/// signature instead of on every row build during scroll.
class _SiteRowData {
  const _SiteRowData({
    required this.usable,
    required this.disabledJar,
    required this.isCurrent,
    required this.dead,
    required this.favorite,
    required this.subtitle,
    required this.healthChip,
    required this.displayName,
    required this.metaLine,
  });
  final bool usable;
  final bool disabledJar;
  final bool isCurrent;
  final bool dead;
  final bool favorite;
  final String subtitle;
  final (String, Color)? healthChip;
  final String displayName;
  final String metaLine;
}

class _SitePickerSheet extends StatefulWidget {
  const _SitePickerSheet({required this.state});
  final AppState state;
  @override
  State<_SitePickerSheet> createState() => _SitePickerSheetState();
}

class _SitePickerSheetState extends State<_SitePickerSheet> {
  String _query = '';
  Timer? _debounce;

  /// Null = auto: expanded while searching, collapsed otherwise.
  bool? _unavailableExpanded;
  bool? _shieldedExpanded;
  final Set<String> _probingKeys = {};
  bool _onlyPlayable = false;
  bool _speedTesting = false;

  // v0.21 positioning: created in didChangeDependencies with an
  // estimated initial offset (remembered position when it is
  // still tagged with the current site, else the current site's
  // row), then corrected exactly after the first frame once the
  // list's real cross width is known. [_restoreRemembered]
  // picks which of the two the correction applies.
  ScrollController? _listScroll;

  /// Last known list offset, tracked by listener: by dispose
  /// time the Scrollable has already unmounted and the
  /// controller has no clients left to read.
  double _lastOffset = 0;
  final GlobalKey _listKey = GlobalKey();
  bool _setupDone = false;
  bool _restoreRemembered = false;
  bool _userDragged = false;

  /// Site picked in this sheet (becomes current after pop):
  /// tags the remembered scroll position on dispose.
  String? _pickedKey;

  // Grouping memo: regroup only when inputs actually change.
  List<VodSite>? _memoAll;
  List<String>? _memoFavs;
  String? _memoQuery;
  bool _memoJarEnabled = false;
  bool _memoAutoHide = true;
  bool _memoOnlyPlayable = false;
  int _memoHealthVersion = -1;

  // v0.28.37 picker smoothness: AppState notifies for many reasons
  // unrelated to this sheet (playback, pan sync, screening ticks)
  // and health verdicts land in bursts; rebuilding the whole
  // sheet + regrouping + rebuilding every visible row each time
  // is what made scrolling jank. Guard rebuilds by signature,
  // throttle health-only rebuilds, and defer them while scrolling.
  Object? _sheetSig;
  Widget? _sheetCache;
  int _builtHealthVersion = -1;
  Timer? _healthRebuildTimer;
  final Map<String, _SiteRowData> _rowCache = {};
  Object? _rowCacheSig;
  // v0.28.38: groups for the unfiltered list cached across
  // sheet opens; regroup+sort of ~1400 sites on every open
  // (plus health-burst regroups) was loading-side jank.
  static Object? _precompSig;
  static SitePickerGroups? _precompGroups;

  SitePickerGroups _memoGroups = (
    available: const <VodSite>[],
    unavailable: const <VodSite>[],
    shielded: const <VodSite>[],
  );

  /// Groups + recents as the sheet currently shows them
  /// (recents pinned only outside search). Shared by the
  /// positioning math so it always matches the built slivers.
  (SitePickerGroups, List<VodSite>) _groupsAndRecents() {
    final groups = _memoGroups;
    final recents = _query.isEmpty
        ? recentSitesForPicker(groups.available, SitePickerSession.recentKeys)
        : const <VodSite>[];
    return (groups, recents);
  }

  double? _offsetForKey(
    String key, {
    required double crossWidth,
    required bool shieldedExpanded,
    required bool unavailableExpanded,
  }) {
    final (groups, recents) = _groupsAndRecents();
    return sitePickerOffsetForSite(
      recents: recents,
      groups: groups,
      key: key,
      shieldedExpanded: shieldedExpanded,
      unavailableExpanded: unavailableExpanded,
      extentOf: (site, shielded) =>
          _rowExtent(site, crossWidth, shielded: shielded),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_setupDone) return;
    _setupDone = true;
    final state = widget.state;
    final settings = state.settings;
    // Group once up front (the build memo regroups identically)
    // so the initial offset and fold states are decided before
    // the first frame.
    _memoAll = state.allSites;
    _memoFavs = settings.favoriteSiteKeys;
    _memoQuery = _query;
    _memoJarEnabled = settings.spiderJarEnabled;
    _memoAutoHide = settings.autoHideUnavailableSites;
    _memoOnlyPlayable = _onlyPlayable;
    _memoHealthVersion = state.siteHealth.version;
    final precompSig = (
      identityHashCode(state.allSites),
      identityHashCode(settings.favoriteSiteKeys),
      settings.spiderJarEnabled,
      settings.autoHideUnavailableSites,
      state.siteHealth.version,
    );
    if (_precompSig == precompSig && _precompGroups != null) {
      _memoGroups = _precompGroups!;
    } else {
      _memoGroups = groupSitesForPicker(
        state.allSites,
        favoriteKeys: settings.favoriteSiteKeys.toSet(),
        query: _query,
        jarEnabled: settings.spiderJarEnabled,
        healthOf: state.siteHealth.healthOf,
        onlyPlayable: _onlyPlayable,
        autoHideUnavailable: settings.autoHideUnavailableSites,
        lockedKeys: state.lockedSiteKeys,
      );
      _precompSig = precompSig;
      _precompGroups = _memoGroups;
    }
    final currentKey = state.currentSite?.key;
    final remembered = SitePickerSession.scrollOffset;
    _restoreRemembered =
        remembered != null && SitePickerSession.scrollCurrentKey == currentKey;
    if (_restoreRemembered) {
      // Reopen where browsing left off, folds as they were.
      _shieldedExpanded = SitePickerSession.shieldedExpanded;
      _unavailableExpanded = SitePickerSession.unavailableExpanded;
    } else if (currentKey != null) {
      // First open (or current changed since): locate the
      // current site, expanding its fold when it lives in one.
      if (_memoGroups.shielded.any((s) => s.key == currentKey)) {
        _shieldedExpanded = true;
      }
      if (_memoGroups.unavailable.any((s) => s.key == currentKey)) {
        _unavailableExpanded = true;
      }
    }
    final estimatedWidth = MediaQuery.sizeOf(context).width;
    final initial = _restoreRemembered
        ? remembered!
        : currentKey == null
        ? 0.0
        : (_offsetForKey(
                currentKey,
                crossWidth: estimatedWidth,
                shieldedExpanded: _shieldedExpanded ?? false,
                unavailableExpanded: _unavailableExpanded ?? false,
              ) ??
              0.0);
    _lastOffset = initial;
    _listScroll = ScrollController(initialScrollOffset: initial)
      ..addListener(() {
        final controller = _listScroll;
        if (controller != null && controller.hasClients) {
          _lastOffset = controller.position.pixels;
        }
      });
    // Exact correction after first layout: the estimate uses the
    // screen width, the sheet may be narrower (wide screens),
    // which flips some rows between the two extent tiers.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _userDragged) return;
      final controller = _listScroll;
      if (controller == null || !controller.hasClients) return;
      final position = controller.position;
      if (_restoreRemembered) {
        controller.jumpTo(remembered!.clamp(0.0, position.maxScrollExtent));
        return;
      }
      final key = widget.state.currentSite?.key;
      if (key == null) return;
      final width =
          (_listKey.currentContext?.findRenderObject() as RenderBox?)
              ?.size
              .width ??
          estimatedWidth;
      final target = _offsetForKey(
        key,
        crossWidth: width,
        shieldedExpanded: _shieldedExpanded ?? false,
        unavailableExpanded: _unavailableExpanded ?? false,
      );
      if (target == null) return;
      controller.jumpTo(_withContext(target, position));
    });
  }

  /// Pull a row-top offset up a little so the located row sits
  /// below the top edge with a row or two of context above it;
  /// clamped to the scrollable range.
  double _withContext(double rowTop, ScrollPosition position) {
    final inset = (position.viewportDimension * 0.2).clamp(0.0, 120.0);
    return (rowTop - inset).clamp(0.0, position.maxScrollExtent);
  }

  /// 「定位当前」 (v0.21): scroll to the current site's row
  /// (pinned 最近使用 copy when present), expanding its fold
  /// first when needed. Far targets jump — animating across a
  /// thousand virtualized rows only janks; near ones glide.
  void _locateCurrent() {
    final key = widget.state.currentSite?.key;
    final controller = _listScroll;
    if (key == null || controller == null || !controller.hasClients) {
      return;
    }
    var shieldedExpanded = _shieldedExpanded ?? _query.isNotEmpty;
    var unavailableExpanded = _unavailableExpanded ?? _query.isNotEmpty;
    if (_memoGroups.shielded.any((s) => s.key == key) && !shieldedExpanded) {
      setState(() => _shieldedExpanded = true);
      shieldedExpanded = true;
    }
    if (_memoGroups.unavailable.any((s) => s.key == key) &&
        !unavailableExpanded) {
      setState(() => _unavailableExpanded = true);
      unavailableExpanded = true;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !controller.hasClients) return;
      final width =
          (_listKey.currentContext?.findRenderObject() as RenderBox?)
              ?.size
              .width ??
          MediaQuery.sizeOf(context).width;
      final target = _offsetForKey(
        key,
        crossWidth: width,
        shieldedExpanded: shieldedExpanded,
        unavailableExpanded: unavailableExpanded,
      );
      if (target == null) return;
      final position = controller.position;
      final destination = _withContext(target, position);
      if ((destination - position.pixels).abs() >
          position.viewportDimension * 2) {
        controller.jumpTo(destination);
      } else {
        controller.animateTo(
          destination,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _healthRebuildTimer?.cancel();
    final controller = _listScroll;
    if (controller != null) {
      SitePickerSession.rememberScroll(
        offset: _lastOffset,
        currentKey: _pickedKey ?? widget.state.currentSite?.key,
        shieldedExpanded: _shieldedExpanded ?? false,
        unavailableExpanded: _unavailableExpanded ?? false,
      );
    }
    controller?.dispose();
    super.dispose();
  }

  /// 尝试探测采集接口 behind an unavailable site (pre-v0.15 flow).
  Future<void> _probeCollect(VodSite site) async {
    if (_probingKeys.contains(site.key)) return;
    setState(() => _probingKeys.add(site.key));
    String message;
    try {
      message = await widget.state.probeSite(site);
    } catch (e) {
      message = '探测失败：$e';
    }
    if (!mounted) return;
    setState(() {
      _probingKeys.remove(site.key);
      _memoAll = null; // site may have moved into available
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// Restore a shielded no-resource site (v0.16): the restore
  /// persists across restarts and does not probe by itself; the
  /// site shows as 待测 until the next manual 测速 re-evaluates it.
  void _restore(VodSite site) {
    widget.state.siteHealth.restore(site);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('已恢复「${site.name}」，下次测速时重新评估')));
  }

  /// Batch check of the currently listed available sites
  /// (manual tap only, capped).
  /// Two depths: 快速测速 only proves the home list has entries
  /// (hasContent), 深度验证 walks the sampled full chain to a
  /// probed stream (playable / noResource).
  Future<void> _speedTest(
    List<VodSite> available, {
    required SiteCheckDepth depth,
  }) async {
    if (_speedTesting) return;
    final state = widget.state;
    if (available.where(state.siteSupported).isEmpty) return;
    setState(() => _speedTesting = true);
    final r = await state.speedTestSites(available, depth: depth);
    if (!mounted) return;
    setState(() => _speedTesting = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            '${depth == SiteCheckDepth.deep ? '深度验证' : '快速测速'}完成：'
            '能播 ${r.playable} · 有资源未验播 ${r.hasContent} · '
            '无资源 ${r.removed} · 待测 ${r.pending}（共测 ${r.tested} 个'
            '${r.total > r.tested ? '，列表前 ${r.tested} 个' : ''}）',
          ),
        ),
      );
  }

  (String, Color)? _healthChipData(VodSite site) {
    final state = widget.state;
    if (!state.siteSupported(site)) return null;
    final health = state.siteHealth.healthOf(site);
    final fresh = health.isFresh(DateTime.now(), state.siteHealth.ttl);
    if (health.isChecking) {
      final stage = health.stage;
      return (stage == null ? '检测中' : '检测中·${stage.label}', Colors.grey);
    }
    if (!fresh) return ('待测', Colors.grey);
    return switch (health.effectiveLevel) {
      SiteHealthLevel.playable => (
        health.sampleCount >= 3
            ? '能播 ${health.latencyMs ?? 0}ms · 成功率${(health.successRate! * 100).round()}%'
            : '能播 ${health.latencyMs ?? 0}ms',
        MochiColors.teal,
      ),
      SiteHealthLevel.hasContent => ('有资源', MochiColors.teal),
      SiteHealthLevel.pending => ('待测', Colors.grey),
      SiteHealthLevel.noResource => ('无资源', Colors.redAccent),
    };
  }

  String _subtitle(VodSite site, {required bool shielded}) {
    final state = widget.state;
    final health = state.siteHealth.healthOf(site);
    final fresh = health.isFresh(DateTime.now(), state.siteHealth.ttl);
    if (fresh && health.isNoResource) {
      final stage = health.stage;
      return '${shielded ? '已屏蔽' : '不可用'}：无资源'
          '${stage == null ? '' : '（${stage.label}）'}'
          '${health.reason ?? '加载失败'}';
    }
    if (fresh &&
        health.effectiveLevel == SiteHealthLevel.hasContent &&
        health.reason != null) {
      return '有资源未验播：${health.reason}';
    }
    if (fresh &&
        health.effectiveLevel == SiteHealthLevel.pending &&
        health.reason != null) {
      return '待测：${health.reason}';
    }
    return switch (site.kind) {
      SiteKind.maccmsJson => 'MacCMS JSON 采集接口',
      SiteKind.maccmsXml => 'MacCMS XML 采集接口',
      SiteKind.remote => '远程 spider 协议接口',
      SiteKind.xpath => 'XPath 规则站',
      SiteKind.drpy =>
        state.drpySiteLocked(site)
            ? (shielded ? '已屏蔽：JS 规则支持已在设置关闭' : 'JS 规则站 · JS 支持已在设置关闭（静态解析）')
            : 'drpy JS 规则站',
      SiteKind.collectProbe => '采集接口探测站',
      SiteKind.jar =>
        state.siteSupported(site)
            ? 'spider jar 站'
            : shielded
            ? '已屏蔽：jar 支持已在设置关闭'
            : 'jar 站 · jar 支持已在设置关闭',
      SiteKind.unknown => site.unsupportedReason,
    };
  }

  double _fixedRowExtent() =>
      sitePickerFixedRowExtent *
      MediaQuery.textScalerOf(context).scale(1).clamp(0.85, 1.3);

  double _rowExtent(VodSite site, double crossWidth, {bool shielded = false}) =>
      _fixedRowExtent();

  /// Long-press detail (v0.20): full name (never truncated),
  /// type, interface domain only, health verdict in words.
  void _showSiteDetail(VodSite site, {bool shielded = false}) {
    final state = widget.state;
    final health = state.siteHealth.healthOf(site);
    final fresh = health.isFresh(DateTime.now(), state.siteHealth.ttl);
    final isCurrent = state.currentSite?.key == site.key;
    final muted = Theme.of(context).colorScheme.onSurface
        .withValues(alpha: 0.65);
    Widget line(String label, String value) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(label, style: TextStyle(color: muted, fontSize: 13)),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 13.5, height: 1.35),
            ),
          ),
        ],
      ),
    );
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          site.name,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (isCurrent)
              const Text(
                '当前站点',
                style: TextStyle(
                  color: MochiColors.coral,
                  fontWeight: FontWeight.w800,
                  fontSize: 13,
                ),
              ),
            line(
              '类型',
              '${site.kindLabel} · ${_subtitle(site, shielded: shielded)}',
            ),
            line('接口域名', siteHostLabel(site)),
            line(
              '健康状态',
              state.siteSupported(site)
                  ? siteHealthDetailLabel(health, fresh: fresh)
                  : 'jar 支持已在设置关闭（开启后检测）',
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  _SiteRowData _rowData(VodSite site, {required bool shielded}) {
    final state = widget.state;
    final sig = (
      state.siteHealth.version,
      identityHashCode(state.settings.favoriteSiteKeys),
      state.currentSite?.key,
      state.settings.spiderJarEnabled,
    );
    if (_rowCacheSig != sig) {
      _rowCacheSig = sig;
      _rowCache.clear();
    }
    return _rowCache['${site.key}|$shielded'] ??= () {
      final health = state.siteHealth.healthOf(site);
      return _SiteRowData(
        usable: site.supported || isUnlockableJarSite(site),
        disabledJar: isUnlockableJarSite(site) && !state.siteSupported(site),
        isCurrent: state.currentSite?.key == site.key,
        dead:
            health.isNoResource &&
            health.isFresh(DateTime.now(), state.siteHealth.ttl),
        favorite: state.isFavoriteSite(site),
        subtitle: _subtitle(site, shielded: shielded),
        healthChip: _healthChipData(site),
        displayName: sitePickerDisplayName(site.name),
        metaLine: [
          if (state.currentSite?.key == site.key) '当前',
          site.kindLabel,
          ?_healthChipData(site)?.$1,
          _subtitle(site, shielded: shielded),
        ].join(' · '),
      );
    }();
  }

  Widget _siteRow(VodSite site, {bool shielded = false}) {
    final state = widget.state;
    final data = _rowData(site, shielded: shielded);
    final usable = data.usable;
    final isCurrent = data.isCurrent;
    final probing = _probingKeys.contains(site.key);
    final muted = Theme.of(context).colorScheme.onSurface
        .withValues(alpha: 0.65);
    // v0.28.38 flat row: no Ink splash layer, no chip
    // containers, no IconButton — plain boxes and two Text
    // lines at a fixed extent. Emoji stripped from the name.
    return RepaintBoundary(
      key: ValueKey('site-row-${site.key}-$shielded'),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: usable ? () => _pick(site) : null,
        onLongPress: () => _showSiteDetail(site, shielded: shielded),
        child: ColoredBox(
          color: isCurrent
              ? MochiColors.coral.withValues(alpha: 0.14)
              : Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Icon(
                  usable ? Icons.dns_rounded : Icons.block_rounded,
                  size: 22,
                  color: usable ? MochiColors.teal : Colors.grey,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        data.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          height: 1.25,
                          fontWeight: isCurrent
                              ? FontWeight.w900
                              : FontWeight.w600,
                          color: usable ? null : muted,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        data.metaLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.25,
                          color: muted,
                        ),
                      ),
                    ],
                  ),
                ),
                if (isCurrent)
                  const Icon(
                    Icons.check_circle_rounded,
                    color: MochiColors.coral,
                    size: 22,
                  ),
                if (shielded && data.dead)
                  TextButton(
                    onPressed: () => _restore(site),
                    style: TextButton.styleFrom(
                      foregroundColor: MochiColors.coral,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 36),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('恢复'),
                  ),
                if (!usable)
                  probing
                      ? const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 14),
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      : TextButton(
                          onPressed: () => _probeCollect(site),
                          style: TextButton.styleFrom(
                            foregroundColor: MochiColors.coral,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 36),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: const Text('尝试探测'),
                        ),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () async {
                    await state.toggleFavoriteSite(site);
                    if (mounted) setState(() {});
                  },
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Icon(
                      data.favorite
                          ? Icons.star_rounded
                          : Icons.star_border_rounded,
                      color: data.favorite ? const Color(0xFFFFB340) : muted,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Pick a site: jar/JS sites are used directly, no
  /// confirmation (v0.21). The only stop is a jar site while the
  /// settings master switch is off — selecting it could not
  /// browse, so point at the switch instead of silently
  /// re-enabling what the user turned off.
  Future<void> _pick(VodSite site) async {
    final state = widget.state;
    if (isUnlockableJarSite(site) && !state.siteSupported(site)) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('Spider jar 支持已在设置关闭，开启后即可使用该站点')),
        );
      return;
    }
    // v0.21: remember the pick for the 最近使用 pinned section
    // and tag the remembered scroll position with it.
    _pickedKey = site.key;
    SitePickerSession.recordPick(site.key);
    Navigator.of(context).pop(site);
  }

  /// Foldable section header at a fixed extent
  /// ([sitePickerSectionHeaderExtent]) so scroll-offset math
  /// stays exact (v0.21).
  Widget _sectionHeader({
    required String title,
    required String subtitle,
    required bool expanded,
    required VoidCallback onTap,
    required Color muted,
  }) => InkWell(
    onTap: onTap,
    child: SizedBox(
      height: sitePickerSectionHeaderExtent,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          children: [
            Icon(
              expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
              color: muted,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontWeight: FontWeight.w800, color: muted),
                  ),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: muted),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );

  /// 最近使用 / 全部站点 label at a fixed extent
  /// ([sitePickerLabelHeaderExtent], v0.21).
  Widget _labelHeader(String title, {IconData? icon, required Color muted}) =>
      SizedBox(
        height: sitePickerLabelHeaderExtent,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
          child: Row(
            children: [
              if (icon != null) ...[
                Icon(icon, size: 15, color: muted),
                const SizedBox(width: 5),
              ],
              Text(
                title,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: muted,
                ),
              ),
            ],
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    return AnimatedBuilder(
      animation: state, // health frozen while open (v0.28.38)
      builder: (context, _) {
        final settings = state.settings;
        final healthVersion = state.siteHealth.version;
        final sig = (
          identityHashCode(state.allSites),
          identityHashCode(settings.favoriteSiteKeys),
          settings.spiderJarEnabled,
          settings.autoHideUnavailableSites,
          state.currentSite?.key,
          state.screeningRunning,
          _query,
          _onlyPlayable,
          _unavailableExpanded,
          _shieldedExpanded,
          _speedTesting,
          Object.hashAll(_probingKeys),
          Theme.of(context).brightness,
          MediaQuery.sizeOf(context),
          MediaQuery.textScalerOf(context).scale(1),
        );
        final healthOnly =
            _sheetCache != null &&
            sig == _sheetSig &&
            healthVersion != _builtHealthVersion;
        if (_sheetCache != null && sig == _sheetSig && !healthOnly) {
          return _sheetCache!;
        }
        if (healthOnly) {
          // Health verdicts are frozen while the sheet is open:
          // regroup/resort bursts during screening or background
          // checks reshaped the list under the finger. Verdicts
          // apply on next open, or when screening toggles (in sig).
          return _sheetCache!;
        }
        _sheetSig = sig;
        _builtHealthVersion = healthVersion;
        return _sheetCache = _buildSheet(context);
      },
    );
  }

  Widget _buildSheet(BuildContext context) {
    final state = widget.state;
    final settings = state.settings;
    final favs = settings.favoriteSiteKeys;
    if (!identical(state.allSites, _memoAll) ||
        !identical(favs, _memoFavs) ||
        _memoQuery != _query ||
        _memoJarEnabled != settings.spiderJarEnabled ||
        _memoAutoHide != settings.autoHideUnavailableSites ||
        _memoOnlyPlayable != _onlyPlayable ||
        _memoHealthVersion != state.siteHealth.version) {
      _memoAll = state.allSites;
      _memoFavs = favs;
      _memoQuery = _query;
      _memoJarEnabled = settings.spiderJarEnabled;
      _memoAutoHide = settings.autoHideUnavailableSites;
      _memoOnlyPlayable = _onlyPlayable;
      _memoHealthVersion = state.siteHealth.version;
      _memoGroups = groupSitesForPicker(
        state.allSites,
        favoriteKeys: favs.toSet(),
        query: _query,
        jarEnabled: settings.spiderJarEnabled,
        healthOf: state.siteHealth.healthOf,
        onlyPlayable: _onlyPlayable,
        autoHideUnavailable: settings.autoHideUnavailableSites,
        lockedKeys: state.lockedSiteKeys,
      );
    }
    final groups = _memoGroups;
    // 最近使用 pinned section (v0.21), hidden while searching so
    // hits stay a clean single list. Layout order here must
    // match sitePickerOffsetForSite.
    final recents = _query.isEmpty
        ? recentSitesForPicker(groups.available, SitePickerSession.recentKeys)
        : const <VodSite>[];
    final unavailableExpanded = _unavailableExpanded ?? _query.isNotEmpty;
    final shieldedExpanded = _shieldedExpanded ?? _query.isNotEmpty;
    final muted = Theme.of(context).colorScheme.onSurface
        .withValues(alpha: 0.65);
    final media = MediaQuery.of(context);
    // Safe area: useSafeArea on the sheet plus an explicit height
    // cap below the status bar, so the title never overlaps it
    // (screenshot bug: 「选择点播站点」叠在时间上）.
    final sheetHeight = (media.size.height * 0.85).clamp(
      0.0,
      media.size.height - media.viewPadding.top - 16,
    );
    // Own (transparent) Scaffold so SnackBars show inside the sheet.
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      body: SafeArea(
        top: true,
        child: SizedBox(
          height: sheetHeight,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  margin: const EdgeInsets.only(top: 8, bottom: 4),
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: muted.withValues(alpha: 0.4),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 6, 20, 2),
                child: Text(
                  '选择点播站点',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Wrap(
                  spacing: 4,
                  children: [
                    Text(
                      '可用 ${groups.available.length}',
                      style: TextStyle(fontSize: 12.5, color: muted),
                    ),
                    if (groups.shielded.isNotEmpty)
                      InkWell(
                        onTap: () => setState(
                          () => _shieldedExpanded = !shieldedExpanded,
                        ),
                        child: Text(
                          '· 已屏蔽 ${groups.shielded.length}（点此查看）',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: MochiColors.coral,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    if (groups.unavailable.isNotEmpty)
                      Text(
                        '· 不可用 ${groups.unavailable.length}',
                        style: TextStyle(fontSize: 12.5, color: muted),
                      ),
                    if (state.currentSite != null && _query.isEmpty)
                      InkWell(
                        onTap: _locateCurrent,
                        child: const Text(
                          '· 定位当前',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: MochiColors.coral,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  decoration: const InputDecoration(
                    hintText: '搜索站点名',
                    prefixIcon: Icon(Icons.search_rounded),
                  ),
                  onChanged: (v) {
                    _debounce?.cancel();
                    _debounce = Timer(const Duration(milliseconds: 200), () {
                      if (mounted && _query != v.trim()) {
                        setState(() {
                          _query = v.trim();
                          _unavailableExpanded = null;
                          _shieldedExpanded = null;
                        });
                      }
                    });
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      FilterChip(
                        label: const Text('只看能播的'),
                        selected: _onlyPlayable,
                        onSelected: (v) => setState(() => _onlyPlayable = v),
                      ),
                      const SizedBox(width: 8),
                      FilterChip(
                        label: const Text('自动屏蔽不可用'),
                        selected: settings.autoHideUnavailableSites,
                        onSelected: (v) => state.updateSettings(
                          settings.copyWith(autoHideUnavailableSites: v),
                        ),
                      ),
                      const SizedBox(width: 8),
                      PopupMenuButton<SiteCheckDepth>(
                        enabled: !_speedTesting,
                        tooltip: '测速深度',
                        onSelected: (depth) =>
                            _speedTest(groups.available, depth: depth),
                        itemBuilder: (_) => const [
                          PopupMenuItem(
                            value: SiteCheckDepth.quick,
                            child: Text('快速测速（只看首页有无条目）'),
                          ),
                          PopupMenuItem(
                            value: SiteCheckDepth.deep,
                            child: Text('深度验证（抽样走完播放链）'),
                          ),
                        ],
                        child: IgnorePointer(
                          child: OutlinedButton.icon(
                            onPressed: () {},
                            icon: _speedTesting
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.speed_rounded, size: 16),
                            label: Text(_speedTesting ? '测速中…' : '测速'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 6, 20, 2),
                child: Text(
                  '点「测速」检测站点可用性，结果保存在列表中，不会自动测速',
                  style: TextStyle(fontSize: 12, color: muted),
                ),
              ),
              Expanded(
                child: NotificationListener<ScrollNotification>(
                  onNotification: (notification) {
                    if (notification is ScrollStartNotification &&
                        notification.dragDetails != null) {
                      _userDragged = true;
                    }
                    return false;
                  },
                  child: CustomScrollView(
                    key: _listKey,
                    controller: _listScroll,
                    // 1414-site list: cap off-screen row building
                    // to the perf tier's budget (v0.28; this list
                    // still used Flutter's 250 default).
                    // Cheap fixed rows: prebuild ~9 rows each way
                    // so flings never build on the critical path.
                    scrollCacheExtent: const ScrollCacheExtent.pixels(600),
                    physics: const ClampingScrollPhysics(),
                    slivers: [
                      if (recents.isNotEmpty) ...[
                        SliverToBoxAdapter(
                          child: _labelHeader(
                            '最近使用',
                            icon: Icons.history_rounded,
                            muted: muted,
                          ),
                        ),
                        SliverFixedExtentList.builder(
                          itemExtent: _fixedRowExtent(),
                          itemCount: recents.length,
                          itemBuilder: (_, i) => _siteRow(recents[i]),
                        ),
                        SliverToBoxAdapter(
                          child: _labelHeader('全部站点', muted: muted),
                        ),
                      ],
                      if (groups.available.isNotEmpty)
                        SliverFixedExtentList.builder(
                          itemExtent: _fixedRowExtent(),
                          itemCount: groups.available.length,
                          itemBuilder: (_, i) => _siteRow(groups.available[i]),
                        ),
                      if (groups.shielded.isNotEmpty) ...[
                        SliverToBoxAdapter(
                          child: _sectionHeader(
                            title: '已屏蔽（${groups.shielded.length}）',
                            subtitle: '已在设置关闭的 jar/JS 站与无资源已剔除的站；可查看或恢复',
                            expanded: shieldedExpanded,
                            muted: muted,
                            onTap: () => setState(
                              () => _shieldedExpanded = !shieldedExpanded,
                            ),
                          ),
                        ),
                        if (shieldedExpanded)
                          SliverFixedExtentList.builder(
                            itemExtent: _fixedRowExtent(),
                            itemCount: groups.shielded.length,
                            itemBuilder: (_, i) =>
                                _siteRow(groups.shielded[i], shielded: true),
                          ),
                      ],
                      if (groups.unavailable.isNotEmpty) ...[
                        SliverToBoxAdapter(
                          child: _sectionHeader(
                            title: '不可用（${groups.unavailable.length}）',
                            subtitle: '未知类型站点；可尝试探测采集接口',
                            expanded: unavailableExpanded,
                            muted: muted,
                            onTap: () => setState(
                              () => _unavailableExpanded = !unavailableExpanded,
                            ),
                          ),
                        ),
                        if (unavailableExpanded)
                          SliverFixedExtentList.builder(
                            itemExtent: _fixedRowExtent(),
                            itemCount: groups.unavailable.length,
                            itemBuilder: (_, i) =>
                                _siteRow(groups.unavailable[i]),
                          ),
                      ],
                      if (groups.available.isEmpty &&
                          groups.shielded.isEmpty &&
                          groups.unavailable.isEmpty)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: Center(
                            child: Text(
                              _onlyPlayable
                                  ? '还没有已验证能播的站点\n点「测速」选深度验证检测'
                                  : '没有找到站点，换个关键词试试',
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
