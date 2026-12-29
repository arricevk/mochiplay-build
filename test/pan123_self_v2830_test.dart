import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/pan123_self.dart';

void main() {
  group('123 条目解析 v0.28.30', () {
    test('PascalCase 字段 + etag/s3keyFlag 原样保留', () {
      final e = Pan123Entry.fromJson({
        'FileId': 123456,
        'FileName': 'movie.mkv',
        'Size': 987654321,
        'Type': 0,
        'Etag': 'abc123etag',
        'S3KeyFlag': 'flag-xyz',
        'DownloadUrl': 'https://thumb.example/x.jpg',
      });
      expect(e.fileId, 123456);
      expect(e.isDirectory, isFalse);
      expect(e.etag, 'abc123etag');
      expect(e.s3keyFlag, 'flag-xyz');
    });

    test('Type=1 目录; camelCase 兜底; 字符串数字', () {
      final e = Pan123Entry.fromJson({
        'fileId': '42',
        'fileName': '剧集',
        'size': '0',
        'type': 1,
        'etag': '',
        's3KeyFlag': 'k',
      });
      expect(e.fileId, 42);
      expect(e.isDirectory, isTrue);
      expect(e.s3keyFlag, 'k');
    });

    test('encodePick/decodePick 往返保留 etag/s3key', () {
      const e = Pan123Entry(
        fileId: 7,
        name: 'a b.mkv',
        size: 100,
        type: 0,
        etag: 'etag-1',
        s3keyFlag: 's3-1',
      );
      final back = Pan123Entry.decodePick(e.encodePick())!;
      expect(back.fileId, 7);
      expect(back.name, 'a b.mkv');
      expect(back.etag, 'etag-1');
      expect(back.s3keyFlag, 's3-1');
      expect(Pan123Entry.decodePick(''), isNull);
      expect(Pan123Entry.decodePick('!!!'), isNull);
    });
  });

  group('123 分页 v0.28.30', () {
    test('parsePage Next/Total + hasMore 停页规则', () {
      final p1 = pan123ParsePage({
        'code': 0,
        'data': {
          'Next': '100',
          'Total': 150,
          'InfoList': [
            {'FileId': 1, 'FileName': 'a.mkv', 'Size': 1, 'Type': 0},
          ],
        },
      });
      expect(p1.hasMore, isTrue);
      expect(p1.total, 150);
      final last = pan123ParsePage({
        'data': {
          'Next': '-1',
          'InfoList': [
            {'FileId': 2, 'FileName': 'b.mkv', 'Size': 1, 'Type': 0},
          ],
        },
      });
      expect(last.hasMore, isFalse);
      expect(
        pan123ParsePage({
          'data': {'Next': '5', 'InfoList': []},
        }).hasMore,
        isFalse,
      );
      expect(pan123ParsePage({}).entries, isEmpty);
    });

    test('share/get 参数: parentFileId 小写p, next=0, Page 递增', () {
      final q = pan123ShareListQuery(
        shareKey: 'sk',
        sharePwd: 'pw',
        parentFileId: '0',
        page: 2,
      );
      expect(q['parentFileId'], '0');
      expect(q.containsKey('ParentFileId'), isFalse);
      expect(q['next'], '0');
      expect(q['Page'], '2');
      expect(q['shareKey'], 'sk');
      expect(q['SharePwd'], 'pw');
      expect(q['limit'], '100');
    });

    test('个人盘 list 参数全集', () {
      final q = pan123PersonalListQuery(parentFileId: '9', page: 3);
      expect(q['driveId'], '0');
      expect(q['parentFileId'], '9');
      expect(q['Page'], '3');
      expect(q['next'], '0');
      expect(q['trashed'], 'false');
      expect(q['operateType'], '4');
    });
  });

  group('123 download_info v0.28.30', () {
    const e = Pan123Entry(
      fileId: 7,
      name: 'a.mkv',
      size: 100,
      type: 0,
      etag: 'etag-1',
      s3keyFlag: 's3-1',
    );

    test('个人盘 body 必填字段回传 etag/s3keyFlag 非空', () {
      final b = pan123DownloadInfoBody(e);
      expect(b, {
        'driveId': 0,
        'etag': 'etag-1',
        'fileId': 7,
        'fileName': 'a.mkv',
        's3keyFlag': 's3-1',
        'size': 100,
        'type': 0,
      });
    });

    test('分享 body: shareKey/SharePwd, 无 driveId/fileName/type', () {
      final b = pan123ShareDownloadInfoBody(
        shareKey: 'sk',
        sharePwd: 'pw',
        e: e,
      );
      expect(b['shareKey'], 'sk');
      expect(b['SharePwd'], 'pw');
      expect(b['etag'], 'etag-1');
      expect(b['s3keyFlag'], 's3-1');
      expect(b.containsKey('driveId'), isFalse);
      expect(b.containsKey('fileName'), isFalse);
    });

    test('直链: DownloadUrl/DownloadURL + params base64 解包', () {
      expect(
        pan123DirectUrl({
          'data': {'DownloadUrl': 'https://cdn/a'},
        }),
        'https://cdn/a',
      );
      expect(
        pan123DirectUrl({
          'data': {'DownloadURL': 'https://cdn/b'},
        }),
        'https://cdn/b',
      );
      final wrapped =
          'https://yun.123pan.com/x?params=${base64Encode(utf8.encode('https://cdn/real.mkv'))}';
      expect(
        pan123DirectUrl({
          'data': {'DownloadUrl': wrapped},
        }),
        'https://cdn/real.mkv',
      );
      expect(pan123DirectUrl({'data': {}}), '');
    });
  });

  group('MyPan 识别 v0.28.30', () {
    test('站点: api mypan / 站名我的网盘', () {
      expect(pan123IsMyPanSite(api: 'csp_MyPanGuard', name: 'x'), isTrue);
      expect(pan123IsMyPanSite(api: 'csp_X', name: '我的网盘'), isTrue);
      expect(pan123IsMyPanSite(api: 'csp_X', name: '电影'), isFalse);
    });

    test('type_id mine: 优先, 三盘劫持其余放行蜘蛛', () {
      expect(pan123MyPanHostDrive(typeId: 'mine:123'), 'pan123');
      expect(pan123MyPanHostDrive(typeId: 'mine:xunlei'), 'xunlei');
      expect(pan123MyPanHostDrive(typeId: 'mine:139'), 'mobile139');
      expect(pan123MyPanHostDrive(typeId: 'mine:quark'), isNull);
      expect(pan123MyPanHostDrive(typeId: 'mine:guangya'), isNull);
    });

    test('tab 名兜底: 123/迅雷/移动, 光鸭天翼不劫持', () {
      expect(pan123MyPanHostDrive(name: '123'), 'pan123');
      expect(pan123MyPanHostDrive(name: '迅雷'), 'xunlei');
      expect(pan123MyPanHostDrive(name: '移动'), 'mobile139');
      expect(pan123MyPanHostDrive(name: '光鸭'), isNull);
      expect(pan123MyPanHostDrive(name: '天翼'), isNull);
    });
  });
}
