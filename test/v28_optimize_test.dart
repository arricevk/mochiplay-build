import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/pages/vod_tab.dart';
import 'package:mochiplay/services/cloud_sms.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/site_health.dart';

/// v0.28: 网盘官网重新登录入口/失效识别，播放器进度条片头片尾
/// 标记 + 竖屏按钮，MacCMS 详情字段补全与站点名三行显示。
void main() {
  group('MacCMS detail fields (v0.28)', () {
    const site = VodSite(
      key: 'src|s1',
      name: '优质资源｜高清影视',
      api: 'https://example.com/api.php/provide/vod/',
      type: 1,
      sourceId: 'src',
    );

    test('JSON: remarks/area/lang/director/actor/douban/time/total', () {
      final page = MacCmsParser.parseJsonPage(
        '{"code":1,"page":1,"pagecount":1,"list":[{'
        '"vod_id":9,"vod_name":"样剧","type_name":"国产剧",'
        '"vod_pic":"https://x/p.jpg","vod_remarks":"更新至第20集",'
        '"vod_year":"2026","vod_area":"大陆","vod_lang":"国语",'
        '"vod_director":"王之","vod_actor":"王阳、孙千",'
        '"vod_score":"8.1","vod_douban_score":"8.5",'
        '"vod_time":"2026-12-27 10:00:00","vod_total":40,'
        '"vod_content":"<p>简介正文</p>"}]}',
        site,
      );
      final e = page.items.single;
      expect(e.remarks, '更新至第20集');
      expect(e.area, '大陆');
      expect(e.language, '国语');
      expect(e.director, '王之');
      expect(e.actors, '王阳、孙千');
      expect(e.rating, '8.1');
      expect(e.doubanRating, '8.5');
      expect(e.updatedAt, '2026-12-27 10:00:00');
      expect(e.totalEpisodes, '40');
      expect(e.siteName, '优质资源｜高清影视');
      expect(e.description, contains('简介正文'));
    });

    test('XML: note/lang/actor/director/last fields', () {
      final page = MacCmsParser.parseXmlPage(
        '<rss><list page="1" pagecount="1"><video>'
        '<id>3</id><name>样片</name><type>电影</type>'
        '<pic>https://x/p.jpg</pic><lang>粤语</lang><area>香港</area>'
        '<year>2025</year><note>高清修复版</note>'
        '<actor>甲、乙</actor><director>丙</director>'
        '<des>简介</des><last>2026-12-01</last>'
        '</video></list></rss>',
        site,
      );
      final e = page.items.single;
      expect(e.remarks, '高清修复版');
      expect(e.language, '粤语');
      expect(e.area, '香港');
      expect(e.actors, '甲、乙');
      expect(e.director, '丙');
      expect(e.updatedAt, '2026-12-01');
      expect(e.siteName, '优质资源｜高清影视');
    });

    test('mergeDetailMeta: detail wins, list fills gaps', () {
      const full = MediaEntry(id: 'a', title: 't', url: '', director: '详情导演');
      const entry = MediaEntry(
        id: 'a',
        title: 't',
        url: '',
        director: '列表导演',
        actors: '列表演员',
        remarks: '更新至第5集',
      );
      final merged = mergeDetailMeta(full, entry);
      expect(merged.director, '详情导演');
      expect(merged.actors, '列表演员');
      expect(merged.remarks, '更新至第5集');
    });

    test('MediaEntry JSON round-trips the new fields', () {
      const e = MediaEntry(
        id: 'a',
        title: 't',
        url: 'u',
        remarks: 'r',
        area: '大陆',
        language: '国语',
        director: 'd',
        actors: 'a1',
        doubanRating: '8.5',
        updatedAt: '2026-12-27',
        totalEpisodes: '40',
        siteName: '站',
      );
      final back = MediaEntry.fromJson(e.toJson());
      expect(back.remarks, 'r');
      expect(back.doubanRating, '8.5');
      expect(back.siteName, '站');
      expect(back.totalEpisodes, '40');
    });
  });

  group('detail meta display (v0.28)', () {
    test('parts include area/language/remarks/total, de-duped', () {
      const entry = MediaEntry(
        id: 'a',
        title: 't',
        url: '',
        group: '国产剧',
        year: '2026',
        area: '大陆',
        language: '国语',
        remarks: '更新至第20集',
        totalEpisodes: '40',
      );
      final parts = detailMetaParts(entry, const DetailMeta());
      expect(parts, ['2026', '大陆', '国产剧', '国语', '更新至第20集', '共40集']);
    });

    test('parseDetailMeta reads 语言/更新时间 labels', () {
      final meta = parseDetailMeta('语言：国语\n更新时间：2026-12-27\n简介。');
      expect(meta.language, '国语');
      expect(meta.updatedAt, '2026-12-27');
      expect(meta.synopsis, '简介。');
    });

    test('douban label is distinct from generic rating', () {
      expect(detailRatingLabel('8.5', label: '豆瓣'), '豆瓣 8.5');
      expect(detailRatingLabel('0.0', label: '豆瓣'), isNull);
    });
  });

  group('skip markers on progress bar (v0.28)', () {
    test('fractions for intro end / outro start', () {
      final marks = skipMarkerFractions(
        duration: const Duration(seconds: 1000),
        introSeconds: 90,
        outroSeconds: 60,
      );
      expect(marks.intro, closeTo(0.09, 1e-9));
      expect(marks.outro, closeTo(0.94, 1e-9));
    });

    test('unset / unknown duration / out-of-range yield no tick', () {
      expect(
        skipMarkerFractions(
          duration: Duration.zero,
          introSeconds: 90,
          outroSeconds: 60,
        ).intro,
        isNull,
      );
      final marks = skipMarkerFractions(
        duration: const Duration(seconds: 100),
        introSeconds: 0,
        outroSeconds: 600,
      );
      expect(marks.intro, isNull);
      expect(marks.outro, isNull);
    });

    test('portrait VOD bar carries 片头/片尾， live does not', () {
      expect(
        playerBarLabels(fullscreen: false, isLive: false),
        containsAllInOrder(['选集', '片头', '片尾', '更多']),
      );
      expect(
        playerBarLabels(fullscreen: false, isLive: true),
        isNot(contains('片头')),
      );
    });
  });

  group('cloud re-login (v0.28)', () {
    test('expired-login errors are recognised, network errors are not', () {
      expect(cloudErrorLooksLikeExpiredLogin(Exception('401 未登录')), isTrue);
      expect(cloudErrorLooksLikeExpiredLogin(Exception('token已过期')), isTrue);
      expect(
        cloudErrorLooksLikeExpiredLogin(Exception('SocketException: 断网')),
        isFalse,
      );
      expect(cloudErrorLooksLikeExpiredLogin(Exception('请求超时')), isFalse);
    });
  });

  group('site screening (v0.28)', () {
    VodSite site(String name) =>
        VodSite(key: name, name: name, api: 'https://x/', type: 1);
    SiteHealth health({
      SiteHealthLevel level = SiteHealthLevel.playable,
      int? ms,
      int ok = 0,
      int fail = 0,
      DateTime? at,
    }) => SiteHealth(
      status: SiteHealthStatus.ok,
      level: level,
      latencyMs: ms,
      successCount: ok,
      failCount: fail,
      checkedAt: at ?? DateTime(2026, 12, 27),
    );

    test('success rate sorts before latency inside playable', () {
      final fastFlaky = site('fast-flaky');
      final slowSteady = site('slow-steady');
      final map = {
        fastFlaky.key: health(ms: 300, ok: 5, fail: 5),
        slowSteady.key: health(ms: 900, ok: 19, fail: 1),
      };
      final sorted = sortSitesByHealth(
        [fastFlaky, slowSteady],
        favoriteKeys: const {},
        healthOf: (s) => map[s.key]!,
        now: DateTime(2026, 12, 27, 12),
      );
      expect(sorted.first.key, 'slow-steady');
    });

    test('counters round-trip through JSON', () {
      final h = health(ok: 7, fail: 3);
      final back = SiteHealth.fromJson(h.toJson());
      expect(back.successCount, 7);
      expect(back.failCount, 3);
      expect(back.successRate, closeTo(0.7, 1e-9));
    });

    test('incremental targets: old pending only, oldest first, capped', () {
      final now = DateTime(2026, 12, 27, 12);
      final sites = [site('a'), site('b'), site('c'), site('d'), site('e')];
      final map = {
        'a': health(
          level: SiteHealthLevel.pending,
          at: now.subtract(const Duration(hours: 3)),
        ),
        'b': health(
          level: SiteHealthLevel.pending,
          at: now.subtract(const Duration(minutes: 10)),
        ),
        'c': health(at: now.subtract(const Duration(days: 2))),
        'd': const SiteHealth(),
        'e': health(
          level: SiteHealthLevel.noResource,
          at: now.subtract(const Duration(days: 2)),
        ),
      };
      final targets = incrementalRetestTargets(
        sites,
        healthOf: (s) => map[s.key]!,
        now: now,
        limit: 1,
      );
      // d (never checked) is oldest, then a; b too recent,
      // c playable and e noResource are never auto-retested.
      expect(targets.map((s) => s.key), ['d']);
      final all = incrementalRetestTargets(
        sites,
        healthOf: (s) => map[s.key]!,
        now: now,
      );
      expect(all.map((s) => s.key), ['d', 'a']);
    });
  });

  group('site name three-line tier (v0.28)', () {
    test('very long name takes the three-line extent', () {
      const s = VodSite(
        key: 'k',
        name: '优质资源｜高清影视蓝光原盘精选合集专线站点极速更新每日同步全网首发专线',
        api: 'https://example.com/',
        type: 1,
      );
      expect(
        siteRowExtent(s, crossWidth: 390, textScale: 1),
        siteRowExtentThreeLines,
      );
    });
  });
}
