import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';

void main() {
  group('hasPlayableAddress (v0.28.45 regression)', () {
    test('catalog card with no url/episodes is not playable', () {
      const e = MediaEntry(id: '1', title: '片', url: '');
      // playableEpisodes synthesises an empty episode — never empty.
      expect(e.playableEpisodes.isNotEmpty, isTrue);
      expect(e.hasPlayableAddress, isFalse);
    });

    test('episodes with empty urls are not playable', () {
      const e = MediaEntry(
        id: '1',
        title: '片',
        url: '',
        episodes: [Episode(name: '正片', url: '')],
      );
      expect(e.hasPlayableAddress, isFalse);
    });

    test('direct url, episode url and alternates count', () {
      expect(
        const MediaEntry(id: '1', title: '片', url: 'https://x/1.m3u8')
            .hasPlayableAddress,
        isTrue,
      );
      expect(
        const MediaEntry(
          id: '1',
          title: '片',
          url: '',
          episodes: [Episode(name: '正片', url: 'id-123')],
        ).hasPlayableAddress,
        isTrue,
      );
      expect(
        const MediaEntry(
          id: '1',
          title: '片',
          url: '',
          episodes: [
            Episode(name: '正片', url: '', alternates: ['https://x/2.m3u8'])
          ],
        ).hasPlayableAddress,
        isTrue,
      );
    });
  });
}
