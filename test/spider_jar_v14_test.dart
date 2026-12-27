import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/vod_tab.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/settings.dart';

void main() {
  group('parseSpiderField', () {
    test('url;md5= form', () {
      final (url, md5) = JsonCatalogParser.parseSpiderField(
        'https://example.com/spider.jar;md5=ABCDEF0123456789ABCDEF0123456789',
      );
      expect(url, 'https://example.com/spider.jar');
      expect(md5, 'abcdef0123456789abcdef0123456789');
    });

    test('bare url and protocol-relative', () {
      expect(JsonCatalogParser.parseSpiderField('https://a/b.jar'), (
        'https://a/b.jar',
        '',
      ));
      expect(JsonCatalogParser.parseSpiderField('//a/b.jar'), (
        'https://a/b.jar',
        '',
      ));
      expect(JsonCatalogParser.parseSpiderField(''), ('', ''));
    });

    test('bare md5 segment', () {
      final (_, md5) = JsonCatalogParser.parseSpiderField(
        'https://a/b.jar;0123456789abcdef0123456789abcdef',
      );
      expect(md5, '0123456789abcdef0123456789abcdef');
    });
  });

  group('config spider extraction', () {
    test('sites inherit config spider, site jar overrides', () {
      final result = JsonCatalogParser.parseDetailed(
        '{"spider":"https://cfg/spider.jar;md5=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",'
        '"sites":['
        '{"key":"a","name":"甲","type":3,"api":"csp_Foo"},'
        '{"key":"b","name":"乙","type":3,"api":"csp_Bar",'
        '"jar":"https://site/other.jar;md5=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}'
        ']}',
        sourceId: 's1',
      );
      expect(result.sites.length, 2);
      expect(result.sites[0].jarUrl, 'https://cfg/spider.jar');
      expect(result.sites[0].jarMd5, 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
      expect(result.sites[1].jarUrl, 'https://site/other.jar');
      expect(
        result.sites[1].jarApprovalKey,
        'md5:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      );
      expect(result.notes.join(), contains('Spider jar'));
    });

    test('jar fields survive site json round-trip', () {
      const site = VodSite(
        key: 'k',
        name: 'n',
        api: 'csp_Foo',
        type: 3,
        jarUrl: 'https://a/b.jar',
        jarMd5: 'abc',
      );
      final back = VodSite.fromJson(site.toJson());
      expect(back.jarUrl, 'https://a/b.jar');
      expect(back.jarMd5, 'abc');
      expect(back.kind, SiteKind.jar);
    });
  });

  group('jar gating', () {
    const jarSite = VodSite(
      key: 'j',
      name: 'jar站',
      api: 'csp_Foo',
      type: 3,
      jarUrl: 'https://a/b.jar',
      jarMd5: 'abc',
    );

    test('supportedWhen follows the master switch', () {
      expect(jarSite.supported, isFalse);
      expect(jarSite.supportedWhen(jarEnabled: false), isFalse);
      expect(jarSite.supportedWhen(jarEnabled: true), isTrue);
    });

    test('picker groups jar sites by switch', () {
      // Jar sites with a declared jar are available (tap to use
      // directly) even with the switch off; with auto-hide on +
      // lockedKeys (switch off) they fold into shielded.
      final off = groupSitesForPicker([jarSite], favoriteKeys: const {});
      expect(off.available.length, 1);
      expect(off.unavailable, isEmpty);
      final shielded = groupSitesForPicker(
        [jarSite],
        favoriteKeys: const {},
        autoHideUnavailable: true,
        lockedKeys: const {'j'},
      );
      expect(shielded.available, isEmpty);
      expect(shielded.shielded.length, 1);
      final on = groupSitesForPicker(
        [jarSite],
        favoriteKeys: const {},
        jarEnabled: true,
      );
      expect(on.available.length, 1);
      expect(on.unavailable, isEmpty);
    });

    test('settings default on (v0.21); manual off round-trips', () {
      const s = AppSettings();
      expect(s.spiderJarEnabled, isTrue);
      expect(s.spiderJsEnabled, isTrue);
      final back = AppSettings.fromJson(
        s
            .copyWith(spiderJarEnabled: false, spiderJarApproved: ['md5:abc'])
            .toJson(),
      );
      // Marker persisted: a manual off after v0.21 stays off.
      expect(back.spiderJarEnabled, isFalse);
      expect(back.spiderJarApproved, ['md5:abc']);
    });
  });
}
