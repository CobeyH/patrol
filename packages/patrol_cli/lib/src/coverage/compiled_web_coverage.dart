import 'dart:typed_data';

import 'package:coverage/coverage.dart' as coverage;
import 'package:source_maps/parser.dart';

/// The Dart lines and JavaScript offsets that stay fixed across test attempts.
class CompiledWebCoverage {
  CompiledWebCoverage._(this._sourceLength, this._lines, this._probes);

  static CompiledWebCoverage? prepare(
    String source,
    String sourceMap,
    Uri? Function(String) resolveSource,
  ) {
    final mapping = parse(sourceMap);
    if (mapping is! SingleMapping) {
      return null;
    }

    final lineStarts = <int>[0];
    for (var offset = 0; offset < source.length; offset++) {
      if (source.codeUnitAt(offset) == 10) {
        lineStarts.add(offset + 1);
      }
    }
    final sources = [
      for (final url in mapping.urls)
        if (url.startsWith('org-dartlang-sdk:')) null else resolveSource(url),
    ];
    final lineIds = <(String, int), int>{};
    final probes = <int>[];
    for (final line in mapping.lines) {
      final start = line.line < lineStarts.length
          ? lineStarts[line.line]
          : source.length;
      final end = line.line + 1 < lineStarts.length
          ? lineStarts[line.line + 1] - 1
          : source.length;
      for (final entry in line.entries) {
        final sourceUrlId = entry.sourceUrlId;
        if (sourceUrlId == null) {
          continue;
        }
        final uri = sources[sourceUrlId];
        if (uri == null) {
          continue;
        }
        final lineId = lineIds.putIfAbsent((
          uri.toString(),
          entry.sourceLine! + 1,
        ), () => lineIds.length);
        final offset = start + entry.column;
        if (offset < end) {
          probes.addAll([offset, lineId]);
        }
      }
    }
    return CompiledWebCoverage._(
      source.length,
      lineIds.keys.toList(),
      Uint32List.fromList(probes),
    );
  }

  final int _sourceLength;
  final List<(String, int)> _lines;
  final Uint32List _probes;

  int get estimatedBytes => _probes.lengthInBytes + 64 * _lines.length;

  Map<String, coverage.HitMap> hits(Map<String, dynamic> entry) {
    final ranges = [
      for (final function
          in (entry['functions'] as List).cast<Map<String, dynamic>>())
        for (final range
            in (function['ranges'] as List).cast<Map<String, dynamic>>())
          (
            range['startOffset'] as int,
            range['endOffset'] as int,
            range['count'] as int,
          ),
    ]..sort((a, b) => (b.$2 - b.$1).compareTo(a.$2 - a.$1));
    // Apply the most specific range last, matching package:coverage.
    final covered = Uint8List(_sourceLength);
    for (final (start, end, count) in ranges) {
      covered.fillRange(start, end, count > 0 ? 1 : 0);
    }

    final lineHits = Uint8List(_lines.length);
    for (var probe = 0; probe < _probes.length; probe += 2) {
      if (covered[_probes[probe]] != 0) {
        lineHits[_probes[probe + 1]] = 1;
      }
    }
    final hits = <String, coverage.HitMap>{};
    for (var i = 0; i < _lines.length; i++) {
      final (uri, line) = _lines[i];
      hits.putIfAbsent(uri, coverage.HitMap.new).lineHits[line] = lineHits[i];
    }
    return hits;
  }
}
