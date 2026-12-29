import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/pages/vod_tab.dart';

void main() {
  test('display name strips emoji decoration', () {
    expect(sitePickerDisplayName('🍉短剧｜好看🍉'), '短剧｜好看');
    expect(sitePickerDisplayName('🌐飞球｜体育🌐'), '飞球｜体育');
    expect(sitePickerDisplayName('💓逸动┃4K💓'), '逸动┃4K');
    expect(sitePickerDisplayName('普通站'), '普通站');
    expect(sitePickerDisplayName('🍉'), '🍉');
  });
  test('fixed row extent tier exists', () {
    expect(sitePickerFixedRowExtent, 64);
  });
}
