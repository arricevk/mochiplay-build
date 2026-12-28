import '../models.dart';

/// Aggregate-search result shaping (v0.28.23): cross-site
/// results for one film/series arrive duplicated across sites
/// with quality tags glued to titles. Dedupe by normalised
/// title+year (keeping the richest entry) and rank by title
/// match so the exact film floats above same-name noise.
class AggregateHit {
const AggregateHit(this.entry, this.score, this.sourceCount);
final MediaEntry entry;
final int score;

/// How many sites returned this same title (merged dupes).
final int sourceCount;
}

final _qualityTag = RegExp(
r'(4k|2160p|1080p|720p|hdr|杜比|蓝光|高清|超清|国语|粤语|中字|字幕|完整版|未删减|抢先版|tc|hd|bd)',
caseSensitive: false,
);
final _punct = RegExp(r'[\s·・:：\-—_.,，。!！?？《》〈〉「」『』\[\]()（）/\\|]+');

/// Title identity for dedupe: lowercased, quality tags and
/// punctuation stripped, season markers kept （第X季 distinguishes
/// series seasons).
String normalizeSearchTitle(String title) {
var t = title.toLowerCase().replaceAll(_qualityTag, '');
t = t.replaceAll(_punct, '');
return t.trim();
}

/// Match score of [entry] for [query]: exact > prefix > contains,
/// plus small bonuses for poster/year/episodes already present
/// (richer entries play with fewer extra calls).
int aggregateScore(String query, MediaEntry entry) {
final q = normalizeSearchTitle(query);
final t = normalizeSearchTitle(entry.title);
var score = 0;
if (t == q) {
score += 100;
} else if (t.startsWith(q)) {
score += 70;
} else if (t.contains(q)) {
score += 45;
} else if (q.isNotEmpty && q.contains(t) && t.isNotEmpty) {
score += 25;
}
// Shorter titles are closer matches for the same query.
score -= (t.length - q.length).clamp(0, 20);
if (entry.poster!= null && entry.poster!.isNotEmpty) score += 5;
if (entry.year.isNotEmpty) score += 3;
if (entry.episodes.isNotEmpty) score += 4;
if (entry.remarks.isNotEmpty) score += 1;
return score;
}

/// Dedupe + rank [entries] for [query]. Same normalised
/// title+year merges into one hit (best-scored entry kept,
/// sourceCount counts the merged sites).
List<AggregateHit> shapeAggregateResults(
String query,
List<MediaEntry> entries,
) {
final byKey = <String, AggregateHit>{};
for (final e in entries) {
final key = '${normalizeSearchTitle(e.title)}|${e.year}';
final score = aggregateScore(query, e);
final existing = byKey[key];
if (existing == null) {
byKey[key] = AggregateHit(e, score, 1);
} else if (score > existing.score) {
byKey[key] = AggregateHit(e, score, existing.sourceCount + 1);
} else {
byKey[key] = AggregateHit(
existing.entry,
existing.score,
existing.sourceCount + 1,
);
}
}
final hits = byKey.values.toList()
..sort((a, b) {
final byScore = b.score.compareTo(a.score);
if (byScore!= 0) return byScore;
return b.sourceCount.compareTo(a.sourceCount);
});
return hits;
}
