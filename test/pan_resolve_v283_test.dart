import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/spider_jar.dart';

http.Response _json(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json'},
);

void main() {
  group('quark share resolve', () {
    test('token -> detail -> direct download', () async {
      final client = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/share/sharepage/token')) {
          return _json({
            'status': 200,
            'code': 0,
            'data': {'stoken': 'st+ok/en='},
          });
        }
        if (path.endsWith('/share/sharepage/detail')) {
          expect(req.url.queryParameters['stoken'], 'st+ok/en=');
          return _json({
            'status': 200,
            'code': 0,
            'data': {
              'list': [
                {
                  'fid': 'f1',
                  'file_name': 'movie.mkv',
                  'dir': false,
                  'file_type': 1,
                  'size': 1000,
                  'share_fid_token': 'tok1',
                },
              ],
            },
          });
        }
        if (path.endsWith('/file/download')) {
          final body = jsonDecode(req.body) as Map;
          expect(body['pwd_id'], 'share123');
          expect(body['fid_token_list'], ['tok1']);
          return _json({
            'status': 200,
            'code': 0,
            'data': [
              {'download_url': 'https://dl.example.com/movie.mkv'},
            ],
          });
        }
        return http.Response('not found', 404);
      });
      final driver = QuarkDriver(
        const CloudAccount(kind: CloudKind.quark, credential: 'cookie-x'),
        client,
      );
      final stream = await driver.resolveShare('share123', 'ab12');
      expect(stream.url, 'https://dl.example.com/movie.mkv');
      expect(stream.headers['Cookie'], 'cookie-x');
    });
  });

  group('aliyun share resolve', () {
    test('share token -> list_by_share -> direct download', () async {
      final client = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/v2/account/token')) {
          return _json({
            'access_token': 'acc',
            'refresh_token': 'ref2',
            'nick_name': 'u',
          });
        }
        if (path.endsWith('/user/getDriveInfo')) {
          return _json({'default_drive_id': 'drive1'});
        }
        if (path.endsWith('/get_share_token')) {
          return _json({'share_token': 'share-tok'});
        }
        if (path.endsWith('/file/list_by_share')) {
          expect(req.headers['x-share-token'], 'share-tok');
          return _json({
            'items': [
              {
                'file_id': 'file1',
                'name': 'movie.mp4',
                'type': 'file',
                'size': 2000,
              },
            ],
          });
        }
        if (path.endsWith('/get_share_link_download_url')) {
          return _json({'download_url': 'https://dl.example.com/a.mp4'});
        }
        return http.Response('not found: $path', 404);
      });
      final driver = AliyunDriver(
        const CloudAccount(kind: CloudKind.aliyun, credential: 'ref1'),
        client,
      );
      final stream = await driver.resolveShare('shareAli', '');
      expect(stream.url, 'https://dl.example.com/a.mp4');
    });
  });

  group('spider parsePlay', () {
    test('empty url surfaces spider msg', () {
      expect(
        () => SpiderJarParser.parsePlay(
          '{"parse":1,"url":"","msg":"请先配置夸克Cookie"}',
          const Episode(name: '第1集', url: 'id1', flag: '夸克原画'),
        ),
        throwsA(
          predicate((e) => e.toString().contains('请先配置夸克Cookie')),
        ),
      );
    });

    test('parse=1 pan share link stays needsResolve with pan marking', () {
      final ep = SpiderJarParser.parsePlay(
        '{"parse":1,"url":"https://pan.quark.cn/s/abc123?pwd=ab12"}',
        const Episode(name: '第1集', url: 'id1', flag: '夸克原画'),
      );
      expect(ep.needsResolve, isTrue);
      expect(ep.panDriveId, 'quark');
      expect(ep.panShareId, 'abc123');
      expect(ep.panCode, 'ab12');
    });
  });

  group('short-drama base64 episode id', () {
    test('episodesFromPlayString keeps id verbatim', () {
      final id = base64Encode(
        utf8.encode('[{"name":"第1集","url":"https://cdn.example.com/a.m3u8"}]'),
      );
      expect(id, startsWith('W3sibmFtZSI6'));
      final eps = SpiderJarParser.episodesFromPlayString(
        '第1集\$$id#第2集\$$id',
        '小薇短剧',
      );
      expect(eps.length, 2);
      expect(eps.first.url, id);
      expect(eps.first.flag, '小薇短剧');
      expect(eps.first.needsResolve, isTrue);
    });

    test('decodeEncodedEpisodeUrl extracts first url', () {
      final id = base64Encode(
        utf8.encode('[{"name":"第1集","url":"https://cdn.example.com/a.m3u8"}]'),
      );
      expect(
        SpiderJarParser.decodeEncodedEpisodeUrl(id),
        'https://cdn.example.com/a.m3u8',
      );
      expect(SpiderJarParser.decodeEncodedEpisodeUrl('plain-id-123'), '');
      expect(
        SpiderJarParser.decodeEncodedEpisodeUrl('https://example.com/x'),
        '',
      );
    });
  });
}
