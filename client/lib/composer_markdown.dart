import 'package:flutter/material.dart';
import 'package:markdown/markdown.dart' as md;

/// Render common Markdown in the editable paragraph without rewriting source
/// offsets, the selection, native composing ranges, or undo history.
class ComposerMarkdownController extends TextEditingController {
  ComposerMarkdownController.fromValue(super.value) : super.fromValue();

  static final _lines = RegExp(r'^.*$', multiLine: true);
  static final _blocks = RegExp(
    r'^ {0,3}(#{1,6}[ \t]+|> ?|[-+*] +|\d{1,9}[.)] +)',
  );
  static final _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
  static final _inline = RegExp(
    r'`+[^`\n]+`+|!?\[[^\[\]\n]+\]\((?:<[^>\n]+>|[^\s()]+)(?: +["\x27][^\n]*?["\x27])?\)|'
    r'\*{1,3}(?=\S)[^*\n]+?(?<=\S)\*{1,3}|_{1,3}(?=\S)[^_\n]+?(?<=\S)_{1,3}|~~(?=\S)[^~\n]+?(?<=\S)~~',
  );
  final _markdown = md.Document(extensionSet: md.ExtensionSet.gitHubFlavored);
  String? _parsed;
  List<({int start, int end, int before, int after, List<String> tags})>
  _parts = [];

  void _parse() {
    if (_parsed == text) return;
    _parsed = text;
    _parts = [];
    String? fence;
    for (final line in _lines.allMatches(text)) {
      final source = line[0]!;
      final boundary = _fence.firstMatch(source);
      if (boundary != null &&
          (fence == null ||
              (boundary[1]!.startsWith(fence) &&
                  boundary[2]!.trim().isEmpty))) {
        fence = fence == null ? boundary[1] : null;
        _parts.add((
          start: line.start,
          end: line.end,
          before: source.length,
          after: 0,
          tags: const ['code'],
        ));
        continue;
      }
      if (fence != null || source.startsWith('    ')) {
        _parts.add((
          start: line.start,
          end: line.end,
          before: 0,
          after: 0,
          tags: const ['code'],
        ));
        continue;
      }
      final block = _blocks.firstMatch(source);
      if (block != null) {
        final prefix = block[1]!.trimLeft();
        final heading = prefix.startsWith('#');
        _parts.add((
          start: line.start,
          end: line.end,
          before: heading ? block.end : 0,
          after: 0,
          tags: [
            if (heading)
              'h${prefix.trimRight().length}'
            else if (prefix.startsWith('>'))
              'quote',
          ],
        ));
      }
      final body = source.substring(block?.end ?? 0);
      for (final match in _inline.allMatches(body)) {
        final token = match[0]!;
        final from = (block?.end ?? 0) + match.start;
        if (from > 0 && source[from - 1] == r'\') continue;
        if (token.startsWith('_') &&
            from > 0 &&
            RegExp(r'\w').hasMatch(source[from - 1])) {
          continue;
        }
        final nodes = _markdown.parseInline(token);
        if (nodes.length != 1 || nodes.single is! md.Element) continue;
        final node = nodes.single as md.Element;
        final link = node.tag == 'a' || node.tag == 'img';
        final delimiter = link
            ? (node.tag == 'img' ? 2 : 1)
            : token.startsWith('~~')
            ? 2
            : token.indexOf(RegExp('[^${RegExp.escape(token[0])}]'));
        if (delimiter < 1) continue;
        final tags = <String>[node.tag];
        if (node.children?.firstOrNull case final md.Element child) {
          tags.add(child.tag);
        }
        _parts.add((
          start: line.start + from,
          end: line.start + from + token.length,
          before: delimiter,
          after: link ? token.length - token.indexOf('](') : delimiter,
          tags: tags,
        ));
      }
    }
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (withComposing &&
        value.isComposingRangeValid &&
        !value.composing.isCollapsed) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    _parse();
    final colors = Theme.of(context).colorScheme;
    final styles = <(int, int, TextStyle)>[];
    for (final part in _parts) {
      if (part.start == part.end) continue;
      final active =
          selection.isValid &&
          selection.end >= part.start &&
          selection.start <= part.end;
      var span = const TextStyle();
      for (final tag in part.tags) {
        span = span.merge(switch (tag) {
          'h1' => const TextStyle(fontSize: 23, fontWeight: FontWeight.bold),
          'h2' => const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          'h3' ||
          'h4' ||
          'h5' ||
          'h6' => const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
          'strong' => const TextStyle(fontWeight: FontWeight.bold),
          'em' || 'quote' => const TextStyle(fontStyle: FontStyle.italic),
          'del' => const TextStyle(decoration: TextDecoration.lineThrough),
          'a' || 'img' => TextStyle(
            color: colors.primary,
            decoration: TextDecoration.underline,
          ),
          'code' => TextStyle(
            fontFamily: 'monospace',
            backgroundColor: colors.surfaceContainerHighest,
          ),
          _ => const TextStyle(),
        });
      }
      final marker = active
          ? TextStyle(
              color: colors.onSurfaceVariant,
              fontWeight: FontWeight.normal,
              fontSize: style?.fontSize,
            )
          : const TextStyle(
              fontSize: 0.01,
              letterSpacing: 0,
              color: Colors.transparent,
            );
      styles.add((part.start, part.end, span));
      if (part.before != 0) {
        styles.add((part.start, part.start + part.before, marker));
      }
      if (part.after != 0) {
        styles.add((part.end - part.after, part.end, marker));
      }
    }
    if (styles.isEmpty) return TextSpan(style: style, text: text);
    final starts = <int, List<int>>{}, ends = <int, List<int>>{};
    for (final (index, (start, end, _)) in styles.indexed) {
      (starts[start] ??= []).add(index);
      (ends[end] ??= []).add(index);
    }
    final bounds = {0, text.length, ...starts.keys, ...ends.keys}.toList()
      ..sort();
    final active = <int>{};
    return TextSpan(
      style: style,
      children: [
        for (var i = 0; i + 1 < bounds.length; i++)
          (() {
            final offset = bounds[i];
            active.removeAll(ends[offset] ?? const []);
            active.addAll(starts[offset] ?? const []);
            return TextSpan(
              text: text.substring(offset, bounds[i + 1]),
              style: active.fold<TextStyle>(
                const TextStyle(),
                (current, index) => current.merge(styles[index].$3),
              ),
            );
          })(),
      ],
    );
  }
}
