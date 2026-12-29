import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/pan_config_sync.dart';

void main() {
  tearDown(() {
    PanConfigSync.resetForTest();
    PanConfigSync.sessionRefresher = null;
  });

  test('self-check report shows lengths only', () {
    PanConfigSync.setForTest({
      'quark': '__pus=aaa; __puus=bbb',
    });
    final report = PanConfigSync.selfCheckReport();
    expect(report, contains('quark:len='));
    expect(report, contains('__pus:len=3'));
    expect(report, contains('同步文件'));
    expect(report, isNot(contains('aaa')));
    expect(report, isNot(contains('bbb')));
  });

  test('refreshSession delegates to installed refresher', () async {
    PanConfigSync.setForTest({'quark': '__pus=a; __puus=b'});
    String? seen;
    PanConfigSync.sessionRefresher = (id) async {
      seen = id;
      return true;
    };
    expect(await PanConfigSync.refreshSession('quark'), isTrue);
    expect(seen, 'quark');
    expect(await PanConfigSync.refreshSession('baidu'), isFalse);
  });
}
