/// Minimal tolerant HTML DOM parser for the XPath site engine.
///
/// Deliberately small: it understands tags, attributes (quoted /
/// unquoted), void elements, raw-text elements (script/style),
/// comments, CDATA, entity decoding and the common optional-close
/// tags (li/p/tr/td/…). It is not a full HTML5 tree builder — enough
/// for the listing/detail pages XPath rules scrape.
library;

abstract class HtmlNode {
  HtmlElement? parent;

  /// Document root element reached by walking parents.
  HtmlElement get root {
    var node = this;
    while (node.parent != null) {
      node = node.parent!;
    }
    return node as HtmlElement;
  }
}

class HtmlText extends HtmlNode {
  HtmlText(this.text);
  final String text;
}

class HtmlElement extends HtmlNode {
  HtmlElement(this.tag, [Map<String, String>? attributes])
    : attributes = attributes ?? <String, String>{};

  /// Lower-cased tag name; the synthetic document root is `#document`.
  final String tag;
  final Map<String, String> attributes;
  final List<HtmlNode> children = [];

  bool get isDocument => tag == '#document';

  String? attr(String name) => attributes[name.toLowerCase()];

  List<HtmlElement> get childElements =>
      children.whereType<HtmlElement>().toList();

  /// All descendant elements in document order (excluding self).
  Iterable<HtmlElement> get descendants sync* {
    for (final child in children) {
      if (child is HtmlElement) {
        yield child;
        yield* child.descendants;
      }
    }
  }

  /// Recursive text content (script/style bodies included).
  String get textContent {
    final buf = StringBuffer();
    void walk(HtmlNode node) {
      if (node is HtmlText) buf.write(node.text);
      if (node is HtmlElement) node.children.forEach(walk);
    }

    children.forEach(walk);
    return buf.toString();
  }

  /// Direct text-node children concatenated.
  String get ownText =>
      children.whereType<HtmlText>().map((t) => t.text).join();

  @override
  String toString() => '<$tag ${attributes.entries.join(' ')}>';
}

const _voidTags = {
  'area',
  'base',
  'br',
  'col',
  'embed',
  'hr',
  'img',
  'input',
  'link',
  'meta',
  'param',
  'source',
  'track',
  'wbr',
};

const _rawTextTags = {'script', 'style', 'textarea', 'title'};

/// Opening one of these implicitly closes an open sibling of the
/// listed tags (common in listing markup without closing tags).
const _autoClose = <String, Set<String>>{
  'li': {'li'},
  'p': {'p'},
  'tr': {'tr', 'td', 'th'},
  'td': {'td', 'th'},
  'th': {'td', 'th'},
  'option': {'option'},
  'dt': {'dt', 'dd'},
  'dd': {'dt', 'dd'},
};

/// Parse [html] into a `#document` root element.
HtmlElement parseHtml(String html) {
  final root = HtmlElement('#document');
  final stack = <HtmlElement>[root];
  var i = 0;
  final n = html.length;

  void addText(String raw, {bool decode = true}) {
    if (raw.isEmpty) return;
    final text = decode ? decodeHtmlEntities(raw) : raw;
    if (text.isEmpty) return;
    final node = HtmlText(text)..parent = stack.last;
    stack.last.children.add(node);
  }

  while (i < n) {
    final lt = html.indexOf('<', i);
    if (lt < 0) {
      addText(html.substring(i));
      break;
    }
    if (lt > i) addText(html.substring(i, lt));

    // Comments / doctype / processing instructions / CDATA.
    if (html.startsWith('<!--', lt)) {
      final end = html.indexOf('-->', lt + 4);
      i = end < 0 ? n : end + 3;
      continue;
    }
    if (html.startsWith('<![CDATA[', lt)) {
      final end = html.indexOf(']]>', lt + 9);
      addText(
        end < 0 ? html.substring(lt + 9) : html.substring(lt + 9, end),
        decode: false,
      );
      i = end < 0 ? n : end + 3;
      continue;
    }
    if (html.startsWith('<!', lt) || html.startsWith('<?', lt)) {
      final end = html.indexOf('>', lt + 2);
      i = end < 0 ? n : end + 1;
      continue;
    }

    final gt = _tagEnd(html, lt);
    if (gt < 0) {
      addText(html.substring(lt));
      break;
    }
    var inner = html.substring(lt + 1, gt).trim();
    i = gt + 1;
    if (inner.isEmpty) continue;

    if (inner.startsWith('/')) {
      // Closing tag: pop up to the matching open element, if any.
      final name = inner
          .substring(1)
          .trim()
          .split(RegExp(r'\s'))
          .first
          .toLowerCase();
      for (var s = stack.length - 1; s >= 1; s--) {
        if (stack[s].tag == name) {
          stack.length = s;
          break;
        }
      }
      continue;
    }

    final selfClosing = inner.endsWith('/');
    if (selfClosing) inner = inner.substring(0, inner.length - 1).trim();
    final nameMatch = RegExp(r'^([A-Za-z][A-Za-z0-9:_-]*)').firstMatch(inner);
    if (nameMatch == null) {
      addText('<$inner>');
      continue;
    }
    final tag = nameMatch.group(1)!.toLowerCase();
    final attrs = _parseAttrs(inner.substring(nameMatch.end));

    final closes = _autoClose[tag];
    if (closes != null) {
      while (stack.length > 1 && closes.contains(stack.last.tag)) {
        stack.removeLast();
      }
    }

    final element = HtmlElement(tag, attrs)..parent = stack.last;
    stack.last.children.add(element);

    if (_rawTextTags.contains(tag) && !selfClosing) {
      // Raw body up to the matching close tag (no entity decoding for
      // script/style; title/textarea keep entities).
      final close = RegExp(
        '</$tag\\s*>',
        caseSensitive: false,
      ).firstMatch(html.substring(i));
      final bodyEnd = close == null ? n : i + close.start;
      final body = html.substring(i, bodyEnd);
      if (body.isNotEmpty) {
        final decode = tag == 'title' || tag == 'textarea';
        final node = HtmlText(decode ? decodeHtmlEntities(body) : body)
          ..parent = element;
        element.children.add(node);
      }
      i = close == null ? n : bodyEnd + close.end - close.start;
      continue;
    }

    if (!selfClosing && !_voidTags.contains(tag)) {
      stack.add(element);
    }
  }
  return root;
}

/// Index of the `>` ending the tag starting at [lt], quote-aware.
int _tagEnd(String html, int lt) {
  String? quote;
  for (var i = lt + 1; i < html.length; i++) {
    final ch = html[i];
    if (quote != null) {
      if (ch == quote) quote = null;
    } else if (ch == '"' || ch == "'") {
      quote = ch;
    } else if (ch == '>') {
      return i;
    }
  }
  return -1;
}

Map<String, String> _parseAttrs(String rest) {
  final attrs = <String, String>{};
  final re = RegExp(
    r'''([A-Za-z_:][A-Za-z0-9:_.-]*)\s*(?:=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'`=<>]+)))?''',
  );
  for (final m in re.allMatches(rest)) {
    final name = m.group(1)!.toLowerCase();
    final value = m.group(2) ?? m.group(3) ?? m.group(4) ?? '';
    attrs.putIfAbsent(name, () => decodeHtmlEntities(value));
  }
  return attrs;
}

const _namedEntities = <String, String>{
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': ' ',
  'copy': '©',
  'reg': '®',
  'hellip': '…',
  'mdash': '—',
  'ndash': '–',
  'laquo': '«',
  'raquo': '»',
  'middot': '·',
  'lsquo': '‘',
  'rsquo': '’',
  'ldquo': '“',
  'rdquo': '”',
};

String decodeHtmlEntities(String text) {
  if (!text.contains('&')) return text;
  return text.replaceAllMapped(
    RegExp(r'&(#x[0-9a-fA-F]+|#\d+|[A-Za-z][A-Za-z0-9]+);?'),
    (m) {
      final body = m.group(1)!;
      if (body.startsWith('#x') || body.startsWith('#X')) {
        final code = int.tryParse(body.substring(2), radix: 16);
        return code == null ? m.group(0)! : String.fromCharCode(code);
      }
      if (body.startsWith('#')) {
        final code = int.tryParse(body.substring(1));
        return code == null ? m.group(0)! : String.fromCharCode(code);
      }
      return _namedEntities[body.toLowerCase()] ?? m.group(0)!;
    },
  );
}
