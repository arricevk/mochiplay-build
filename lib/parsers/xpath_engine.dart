/// XPath subset evaluator over the lightweight [HtmlElement] DOM,
/// covering what TVBox csp_XPath rules actually use:
///
/// - paths: `//tag`, `/tag`, relative `tag`, `.`, `..`, `*`
/// - axes: `following-sibling::`, `preceding-sibling::`, `parent::`,
///   `child::`, `descendant::`, `descendant-or-self::`, `self::`,
///   `ancestor::`, `ancestor-or-self::`, `following::`, `preceding::`
/// - parenthesised primaries: `(//a)[1]`, `(//a)[last()]`,
///   `(//div)[2]/span` — predicates apply to the whole node-set,
///   unlike `//a[1]` which is per-parent
/// - predicates: `[@a='v']`, `[@a]`, `[contains(@a,'v')]`,
///   `[contains(text(),'v')]`, `[starts-with(@a,'v')]`, `[text()='v']`,
///   `[normalize-space()='v']`, `[n]`, `[last()]`, `[position()=n]`,
///   existence `[span]`, joined with `and` / `or`
/// - terminals: `text()`, `@attr`, `node()`
/// - union `a | b`, and whole-expression `normalize-space(…)` /
///   `string(…)`
///
/// Results are [HtmlElement]s and/or [String]s (text()/attribute).
/// With `scoped: true` a leading `/` or `//` is evaluated relative to
/// the context node — the convention XPath rule sub-expressions use
/// (e.g. cateName `/a/text()` inside a cateNode element).
library;

import 'html_dom.dart';

class XPath {
  /// Evaluate [expr] against [context]. Never throws on a malformed
  /// expression — returns an empty list instead (rules in the wild
  /// are messy; one bad field must not kill a page).
  static List<Object> evaluate(
    String expr,
    HtmlNode context, {
    bool scoped = false,
  }) {
    var e = expr.trim();
    if (e.isEmpty) return const [];
    // Whole-expression string functions.
    final fn = RegExp(r'^(?:normalize-space|string)\s*\(').firstMatch(e);
    if (fn != null && e.endsWith(')')) {
      final inner = e.substring(fn.end, e.length - 1).trim();
      if (inner.isEmpty || inner == '.') {
        return [_normalizeSpace(_nodeText(context))];
      }
      final values = evaluate(inner, context, scoped: scoped);
      if (values.isEmpty) return const [];
      return [_normalizeSpace(_valueText(values.first))];
    }
    final out = <Object>[];
    final seen = <Object>{};
    for (final part in _splitTop(e, '|')) {
      for (final value in _evalPath(part.trim(), context, scoped: scoped)) {
        if (seen.add(value)) out.add(value);
      }
    }
    return out;
  }

  static List<HtmlElement> elements(
    String expr,
    HtmlNode context, {
    bool scoped = false,
  }) =>
      evaluate(expr, context, scoped: scoped).whereType<HtmlElement>().toList();

  /// First result as a trimmed string: attribute/text values as-is,
  /// elements via their text content.
  static String stringValue(
    String expr,
    HtmlNode context, {
    bool scoped = false,
  }) {
    final values = evaluate(expr, context, scoped: scoped);
    if (values.isEmpty) return '';
    return _valueText(values.first).trim();
  }

  static String _valueText(Object value) => switch (value) {
    HtmlElement e => e.textContent,
    HtmlText t => t.text,
    _ => value.toString(),
  };

  static String _nodeText(HtmlNode node) => switch (node) {
    HtmlElement e => e.textContent,
    HtmlText t => t.text,
    _ => '',
  };

  static String _normalizeSpace(String s) =>
      s.replaceAll(RegExp(r'\s+'), ' ').trim();

  // ---------------------------------------------------------- paths

  static List<Object> _evalPath(
    String expr,
    HtmlNode context, {
    required bool scoped,
  }) {
    if (expr.isEmpty) return const [];
    // Parenthesised primary (v0.28.36): `(expr)[pred]/step…`.
    // The inner node-set is evaluated whole, predicates filter
    // it as one list (positional = global position), then any
    // trailing steps continue from the survivors.
    if (expr.startsWith('(')) {
      final close = _matchingParen(expr, 0);
      if (close > 0) {
        final inner = expr.substring(1, close).trim();
        var values = evaluate(inner, context, scoped: scoped);
        var tail = expr.substring(close + 1).trim();
        while (tail.startsWith('[')) {
          final end = _matchingBracket(tail, 0);
          if (end < 0) break;
          final pred = tail.substring(1, end).trim();
          values = _applyPredicate(pred, values);
          tail = tail.substring(end + 1).trim();
        }
        if (tail.isEmpty) return values;
        if (tail.startsWith('/')) {
          final descendant = tail.startsWith('//');
          final steps = _splitSteps(tail.substring(descendant ? 2 : 1));
          for (var i = 0; i < steps.length; i++) {
            final (step, stepDescendant) = steps[i];
            values = _evalStep(
              step,
              values,
              descendant: i == 0
                  ? descendant || stepDescendant
                  : stepDescendant,
            );
            if (values.isEmpty) break;
          }
          return values;
        }
        return values;
      }
    }
    var rest = expr;
    List<HtmlNode> current;
    var descendantNext = false;

    if (rest.startsWith('//')) {
      current = [scoped ? context : context.root];
      descendantNext = true;
      rest = rest.substring(2);
    } else if (rest.startsWith('/')) {
      current = [scoped ? context : context.root];
      rest = rest.substring(1);
    } else if (rest.startsWith('.//')) {
      current = [context];
      descendantNext = true;
      rest = rest.substring(3);
    } else if (rest.startsWith('./')) {
      current = [context];
      rest = rest.substring(2);
    } else {
      current = [context];
    }
    if (rest.isEmpty) return current.cast<Object>();

    final steps = _splitSteps(rest);
    List<Object> values = current.cast<Object>();
    for (var s = 0; s < steps.length; s++) {
      final (step, descendant) = steps[s];
      final useDescendant = s == 0 ? descendantNext || descendant : descendant;
      values = _evalStep(step, values, descendant: useDescendant);
      if (values.isEmpty) break;
    }
    return values;
  }

  static int _matchingParen(String s, int start) =>
      _matching(s, start, '(', ')');
  static int _matchingBracket(String s, int start) =>
      _matching(s, start, '[', ']');

  static int _matching(String s, int start, String open, String close) {
    var depth = 0;
    String? quote;
    for (var i = start; i < s.length; i++) {
      final ch = s[i];
      if (quote != null) {
        if (ch == quote) quote = null;
        continue;
      }
      if (ch == "'" || ch == '"') {
        quote = ch;
      } else if (ch == open) {
        depth++;
      } else if (ch == close) {
        depth--;
        if (depth == 0) return i;
      }
    }
    return -1;
  }

  /// Split a path into (step, precededByDoubleSlash) pairs.
  static List<(String, bool)> _splitSteps(String path) {
    final steps = <(String, bool)>[];
    var depth = 0;
    String? quote;
    var start = 0;
    var descendant = false;
    var i = 0;
    while (i < path.length) {
      final ch = path[i];
      if (quote != null) {
        if (ch == quote) quote = null;
        i++;
        continue;
      }
      if (ch == "'" || ch == '"') {
        quote = ch;
      } else if (ch == '[' || ch == '(') {
        depth++;
      } else if (ch == ']' || ch == ')') {
        depth--;
      } else if (ch == '/' && depth == 0) {
        final step = path.substring(start, i).trim();
        if (step.isNotEmpty) steps.add((step, descendant));
        if (i + 1 < path.length && path[i + 1] == '/') {
          descendant = true;
          i++;
        } else {
          descendant = false;
        }
        start = i + 1;
      }
      i++;
    }
    final last = path.substring(start).trim();
    if (last.isNotEmpty) steps.add((last, descendant));
    return steps;
  }

  static List<Object> _evalStep(
    String step,
    List<Object> inputs, {
    required bool descendant,
  }) {
    // Parse "axis::test[pred][pred]" / "@attr" / "text()".
    var axis = 'child';
    var rest = step;
    final axisMatch = RegExp(r'^([a-z-]+)::').firstMatch(rest);
    if (axisMatch != null) {
      axis = axisMatch.group(1)!;
      rest = rest.substring(axisMatch.end);
    }
    final bracket = _firstBracket(rest);
    final test = (bracket < 0 ? rest : rest.substring(0, bracket)).trim();
    final predicates = bracket < 0
        ? const <String>[]
        : _predicates(rest.substring(bracket));

    final out = <Object>[];
    final seen = <Object>{};
    void emit(Object v) {
      if (seen.add(v)) out.add(v);
    }

    for (final input in inputs) {
      if (input is! HtmlNode) continue;
      // Contexts whose candidate lists predicates apply to. For a
      // descendant step, `//div[1]` means "div that is the first div
      // child of its parent", i.e. candidates are grouped per parent.
      final groups = <List<Object>>[];
      if (descendant && axis == 'child') {
        final scopes = <HtmlNode>[
          input,
          if (input is HtmlElement) ...input.descendants,
        ];
        for (final scope in scopes) {
          groups.add(_candidates(test, 'child', scope));
        }
      } else if (descendant && axis == 'descendant-or-self') {
        groups.add(_candidates(test, axis, input));
      } else {
        groups.add(_candidates(test, axis, input));
      }
      for (final group in groups) {
        var list = group;
        for (final pred in predicates) {
          list = _applyPredicate(pred, list);
          if (list.isEmpty) break;
        }
        list.forEach(emit);
      }
    }
    return out;
  }

  static List<Object> _candidates(String test, String axis, HtmlNode node) {
    // Terminals.
    if (test.startsWith('@')) {
      if (node is! HtmlElement) return const [];
      final value = node.attr(test.substring(1).trim());
      return value == null ? const [] : [value];
    }
    if (test == 'text()') {
      if (node is! HtmlElement) return const [];
      return [
        for (final t in node.children.whereType<HtmlText>())
          if (t.text.trim().isNotEmpty) t.text,
      ];
    }
    if (test == '.' || test == 'self::node()' || axis == 'self') {
      return _matches(test == '.' ? 'node()' : test, node) ? [node] : const [];
    }
    if (test == '..' || axis == 'parent') {
      final parent = node.parent;
      if (parent == null) return const [];
      return _matches(test == '..' ? 'node()' : test, parent)
          ? [parent]
          : const [];
    }

    Iterable<HtmlNode> pool;
    switch (axis) {
      case 'child':
        pool = node is HtmlElement ? node.children : const [];
      case 'descendant':
        pool = node is HtmlElement ? node.descendants : const [];
      case 'descendant-or-self':
        pool = [node, if (node is HtmlElement) ...node.descendants];
      case 'following-sibling':
        pool = _siblings(node, after: true);
      case 'preceding-sibling':
        pool = _siblings(node, after: false);
      case 'ancestor':
        pool = _ancestors(node);
      case 'ancestor-or-self':
        pool = [node, ..._ancestors(node)];
      case 'following':
        pool = _following(node);
      case 'preceding':
        pool = _preceding(node);
      case 'attribute':
        if (node is HtmlElement) {
          final value = node.attr(test);
          return value == null ? const [] : [value];
        }
        return const [];
      default:
        pool = node is HtmlElement ? node.children : const [];
    }
    return [
      for (final candidate in pool)
        if (_matches(test, candidate)) candidate,
    ];
  }

  static bool _matches(String test, HtmlNode node) {
    if (test == 'node()' || test == '*') return node is HtmlElement;
    if (test == 'text()') return node is HtmlText;
    return node is HtmlElement && node.tag == test.toLowerCase();
  }

  static List<HtmlNode> _siblings(HtmlNode node, {required bool after}) {
    final parent = node.parent;
    if (parent == null) return const [];
    final index = parent.children.indexOf(node);
    if (index < 0) return const [];
    return after
        ? parent.children.sublist(index + 1)
        : parent.children.sublist(0, index).reversed.toList();
  }

  /// Document-order elements after [node]'s subtree (following::).
  static List<HtmlNode> _following(HtmlNode node) {
    final root = node.root;
    final all = [root, ...root.descendants];
    final subtree = <HtmlNode>{
      node,
      if (node is HtmlElement) ...node.descendants,
    };
    var past = false;
    final out = <HtmlNode>[];
    for (final e in all) {
      if (identical(e, node)) {
        past = true;
        continue;
      }
      if (past && !subtree.contains(e)) out.add(e);
    }
    return out;
  }

  /// Document-order elements before [node], nearest first
  /// (preceding:: is a reverse axis), ancestors excluded.
  static List<HtmlNode> _preceding(HtmlNode node) {
    final root = node.root;
    final all = [root, ...root.descendants];
    final ancestors = _ancestors(node).toSet();
    final out = <HtmlNode>[];
    for (final e in all) {
      if (identical(e, node)) break;
      if (!ancestors.contains(e)) out.add(e);
    }
    return out.reversed.toList();
  }

  static List<HtmlNode> _ancestors(HtmlNode node) {
    final out = <HtmlNode>[];
    var p = node.parent;
    while (p != null) {
      out.add(p);
      p = p.parent;
    }
    return out;
  }

  // ----------------------------------------------------- predicates

  static int _firstBracket(String s) {
    String? quote;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (quote != null) {
        if (ch == quote) quote = null;
      } else if (ch == "'" || ch == '"') {
        quote = ch;
      } else if (ch == '[') {
        return i;
      }
    }
    return -1;
  }

  static List<String> _predicates(String s) {
    final out = <String>[];
    var i = 0;
    while (i < s.length) {
      if (s[i] != '[') {
        i++;
        continue;
      }
      var depth = 0;
      String? quote;
      var j = i;
      for (; j < s.length; j++) {
        final ch = s[j];
        if (quote != null) {
          if (ch == quote) quote = null;
        } else if (ch == "'" || ch == '"') {
          quote = ch;
        } else if (ch == '[') {
          depth++;
        } else if (ch == ']') {
          depth--;
          if (depth == 0) break;
        }
      }
      out.add(s.substring(i + 1, j).trim());
      i = j + 1;
    }
    return out;
  }

  static List<Object> _applyPredicate(String pred, List<Object> list) {
    // Positional predicates apply to the whole candidate group.
    final pos = int.tryParse(pred);
    if (pos != null) {
      return pos >= 1 && pos <= list.length ? [list[pos - 1]] : const [];
    }
    if (pred == 'last()') return list.isEmpty ? const [] : [list.last];
    final posEq = RegExp(r'^position\(\)\s*=\s*(\d+)$').firstMatch(pred);
    if (posEq != null) {
      final n = int.parse(posEq.group(1)!);
      return n >= 1 && n <= list.length ? [list[n - 1]] : const [];
    }
    return [
      for (final item in list)
        if (_predicateTrue(pred, item)) item,
    ];
  }

  static bool _predicateTrue(String pred, Object item) {
    // Top-level and/or (no parentheses grouping support beyond the
    // function calls handled below).
    final ors = _splitKeyword(pred, 'or');
    if (ors.length > 1) return ors.any((p) => _predicateTrue(p, item));
    final ands = _splitKeyword(pred, 'and');
    if (ands.length > 1) return ands.every((p) => _predicateTrue(p, item));

    if (item is! HtmlElement) return false;

    var m = RegExp(
      r'''^contains\(\s*(@[\w-]+|text\(\)|\.)\s*,\s*(['"])(.*?)\2\s*\)$''',
    ).firstMatch(pred);
    if (m != null) {
      return _operand(m.group(1)!, item).contains(m.group(3)!);
    }
    m = RegExp(
      r'''^starts-with\(\s*(@[\w-]+|text\(\)|\.)\s*,\s*(['"])(.*?)\2\s*\)$''',
    ).firstMatch(pred);
    if (m != null) {
      return _operand(m.group(1)!, item).startsWith(m.group(3)!);
    }
    m = RegExp(
      r'''^(?:normalize-space\(\s*(?:text\(\)|\.)?\s*\)|text\(\)|\.|@[\w-]+)\s*=\s*(['"])(.*?)\1$''',
    ).firstMatch(pred);
    if (m != null) {
      final lhs = pred.substring(0, pred.indexOf('=')).trim();
      final value = lhs.startsWith('normalize-space')
          ? _normalizeSpace(item.textContent)
          : _operand(lhs, item).trim();
      return value == m.group(2);
    }
    m = RegExp(r'^@([\w-]+)$').firstMatch(pred);
    if (m != null) return item.attr(m.group(1)!) != null;
    // Existence of a relative path, e.g. [span] or [a[@href]].
    if (RegExp(r'^[A-Za-z.*]').hasMatch(pred)) {
      return evaluate(pred, item, scoped: true).isNotEmpty;
    }
    return false;
  }

  static String _operand(String operand, HtmlElement item) {
    if (operand.startsWith('@')) return item.attr(operand.substring(1)) ?? '';
    if (operand == 'text()') return item.ownText;
    return item.textContent;
  }

  /// Split on a top-level keyword (`and`/`or`) outside quotes/brackets.
  static List<String> _splitKeyword(String s, String keyword) {
    final parts = <String>[];
    var depth = 0;
    String? quote;
    var start = 0;
    var i = 0;
    while (i < s.length) {
      final ch = s[i];
      if (quote != null) {
        if (ch == quote) quote = null;
        i++;
        continue;
      }
      if (ch == "'" || ch == '"') {
        quote = ch;
      } else if (ch == '[' || ch == '(') {
        depth++;
      } else if (ch == ']' || ch == ')') {
        depth--;
      } else if (depth == 0 && s.startsWith(' $keyword ', i)) {
        parts.add(s.substring(start, i).trim());
        i += keyword.length + 2;
        start = i;
        continue;
      }
      i++;
    }
    if (parts.isEmpty) return [s];
    parts.add(s.substring(start).trim());
    return parts;
  }

  /// Split on a top-level separator char outside quotes/brackets.
  static List<String> _splitTop(String s, String sep) {
    final parts = <String>[];
    var depth = 0;
    String? quote;
    var start = 0;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (quote != null) {
        if (ch == quote) quote = null;
        continue;
      }
      if (ch == "'" || ch == '"') {
        quote = ch;
      } else if (ch == '[' || ch == '(') {
        depth++;
      } else if (ch == ']' || ch == ')') {
        depth--;
      } else if (ch == sep && depth == 0) {
        parts.add(s.substring(start, i));
        start = i + 1;
      }
    }
    parts.add(s.substring(start));
    return parts;
  }
}
