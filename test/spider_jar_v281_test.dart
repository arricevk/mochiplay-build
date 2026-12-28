import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';

void main() {
  group('v0.28.1 jar relative paths', () {
    test('relative spider jar resolves against config url', () {
      final (url, md5) = JsonCatalogParser.parseSpiderField(
        './jar/fm.jar;md5;0123456789abcdef0123456789abcdef',
        baseUrl: 'https://cfg.example.com/tv/config.json',
      );
      expect(url, 'https://cfg.example.com/tv/jar/fm.jar');
      expect(md5, '0123456789abcdef0123456789abcdef');
    });

    test('site jar without md5 does not inherit global md5', () {
      final result = JsonCatalogParser.parseDetailed(
        '{"spider":"https://cfg/spider.jar;md5=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",'
        '"sites":['
        '{"key":"a","name":"甲","type":3,"api":"csp_Foo",'
        '"jar":"./jar/site.jar"}'
        ']}',
        sourceId: 's1',
        baseUrl: 'https://cfg.example.com/tv/config.json',
      );
      expect(result.sites.single.jarUrl,
          'https://cfg.example.com/tv/jar/site.jar');
      expect(result.sites.single.jarMd5, '');
    });

    test('relative ext segments resolve, flags untouched', () {
      expect(
        JsonCatalogParser.resolveExtPaths(
          './lib/wogg.json',
          baseUrl: 'https://cfg.example.com/tv/config.json',
        ),
        'https://cfg.example.com/tv/lib/wogg.json',
      );
      expect(
        JsonCatalogParser.resolveExtPaths(
          r'http://127.0.0.1:9978/file/token.json$$$./lib/token.json$$$1',
          baseUrl: 'https://cfg.example.com/tv/config.json',
        ),
        r'http://127.0.0.1:9978/file/token.json$$$https://cfg.example.com/tv/lib/token.json$$$1',
      );
      expect(
        JsonCatalogParser.resolveExtPaths(
          'file://TV/ali_token.txt',
          baseUrl: 'https://cfg.example.com/tv/config.json',
        ),
        'file://TV/ali_token.txt',
      );
    });

    test('ext relative path resolves end to end', () {
      final result = JsonCatalogParser.parseDetailed(
        '{"spider":"https://cfg/spider.jar","sites":['
        '{"key":"a","name":"甲","type":3,"api":"csp_Wogg",'
        '"ext":"./lib/wogg.json"}]}',
        sourceId: 's1',
        baseUrl: 'https://cfg.example.com/tv/config.json',
      );
      expect(result.sites.single.ext,
          'https://cfg.example.com/tv/lib/wogg.json');
    });
  });
}
