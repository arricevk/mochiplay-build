/// Local header-retry variants for anti-hotlink failures
/// (403/401). Purely local recovery: when a stream rejects the
/// source headers, retry once with a desktop UA + origin
/// Referer, then once with a TV UA and no Referer. No network
/// diagnosis, no external service.
List<Map<String, String>> headerRetryVariants(String url) {
  final uri = Uri.tryParse(url);
  final origin = (uri != null && uri.host.isNotEmpty)
      ? '${uri.scheme}://${uri.host}/'
      : '';
  return [
    {
      'User-Agent':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/124.0 Safari/537.36',
      if (origin.isNotEmpty) 'Referer': origin,
    },
    {
      'User-Agent':
          'Mozilla/5.0 (Linux; Android 11; TV) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/90.0 Mobile Safari/537.36',
      'Referer': '',
    },
  ];
}

/// Whether [error] looks like an anti-hotlink/auth rejection
/// that a header change could plausibly fix.
bool isHeaderRetryableError(String error) =>
    error.contains('403') || error.contains('401');
