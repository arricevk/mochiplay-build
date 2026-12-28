import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/aggregate_search.dart';

MediaEntry e(
  String title, {
  String year = '',
  String? poster,
  String site = '',
}) => MediaEntry(
  id: '$title-$site',
  title: title,
  url: '',
  year: year,
  poster: poster,
  siteName: site,
);

void main() {
  test('normalise strips quality tags and punctuation', () {
    expect(normalizeSearchTitle('流浪地球2 4K高清'), '流浪地球2');
    expect(normalizeSearchTitle('《狂飙》'), '狂飙');
  });

  test('dedupe merges same title+year, counts sources', () {
    final hits = shapeAggregateResults('狂飙', [
      e('狂飙', year: '2023', site: 'A'),
      e('狂飙 高清', year: '2023', poster: 'p.jpg', site: 'B'),
      e('狂飙', year: '2024', site: 'C'),
    ]);
    expect(hits.length, 2);
    expect(hits.first.sourceCount, 2);
    // Poster-rich entry wins the merge.
    expect(hits.first.entry.siteName, 'B');
  });

  test('exact match ranks above contains noise', () {
    final hits = shapeAggregateResults('流浪地球', [
      e('流浪地球之冒险日记'),
      e('流浪地球'),
      e('地球流浪记'),
    ]);
    expect(hits.first.entry.title, '流浪地球');
  });
}
