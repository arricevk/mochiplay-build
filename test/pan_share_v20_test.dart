import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/pan_share.dart';
import 'package:mochiplay/services/spider_jar.dart';
import 'package:mochiplay/services/user_source_http.dart';

const _site = VodSite(
  key: 'src|pan',
  name: '网盘站',
  api: 'https://example.com/api.php/provide/vod/',
  type: 1,
  sourceId: 'src',
);

void main() {
  group('PanShare.detect share links', () {
    test('quark with pwd param and fragment tail', () {
      final info = PanShare.detect(
        'https://pan.quark.cn/s/abc123XYZ?pwd=ab12#/list/share',
      )!;
      expect(info.driveId, 'quark');
      expect(info.shareId, 'abc123XYZ');
      expect(info.code, 'ab12');
      expect(info.url, contains('pan.quark.cn/s/abc123XYZ'));
      expect(info.kind, CloudKind.quark);
    });

    test('aliyun both hosts', () {
      expect(
        PanShare.detect('https://www.alipan.com/s/aliShare1')!.driveId,
        'aliyun',
      );
      final info = PanShare.detect(
        'https://www.aliyundrive.com/s/aliShare2?pwd=zz99',
      )!;
      expect(info.driveId, 'aliyun');
      expect(info.shareId, 'aliShare2');
      expect(info.code, 'zz99');
    });

    test('baidu /s/ and surl forms', () {
      final a = PanShare.detect('https://pan.baidu.com/s/1AbCdEfGh?pwd=qwer')!;
      expect(a.driveId, 'baidu');
      expect(a.shareId, '1AbCdEfGh');
      expect(a.code, 'qwer');
      final b = PanShare.detect(
        'https://pan.baidu.com/share/init?surl=AbCdEfGh&pwd=qwer',
      )!;
      expect(b.shareId, 'AbCdEfGh');
      expect(b.code, 'qwer');
    });

    test('115 cdn and main host with password', () {
      final a = PanShare.detect('https://115cdn.com/s/swabc123?password=pw12')!;
      expect(a.driveId, 'pan115');
      expect(a.shareId, 'swabc123');
      expect(a.code, 'pw12');
      expect(PanShare.detect('https://115.com/s/swxyz789')!.driveId, 'pan115');
    });

    test('xunlei, tianyi, 123 variants', () {
      final xl = PanShare.detect(
        'https://pan.xunlei.com/s/VOabc123?pwd=xl12#',
      )!;
      expect(xl.driveId, 'xunlei');
      expect(xl.shareId, 'VOabc123');
      expect(xl.code, 'xl12');
      final ty = PanShare.detect(
        'https://cloud.189.cn/web/share?code=TyCode123',
      )!;
      expect(ty.driveId, 'tianyi');
      expect(ty.shareId, 'TyCode123');
      expect(
        PanShare.detect('https://cloud.189.cn/t/TyCode456')!.shareId,
        'TyCode456',
      );
      expect(
        PanShare.detect('https://www.123pan.com/s/pan123abc')!.driveId,
        'pan123',
      );
      expect(
        PanShare.detect('https://www.123684.com/s/pan123def')!.driveId,
        'pan123',
      );
    });

    test('mobile139 fragment share id', () {
      final url =
          'https://${'yun.139'
              '.com'}/shareweb/#/w/i/mobShare1';
      final info = PanShare.detect(url)!;
      expect(info.driveId, 'mobile139');
      expect(info.shareId, 'mobShare1');
      expect(info.url, url);
    });

    test('schemeless and embedded-in-text links, code as text', () {
      final a = PanShare.detect('pan.quark.cn/s/noScheme1')!;
      expect(a.driveId, 'quark');
      expect(a.url, startsWith('https://'));
      final b = PanShare.detect(
        '夸克链接：https://pan.quark.cn/s/embed123 提取码：cd34',
      )!;
      expect(b.shareId, 'embed123');
      expect(b.code, 'cd34');
    });

    test('ordinary lines are not pan', () {
      expect(PanShare.detect('https://cdn.example.com/a.m3u8'), isNull);
      expect(
        PanShare.detect('https://cdn.example.com/a.m3u8', flag: '夸克4K'),
        isNull,
      );
      expect(PanShare.detect('ep-1'), isNull);
      expect(PanShare.detect(''), isNull);
    });
  });

  group('PanShare.detect bare share id under drive flag', () {
    test('flag names the drive', () {
      final q = PanShare.detect('shareId123', flag: '夸克4K')!;
      expect(q.driveId, 'quark');
      expect(q.shareId, 'shareId123');
      expect(q.url, contains('pan.quark.cn/s/shareId123'));
      expect(PanShare.detect('aliId12345', flag: '阿里云盘')!.driveId, 'aliyun');
      expect(PanShare.detect('swId123456', flag: '115')!.driveId, 'pan115');
      expect(PanShare.detect('xlId123456', flag: '迅雷')!.driveId, 'xunlei');
    });

    test('bare id with code text / glued code / pwd query', () {
      expect(PanShare.detect('shareId123 提取码:ab12', flag: '夸克')!.code, 'ab12');
      expect(PanShare.detect('shareId123|ab12', flag: '夸克')!.code, 'ab12');
      final q = PanShare.detect('shareId123?pwd=ab12', flag: '夸克')!;
      expect(q.shareId, 'shareId123');
      expect(q.code, 'ab12');
    });

    test('driveIdForFlag', () {
      expect(PanShare.driveIdForFlag('夸克4K'), 'quark');
      expect(PanShare.driveIdForFlag('quark'), 'quark');
      expect(PanShare.driveIdForFlag('天翼云盘'), 'tianyi');
      expect(PanShare.driveIdForFlag('移动云盘'), 'mobile139');
      expect(PanShare.driveIdForFlag('123云盘'), 'pan123');
      expect(PanShare.driveIdForFlag('线路A'), isNull);
    });
  });

  group('episodesFromPlayUrl pan lines', () {
    test('pan-only site: bare id + drive flag (七味 shape)', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        r'正片$shareId123',
        playFrom: '夸克4K',
      );
      expect(eps, hasLength(1));
      expect(eps.single.isPanShare, isTrue);
      expect(eps.single.panDriveId, 'quark');
      expect(eps.single.panShareId, 'shareId123');
      expect(eps.single.needsResolve, isTrue);
      expect(eps.single.flag, '夸克4K');
      expect(eps.single.url, contains('pan.quark.cn/s/shareId123'));
    });

    test('share url with trailing code text keeps code', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        r'正片$https://pan.baidu.com/s/1AbCdEfGh 提取码:qwer',
        playFrom: '百度网盘',
      );
      expect(eps.single.panDriveId, 'baidu');
      expect(eps.single.panCode, 'qwer');
    });

    test('schemeless share address is kept and marked', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        r'正片$pan.quark.cn/s/noScheme1',
      );
      expect(eps.single.isPanShare, isTrue);
      expect(eps.single.url, startsWith('https://pan.quark.cn/'));
    });

    test('fragment share link stays one episode', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        r'正片$https://pan.quark.cn/s/frag1234#/list/share',
        playFrom: '夸克',
      );
      expect(eps, hasLength(1));
      expect(eps.single.panShareId, 'frag1234');
    });

    test('pan source beside normal source is not buried', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        '第1集\$https://a/1.m3u8#第2集\$https://a/2.m3u8'
        r'$$$正片$shareId123',
        playFrom: r'线路A$$$夸克4K',
      );
      expect(eps, hasLength(3));
      expect(eps.last.isPanShare, isTrue);
      expect(eps.last.flag, '夸克4K');
      expect(eps.first.alternates, isNot(contains(eps.last.url)));
    });

    test('unknown non-empty line retained raw needsResolve', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(r'正片$opaque-id-9');
      expect(eps, hasLength(1));
      expect(eps.single.url, 'opaque-id-9');
      expect(eps.single.needsResolve, isTrue);
      expect(eps.single.isPanShare, isFalse);
    });

    test('lone raw token retained; placeholder stays empty', () {
      expect(
        JsonCatalogParser.episodesFromPlayUrl(
          'shareId123',
          playFrom: '夸克',
        ).single.isPanShare,
        isTrue,
      );
      expect(JsonCatalogParser.episodesFromPlayUrl(r'正片$暂无资源'), isEmpty);
      expect(JsonCatalogParser.episodesFromPlayUrl(''), isEmpty);
    });
  });

  group('MacCMS down-field pan lines', () {
    test('vod_down_url only: film still has a line', () {
      final page = MacCmsParser.parseJsonPage(
        jsonEncode({
          'code': 1,
          'list': [
            {
              'vod_id': 9,
              'vod_name': '网盘片',
              'vod_play_from': '',
              'vod_play_url': '',
              'vod_down_from': '夸克网盘',
              'vod_down_url': r'正片$https://pan.quark.cn/s/down1234?pwd=ab12',
            },
          ],
        }),
        _site,
      );
      final ep = page.items.single.episodes.single;
      expect(ep.isPanShare, isTrue);
      expect(ep.panShareId, 'down1234');
      expect(ep.panCode, 'ab12');
    });

    test('play + down lines both kept, deduped', () {
      final page = MacCmsParser.parseJsonPage(
        jsonEncode({
          'list': [
            {
              'vod_id': 10,
              'vod_name': '双线路',
              'vod_play_from': '线路A',
              'vod_play_url': r'第1集$https://a/1.m3u8',
              'vod_down_url': r'正片$shareId123',
              'vod_down_from': '阿里云盘',
            },
          ],
        }),
        _site,
      );
      final eps = page.items.single.episodes;
      expect(eps, hasLength(2));
      expect(eps.last.panDriveId, 'aliyun');
    });

    test('XML down field', () {
      const xml = '''<?xml version="1.0" encoding="utf-8"?>
<rss><list page="1" pagecount="1"><video>
<id>3</id><name>XML网盘片</name><type>电影</type><pic></pic><year>2026</year>
<des></des><vod_down_from>夸克</vod_down_from>
<vod_down_url>正片\$shareId123</vod_down_url>
<dl></dl></video></list></rss>''';
      final page = MacCmsParser.parseXmlPage(xml, _site);
      final ep = page.items.single.episodes.single;
      expect(ep.isPanShare, isTrue);
      expect(ep.panDriveId, 'quark');
    });
  });

  group('spider pan lines', () {
    test('episodesFromPlayString marks pan, keeps raw id', () {
      final eps = SpiderJarParser.episodesFromPlayString(
        r'正片$shareId123',
        '夸克4K',
      );
      expect(eps.single.isPanShare, isTrue);
      expect(eps.single.url, 'shareId123');
      expect(eps.single.panShareId, 'shareId123');
      expect(PanShare.fromEpisode(eps.single)!.url, contains('pan.quark.cn'));
    });

    test('parseDetail reads vod_down_url', () {
      final entry = SpiderJarParser.parseDetail(
        jsonEncode({
          'list': [
            {
              'vod_id': '1',
              'vod_name': 'spider网盘片',
              'vod_play_url': '',
              'vod_down_from': '百度网盘',
              'vod_down_url': r'正片$https://pan.baidu.com/s/1AbCdEfGh?pwd=qwer',
            },
          ],
        }),
        _site,
      )!;
      expect(entry.episodes.single.panDriveId, 'baidu');
      expect(entry.episodes.single.panCode, 'qwer');
    });
  });

  group('Episode pan fields json', () {
    test('round-trip and old-data compat', () {
      const ep = Episode(
        name: '正片',
        url: 'https://pan.quark.cn/s/shareId123',
        flag: '夸克4K',
        needsResolve: true,
        panDriveId: 'quark',
        panShareId: 'shareId123',
        panCode: 'ab12',
      );
      final back = Episode.fromJson(ep.toJson());
      expect(back.panDriveId, 'quark');
      expect(back.panShareId, 'shareId123');
      expect(back.panCode, 'ab12');
      final old = Episode.fromJson({'name': '第1集', 'url': 'https://a/1.m3u8'});
      expect(old.isPanShare, isFalse);
      expect(old.panDriveId, '');
    });
  });

  group('PanShare.resolve wired', () {
    final info = PanShare.detect('shareId123', flag: '夸克4K')!;

    test('no account -> needLogin with human message', () async {
      final r = await PanShare.resolve(info, accounts: const []);
      expect(r.status, PanResolveStatus.needLogin);
      expect(r.isReady, isFalse);
      expect(r.message, contains('登录'));
      expect(r.message, isNot(contains('Exception')));
      expect(r.shareUrl, contains('pan.quark.cn'));
    });

    test('logged in -> attempts driver resolve, never fabricated ready', () async {
      final r = await PanShare.resolve(
        info,
        accounts: const [
          CloudAccount(kind: CloudKind.quark, credential: 'cookie-x'),
        ],
      );
      expect(r.status, PanResolveStatus.failed);
      expect(r.isReady, isFalse);
      expect(r.url, isEmpty);
    });

    test('non-pan episode -> unsupported', () async {
      final r = await PanShare.resolveEpisode(
        const Episode(name: '第1集', url: 'https://a/1.m3u8'),
        accounts: const [],
      );
      expect(r.status, PanResolveStatus.unsupported);
    });
  });

  group('error humanisation', () {
    test('Exception prefix stripped, pan hint kept', () {
      final msg = humanizeNetworkError(
        Exception('该影片在站点上没有可播放线路（播放与网盘/下载字段都为空），可换个站点'),
      );
      expect(msg, isNot(contains('Exception')));
      expect(msg, contains('网盘'));
    });
  });
}
