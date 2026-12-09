import 'dart:convert';

import 'package:coverage/coverage.dart' as coverage;
import 'package:patrol_cli/src/coverage/compiled_web_coverage.dart';
import 'package:test/test.dart';

void main() {
  test(
    'reuses a compiled mapping with the same line hits as package:coverage',
    () async {
      const source = 'a😀b\ncccc\ndddd';
      final map = jsonEncode({
        'version': 3,
        'sources': ['main.dart'],
        'names': <String>[],
        'mappings': 'AAAA,GAAG;AACH;AACA;AACA',
      });
      final uri = Uri.parse('package:app/main.dart');
      final compiled = CompiledWebCoverage.prepare(source, map, (_) => uri)!;
      for (final outerCount in [0, 1]) {
        final entry = <String, dynamic>{
          'scriptId': '1',
          'functions': [
            {
              'ranges': [
                {
                  'startOffset': 0,
                  'endOffset': source.length,
                  'count': outerCount,
                },
                {'startOffset': 2, 'endOffset': 8, 'count': 1 - outerCount},
              ],
            },
          ],
        };
        final parsed = await coverage.parseChromeCoverage(
          [entry],
          (_) async => source,
          (_) async => map,
          (_, _) async => uri,
        );
        final expected = await coverage.HitMap.parseJson(
          (parsed['coverage'] as List).cast<Map<String, dynamic>>(),
        );
        expect(
          compiled.hits(entry)[uri.toString()]!.lineHits,
          expected[uri.toString()]!.lineHits,
        );
      }
    },
  );
}
