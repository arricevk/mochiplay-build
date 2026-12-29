import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/pan139_self.dart';

List<int> _hex(String s) => List<int>.generate(
  s.length ~/ 2,
  (i) => int.parse(s.substring(i * 2, i * 2 + 2), radix: 16),
);

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('MD5 (RFC 1321 vectors)', () {
    test('known digests', () {
      expect(pan139Md5HexOfString(''), 'd41d8cd98f00b204e9800998ecf8427e');
      expect(pan139Md5HexOfString('abc'), '900150983cd24fb0d6963f7d28e17f72');
      expect(
        pan139Md5HexOfString('message digest'),
        'f96b697d7cb7938d525a2f31aaf161d0',
      );
      expect(
        pan139Md5HexOfString('abcdefghijklmnopqrstuvwxyz'),
        'c3fcd3d76192e4007dfb496cca67e13b',
      );
      expect(
        pan139Md5HexOfString(
          '1234567890123456789012345678901234567890'
          '1234567890123456789012345678901234567890',
        ),
        '57edf4a22be3c955ac49da2e2107b67a',
      );
      expect(pan139Md5Hex(utf8.encode('abc')), pan139Md5HexOfString('abc'));
    });
  });

  group('AES (FIPS-197 / SP 800-38A vectors)', () {
    test('AES-128 block', () {
      final aes = Pan139Aes(_hex('000102030405060708090a0b0c0d0e0f'));
      final ct = aes.encryptBlock(_hex('00112233445566778899aabbccddeeff'));
      expect(_toHex(ct), '69c4e0d86a7b0430d8cdb78070b4c55a');
      expect(_toHex(aes.decryptBlock(ct)), '00112233445566778899aabbccddeeff');
    });

    test('AES-256 block', () {
      final aes = Pan139Aes(
        _hex(
          '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f',
        ),
      );
      final ct = aes.encryptBlock(_hex('00112233445566778899aabbccddeeff'));
      expect(_toHex(ct), '8ea2b7ca516745bfeafc49904b496089');
      expect(_toHex(aes.decryptBlock(ct)), '00112233445566778899aabbccddeeff');
    });

    test('AES-128 CBC first blocks match SP 800-38A F.2.1', () {
      final aes = Pan139Aes(_hex('2b7e151628aed2a6abf7158809cf4f3c'));
      final iv = _hex('000102030405060708090a0b0c0d0e0f');
      final pt = _hex(
        '6bc1bee22e409f96e93d7e117393172a'
        'ae2d8a571e03ac9c9eb76fac45af8e51',
      );
      final ct = aes.cbcEncrypt(pt, iv);
      // PKCS7 adds a full padding block after the two NIST blocks.
      expect(ct.length, 48);
      expect(
        _toHex(ct.sublist(0, 32)),
        '7649abac8119b246cee98e9b12e9197d'
        '5086cb9b507219ee95db113a917678b2',
      );
      expect(aes.cbcDecrypt(ct, iv), pt);
    });

    test('ECB roundtrip and bad padding rejected', () {
      final aes = Pan139Aes(utf8.encode(pan139ShareAesKey));
      final ct = aes.ecbEncrypt(utf8.encode('hello 139'));
      expect(utf8.decode(aes.ecbDecrypt(ct)), 'hello 139');
      expect(
        () => aes.cbcDecrypt(<int>[1, 2, 3], List<int>.filled(16, 0)),
        throwsFormatException,
      );
    });
  });

  group('calSign', () {
    test('encodeURIComponent JS semantics', () {
      expect(
        pan139EncodeUriComponent('{"a":"/ b!~*\'()"}'),
        '%7B%22a%22%3A%22%2F%20b!~*\'()%22%7D',
      );
      expect(pan139EncodeUriComponent('移动'), '%E7%A7%BB%E5%8A%A8');
    });

    // Expected values computed independently (Python hashlib,
    // same algorithm statement as OpenList calSign).
    test('known vectors', () {
      expect(
        pan139CalSign(
          '{"fileId":"abc123"}',
          '2026-12-29 09:30:00',
          'AbCdEfGh12345678',
        ),
        'CCE7307163E3FB1704BA1BA97436BA08',
      );
      expect(
        pan139CalSign(
          '{"parentFileId":"/","pageInfo":{"pageCursor":"","pageSize":100}}',
          '2026-01-01 00:00:01',
          '0123456789abcdef',
        ),
        '67C9D58A8C48DD7115B1ADF260161D36',
      );
    });

    test('sign body header shape', () {
      final sign = pan139SignBody(
        '{"fileId":"abc123"}',
        now: DateTime(2026, 12, 29, 9, 30),
        randStr: 'AbCdEfGh12345678',
      );
      expect(sign.ts, '2026-12-29 09:30:00');
      expect(
        sign.headerValue,
        '2026-12-29 09:30:00,AbCdEfGh12345678,'
        'CCE7307163E3FB1704BA1BA97436BA08',
      );
    });
  });

  group('authorization parse / refresh decision', () {
    // Fake fixture, not a real credential.
    const pc = 'pc:13800000000:tokA|partB|partC|1893456000000';
    const b64 = 'cGM6MTM4MDAwMDAwMDA6dG9rQXxwYXJ0QnxwYXJ0Q3wxODkzNDU2MDAwMDAw';

    test('all shapes parse to same auth', () {
      for (final input in <String>[pc, 'Basic $pc', b64, 'Basic $b64']) {
        final auth = pan139ParseAuthorization(input);
        expect(auth, isNotNull, reason: input);
        expect(auth!.account, '13800000000');
        expect(auth.token, 'tokA|partB|partC|1893456000000');
        expect(auth.expiresAtMs, 1893456000000);
        expect(auth.base64Value, b64);
      }
      expect(pan139ParseAuthorization(''), isNull);
      expect(pan139ParseAuthorization('not-a-token'), isNull);
      expect(pan139ParseAuthorization('pc:onlytwo'), isNull);
    });

    test('header forms', () {
      expect(pan139AuthorizationHeader(pc), 'Basic $b64');
      expect(
        pan139AuthorizationHeader(pc, form: Pan139AuthorizationForm.plainPc),
        'Basic $pc',
      );
      expect(pan139AuthorizationHeader('junk'), '');
    });

    test('refresh decision thresholds (15 days)', () {
      final auth = pan139ParseAuthorization(pc)!;
      final exp = DateTime.fromMillisecondsSinceEpoch(1893456000000);
      expect(
        pan139RefreshDecision(
          auth,
          now: exp.subtract(const Duration(days: 16)),
        ),
        Pan139RefreshDecision.notNeeded,
      );
      expect(
        pan139RefreshDecision(
          auth,
          now: exp.subtract(const Duration(days: 14)),
        ),
        Pan139RefreshDecision.refresh,
      );
      expect(
        pan139RefreshDecision(auth, now: exp.add(const Duration(seconds: 1))),
        Pan139RefreshDecision.expired,
      );
      final noExp = pan139ParseAuthorization('pc:13800000000:tokOnly')!;
      expect(pan139RefreshDecision(noExp), Pan139RefreshDecision.unknown);
    });

    test('refresh request body and response parse', () {
      final auth = pan139ParseAuthorization(pc)!;
      expect(
        pan139RefreshRequestBody(auth),
        '<root><token>tokA|partB|partC|1893456000000</token>'
        '<account>13800000000</account><clienttype>656</clienttype></root>',
      );
      final result = pan139ParseRefreshResponse(
        '<root><return>0</return>'
        '<token>newTok|b|c|1999999999000</token>'
        '<expiretime>2592000</expiretime><desc>ok</desc></root>',
      );
      expect(result.success, isTrue);
      expect(result.expireTime, 2592000);
      final renewed = pan139ApplyRefresh(auth, result)!;
      expect(renewed.rawPc, 'pc:13800000000:newTok|b|c|1999999999000');
      expect(renewed.expiresAtMs, 1999999999000);
      final failed = pan139ParseRefreshResponse(
        '<root><return>1</return><desc>bad</desc></root>',
      );
      expect(failed.success, isFalse);
      expect(pan139ApplyRefresh(auth, failed), isNull);
    });
  });

  group('headers / route', () {
    const pc = 'pc:13800000000:tokA|partB|partC|1893456000000';

    test('personal headers carry sign and channel constants', () {
      final h = pan139PersonalHeaders(
        credential: pc,
        bodyJson: '{"fileId":"abc123"}',
        now: DateTime(2026, 12, 29, 9, 30),
        randStr: 'AbCdEfGh12345678',
      );
      expect(h['Mcloud-Version'], '7.14.0');
      expect(h['Mcloud-Channel'], '1000101');
      expect(h['Mcloud-Client'], '10701');
      expect(h['Mcloud-Sign'], contains('CCE7307163E3FB1704BA1BA97436BA08'));
      expect(h['Authorization'], startsWith('Basic cGM6'));
      expect(h['X-Yun-Client-Info'], pan139YunClientInfo);
    });

    test('legacy headers use lowercase mcloud keys', () {
      final h = pan139LegacyHeaders(
        credential: pc,
        bodyJson: '{}',
        randStr: '0123456789abcdef',
      );
      expect(h.containsKey('mcloud-sign'), isTrue);
      expect(h['Referer'], 'https://yun.139.com/w/');
    });

    test('share headers guest has no authorization', () {
      expect(pan139ShareHeaders().containsKey('Authorization'), isFalse);
      expect(
        pan139ShareHeaders(credential: pc)['Authorization'],
        startsWith('Basic '),
      );
    });

    test('route body and host parse', () {
      expect(pan139RouteRequestBody('13800000000'), <String, Object?>{
        'userInfo': <String, Object?>{
          'userType': 1,
          'accountType': 1,
          'accountName': '13800000000',
        },
        'modAddrType': 1,
      });
      final hosts = pan139ParseRouteHosts(<String, Object?>{
        'success': true,
        'data': <String, Object?>{
          'routePolicyList': <Object?>[
            <String, Object?>{
              'modName': 'personal',
              'httpsUrl': 'https://personal-kd-njs.yun.139.com/hcy/',
            },
            <String, Object?>{
              'modName': 'group',
              'httpsUrl': 'https://group.yun.139.com/hcy',
            },
            <String, Object?>{'modName': 'other', 'httpsUrl': 'https://x'},
          ],
        },
      });
      expect(hosts.personal, 'https://personal-kd-njs.yun.139.com/hcy');
      expect(hosts.group, 'https://group.yun.139.com/hcy');
      expect(hosts.family, '');
      expect(hosts.hasPersonal, isTrue);
      expect(pan139ParseRouteHosts('not json').hasPersonal, isFalse);
    });
  });

  group('share envelope and bodies', () {
    test('sorted json key order', () {
      expect(
        pan139SortedJson(<String, Object?>{
          'b': 1,
          'a': <String, Object?>{
            'd': <int>[2, 1],
            'c': 'x',
          },
        }),
        '{"a":{"c":"x","d":[2,1]},"b":1}',
      );
    });

    test('share bodies field shapes', () {
      expect(
        pan139ShareListBody(linkId: 'link123', passwd: '8888'),
        <String, Object?>{
          'getOutLinkInfoReq': <String, Object?>{
            'account': '',
            'linkID': 'link123',
            'passwd': '8888',
            'pCaID': 'root',
          },
        },
      );
      expect(
        pan139ShareContentInfoBody(
          account: '13800000000',
          linkId: 'link123',
          contentId: 'co1',
        )['getContentInfoFromOutLinkReq'],
        containsPair('contentId', 'co1'),
      );
      final dl = pan139ShareDownloadBody(
        account: '13800000000',
        linkId: 'link123',
        coIds: <String>['co1'],
      );
      expect((dl['dlFromOutLinkReqV3']! as Map)['coIDLst'], <String, Object?>{
        'item': <String>['co1'],
      });
    });

    // Expected payload computed independently with openssl
    // aes-128-cbc, key PVGDwmcvfs1uV3d1, IV 00..0f, over the
    // sorted JSON of the list body below.
    test('encrypt with fixed IV matches openssl vector', () {
      final payload = pan139ShareEncryptBody(
        pan139ShareListBody(linkId: 'link123', passwd: '8888'),
        iv: List<int>.generate(16, (i) => i),
      );
      expect(
        payload,
        'AAECAwQFBgcICQoLDA0ODznHs9TCE12YuyittQJ7M3NUlVFUaW1XmrKoV0iD+H2vNK'
        'XNplIhn50Lf0rAdclkJcao5ok7bcN8d5AP77MgT8P5/s8OsVjgzJ93sdYwGHFsJz6J'
        'Q7NUXe6Y0Xw+ltYcWQ==',
      );
      final plain = pan139ShareDecryptBody(payload);
      expect(
        plain,
        '{"getOutLinkInfoReq":{"account":"","linkID":"link123",'
        '"pCaID":"root","passwd":"8888"}}',
      );
    });

    test('decrypt tolerates plain JSON response', () {
      expect(pan139ShareDecryptBody('{"success":true}'), '{"success":true}');
    });
  });

  group('share / personal response parse', () {
    test('share list entries', () {
      final list = pan139ParseShareList(<String, Object?>{
        'success': true,
        'code': '0',
        'data': <String, Object?>{
          'lkName': '分享名',
          'caLst': <Object?>[
            <String, Object?>{
              'caId': 'ca1',
              'caName': '目录',
              'udTime': '20261229093000',
            },
          ],
          'coLst': <Object?>[
            <String, Object?>{
              'coId': 'co1',
              'coName': 'movie.mkv',
              'coSize': '12345',
              'coType': 3,
              'presentURL': 'https://preview.example/x',
            },
          ],
        },
      });
      expect(list.success, isTrue);
      expect(list.entries.length, 2);
      expect(list.entries[0].isDirectory, isTrue);
      expect(list.entries[1].size, 12345);
      expect(list.entries[1].presentUrl, 'https://preview.example/x');
    });

    test('content info and download priority', () {
      final info = pan139ParseShareContentInfo(
        '{"success":true,"data":{"contentInfo":'
        '{"presentURL":"https://p","cdnDownLoadUrl":"https://c"}}}',
      );
      expect(info.presentUrl, 'https://p');
      expect(info.cdnDownloadUrl, 'https://c');
      final dl = pan139ParseShareDownload(<String, Object?>{
        'success': true,
        'data': <String, Object?>{
          'downloadURL': 'https://d',
          'redrUrl': 'https://r',
          'extInfo': <String, Object?>{'cdnDownloadUrl': 'https://cdn'},
        },
      });
      expect(dl.bestUrl, 'https://cdn');
      expect(
        pan139ParseShareDownload(<String, Object?>{
          'data': <String, Object?>{'redrUrl': 'https://r'},
        }).bestUrl,
        'https://r',
      );
    });

    test('personal download url cdnSwitch logic', () {
      expect(
        pan139ParsePersonalDownloadUrl(<String, Object?>{
          'data': <String, Object?>{
            'url': 'https://u',
            'cdnUrl': 'https://cdn',
            'cdnSwitch': true,
          },
        }),
        'https://cdn',
      );
      expect(
        pan139ParsePersonalDownloadUrl(<String, Object?>{
          'data': <String, Object?>{
            'url': 'https://u',
            'cdnUrl': 'https://cdn',
            'cdnSwitch': false,
          },
        }),
        'https://u',
      );
      expect(pan139ParsePersonalDownloadUrl(null), '');
    });
  });
}
