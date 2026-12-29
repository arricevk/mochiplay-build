import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/elf_check.dart';
import 'package:mochiplay/services/pan_config_sync.dart';
import 'package:mochiplay/services/playback_fallback.dart';
import 'package:mochiplay/services/spider_jar.dart';

void main() {
  tearDown(PanConfigSync.resetForTest);

  group('PanConfigSync', () {
    test('preference map carries Wex keys for quark/baidu', () {
      PanConfigSync.setForTest({'quark': 'qc=1', 'baidu': 'BDUSS=x'});
      final map = PanConfigSync.preferenceMap();
      expect(map['Wex_quark_cookie'], 'qc=1');
      expect(map['Wex_Quark_Cookie'], 'qc=1');
      expect(map['Wex_baidu_cookie'], 'BDUSS=x');
    });

    test('mergeExt overwrites JSON ext, leaves empty/URL ext verbatim', () {
      PanConfigSync.setForTest({'quark': 'qc=1'});
      // v0.28.10 MisaTV semantics: empty ext stays empty, current
      // credential overwrites stale config values.
      expect(PanConfigSync.mergeExt(''), '');
      final existing = jsonDecode(
        PanConfigSync.mergeExt('{"quark":"stale","flag":["qq"]}'),
      ) as Map;
      expect(existing['quark'], 'qc=1');
      expect(existing['flag'], ['qq']);
      expect(
        PanConfigSync.mergeExt('https://example.com/ext.json'),
        'https://example.com/ext.json',
      );
      expect(PanConfigSync.mergeExt('plain-text'), 'plain-text');
    });

    test('auth msg detection', () {
      expect(
        PanConfigSync.isPanAuthError(
          '[quark](auth) 还没有配置夸克 Cookie，请先去配置中心登录夸克',
        ),
        isTrue,
      );
      expect(
        PanConfigSync.isPanAuthError(
          '[baidu](auth) 还没有配置百度网盘 Cookie，请先去配置中心登录百度网盘',
        ),
        isTrue,
      );
      expect(PanConfigSync.isPanAuthError('悦悦播放参数错误'), isFalse);
      expect(PanConfigSync.isPanAuthError('spider 播放接口没有返回地址'), isFalse);
      expect(
        PanConfigSync.authDriveId('[quark](auth) 还没有配置夸克 Cookie'),
        'quark',
      );
    });
  });

  group('fallback chain pan stage', () {
    test('auth error fails fast without parse interfaces', () async {
      var parseCalls = 0;
      final chain = PlaybackFallbackChain(
        sitePlay: () async =>
            throw Exception('[quark](auth) 还没有配置夸克 Cookie，请先去配置中心登录夸克'),
        panResolver: (ep) async => throw Exception('需要先登录夸克网盘'),
        panEpisode: const Episode(
          name: '第1集',
          url: 'https://pan.quark.cn/s/abc123',
          flag: '夸克原画',
          needsResolve: true,
          panDriveId: 'quark',
          panShareId: 'abc123',
        ),
        parses: const [],
        parseResolver: (parse, url) async {
          parseCalls++;
          return (
            url: 'https://cdn.example.com/a.m3u8',
            headers: const <String, String>{},
          );
        },
      );
      await expectLater(
        chain.resolve(
          rawUrl: 'https://pan.quark.cn/s/abc123',
          flag: '夸克原画',
          needsResolve: true,
        ),
        throwsA(
          isA<FallbackFailure>().having(
            (f) => f.attempts.map((a) => a.stage),
            'stages',
            isNot(contains(FallbackStage.parseInterface)),
          ),
        ),
      );
      expect(parseCalls, 0);
    });

    test('host pan resolve wins after spider auth error', () async {
      final chain = PlaybackFallbackChain(
        sitePlay: () async => throw Exception('[quark](auth) 还没有配置夸克 Cookie'),
        panResolver: (ep) async => const Episode(
          name: '第1集',
          url: 'https://cdn.example.com/movie.mkv',
          flag: '夸克原画',
        ),
        panEpisode: const Episode(
          name: '第1集',
          url: 'https://pan.quark.cn/s/abc123',
          flag: '夸克原画',
          needsResolve: true,
          panDriveId: 'quark',
          panShareId: 'abc123',
        ),
      );
      final resolved = await chain.resolve(
        rawUrl: 'https://pan.quark.cn/s/abc123',
        flag: '夸克原画',
        needsResolve: true,
      );
      expect(resolved.stage, FallbackStage.panResolve);
      expect(resolved.url, contains('movie.mkv'));
    });
  });

  group('detail dynamic play fields', () {
    test('vod_play_url as list of maps yields episodes', () {
      final site = VodSite.fromJson({
        'key': 'k1',
        'name': '立播',
        'type': 3,
        'api': 'csp_LiBoGuard',
      });
      final entry = SpiderJarParser.parseDetail(
        jsonEncode({
          'list': [
            {
              'vod_id': '1',
              'vod_name': '天赋',
              'vod_pic': 'https://img.example.com/a.jpg',
              'vod_play_from': '夸克原画',
              'vod_play_url': [
                {'name': '第1集', 'url': 'https://pan.quark.cn/s/abc'},
                {'name': '第2集', 'url': 'https://pan.quark.cn/s/def'},
              ],
            },
          ],
        }),
        site,
      );
      expect(entry, isNotNull);
      expect(entry!.episodes.length, 2);
      expect(entry.episodes.first.flag, '夸克原画');
      expect(entry.episodes.first.panDriveId, 'quark');
    });
  });

  group('ELF check (Go service download)', () {
    List<int> elf(int machine, {int elfClass = 2}) {
      final b = List<int>.filled(64, 0);
      b[0] = 0x7f;
      b[1] = 0x45;
      b[2] = 0x4c;
      b[3] = 0x46;
      b[4] = elfClass;
      b[5] = 1;
      b[18] = machine & 0xff;
      b[19] = (machine >> 8) & 0xff;
      return b;
    }

    test('arm64 passes, x86_64 rejected with readable error', () {
      expect(elfArchError(elf(183)), isNull);
      expect(elfArchError(elf(62)), contains('架构不匹配'));
    });

    test('truncated / non-ELF rejected, never throws', () {
      expect(checkElf(const [1, 2, 3]).valid, isFalse);
      expect(checkElf(List.filled(64, 0)).valid, isFalse);
      expect(elfArchError(const []), isNotNull);
    });
  });
}
