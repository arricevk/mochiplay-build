import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/pan_share.dart';

String enc(Object? v) => base64Encode(utf8.encode(jsonEncode(v)));

void main() {
  group('Base64-JSON pan id (v0.28.33)', () {
    test('a=pan139 + b shareId/fileId/pwd recognised', () {
      final id = enc({
        'a': 'pan139',
        'b': {
          'shareId': 'linkAbc123',
          'fileId': 'coFile9',
          'pwd': 'ab12',
          'fileName': 'movie2.mkv',
        },
      });
      final info = PanShare.detect(id)!;
      expect(info.driveId, 'mobile139');
      expect(info.shareId, 'linkAbc123');
      expect(info.code, 'ab12');
      expect(info.fileId, 'coFile9');
      expect(info.fileName, 'movie2.mkv');
      expect(info.url, contains('shareweb'));
    });

    test('b carries share URL', () {
      final shareUrl =
          'https://yun.'
          '139.com/shareweb/#/w/i/linkXyz9';
      final info = PanShare.detect(
        enc({
          'a': 'pan139',
          'b': {'shareUrl': shareUrl},
        }),
      )!;
      expect(info.driveId, 'mobile139');
      expect(info.shareId, 'linkXyz9');
    });

    test('b as bare string share id with glued code', () {
      final info = PanShare.detect(
        enc({'a': 'pan139', 'b': 'linkBare77|cd34'}),
      )!;
      expect(info.shareId, 'linkBare77');
      expect(info.code, 'cd34');
    });

    test('drive token only names login condition', () async {
      final info = PanShare.detect(enc({'a': 'pan139', 'b': {}}))!;
      expect(info.driveId, 'mobile139');
      expect(info.shareId, isEmpty);
      final r = await PanShare.resolve(info, accounts: const []);
      // v0.28.36: empty share id is an incomplete link, caught
      // before any login/guest attempt.
      expect(r.status, PanResolveStatus.failed);
      expect(r.message, contains('没带分享链接'));
    });

    test('other drive tokens', () {
      expect(
        PanShare.detect(
          enc({
            'a': 'panquark',
            'b': {'shareId': 'q1abc'},
          }),
        )!.driveId,
        'quark',
      );
      expect(
        PanShare.detect(
          enc({
            'a': 'panuc',
            'b': {'shareId': 'u1abc'},
          }),
        )!.driveId,
        'uc',
      );
      expect(PanShare.driveIdForFlag('pan139'), 'mobile139');
      expect(PanShare.driveIdForFlag('panuc'), 'uc');
    });

    test('non-pan base64 JSON stays unrecognised', () {
      expect(
        PanShare.detect(
          enc({
            'a': 'movie',
            'b': {'id': '12345'},
          }),
        ),
        isNull,
      );
      expect(PanShare.detect('not-base64!!'), isNull);
    });

    test('markEpisode stamps pan markers incl fileId', () {
      final id = enc({
        'a': 'pan139',
        'b': {'shareId': 'linkMark1', 'fileId': 'coMark2'},
      });
      final ep = PanShare.markEpisode(
        Episode(name: 'dl', url: id, needsResolve: true),
      );
      expect(ep.panDriveId, 'mobile139');
      expect(ep.panShareId, 'linkMark1');
      expect(ep.panFileId, 'coMark2');
      expect(ep.url, id);
      expect(PanShare.fromEpisode(ep)!.fileId, 'coMark2');
    });

    test('b as JSON string (double-encoded, v0.28.34 real shape)', () {
      final info = PanShare.detect(
        enc({
          'a': 'pan139',
          'b': jsonEncode({
            'shareId': 'linkNested1',
            'fileId': 'coNested2',
            'pwd': 'ef56',
            'fileName': 'cross2.mkv',
          }),
        }),
      )!;
      expect(info.driveId, 'mobile139');
      expect(info.shareId, 'linkNested1');
      expect(info.code, 'ef56');
      expect(info.fileId, 'coNested2');
      expect(info.fileName, 'cross2.mkv');
    });

    test('triple-encoded b still unwraps within depth bound', () {
      final info = PanShare.detect(
        enc({
          'a': 'pan139',
          'b': jsonEncode({
            'share': jsonEncode({'linkId': 'linkDeep3', 'pwd': 'gh78'}),
          }),
        }),
      )!;
      expect(info.shareId, 'linkDeep3');
      expect(info.code, 'gh78');
    });

    test('b JSON string carrying share URL', () {
      final shareUrl =
          'https://yun.'
          '139.com/shareweb/#/w/i/linkNestedUrl';
      final info = PanShare.detect(
        enc({
          'a': 'pan139',
          'b': jsonEncode({'shareUrl': shareUrl}),
        }),
      )!;
      expect(info.shareId, 'linkNestedUrl');
    });

    test('unsupported message explains missing condition', () async {
      final r = await PanShare.resolveEpisode(
        const Episode(name: 'x', url: 'opaque-id-123'),
        accounts: const [],
      );
      expect(r.status, PanResolveStatus.unsupported);
      expect(r.message, contains('网盘标记'));
    });
  });
}
