import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:coverage/coverage.dart' as coverage;
import 'package:file/file.dart';
import 'package:glob/glob.dart';
import 'package:patrol_cli/src/base/logger.dart';
import 'package:patrol_cli/src/coverage/coverage_common.dart';
import 'package:uuid/uuid.dart';

import 'compiled_web_coverage.dart';

/// Generates a Dart coverage report for web test runs.
///
/// The browser has no Dart VM, so the Playwright runner records Chrome's JS
/// coverage per test into [dataDirectory] instead. This tool maps it back to
/// Dart via source maps and writes the same report as the mobile flow.
class WebCoverageTool {
  WebCoverageTool({
    required FileSystem fs,
    required Directory rootDirectory,
    required Logger logger,
  }) : _fs = fs,
       _rootDirectory = rootDirectory,
       _logger = logger;

  final FileSystem _fs;
  final Directory _rootDirectory;
  final Logger _logger;

  Directory get dataDirectory => _rootDirectory
      .childDirectory('.dart_tool')
      .childDirectory('patrol')
      .childDirectory('web_coverage');

  Future<Directory> prepareDataDirectory() async {
    final dir = dataDirectory;
    if (dir.existsSync()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);
    return dir;
  }

  Future<WebCoverageStream> startStream({
    required String flutterPackageName,
    required Set<RegExp> packagesRegExps,
    required Set<Glob> ignoreGlobs,
    required bool includeWorkspacePackages,
  }) async {
    final packages = await getCoveragePackages(
      rootDirectory: _rootDirectory,
      packagesRegExps: packagesRegExps,
      includeWorkspacePackages: includeWorkspacePackages,
      logger: _logger,
    );
    final server = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
    return WebCoverageStream._(
      server: server,
      rootDirectory: _rootDirectory,
      fs: _fs,
      logger: _logger,
      appPackageName: flutterPackageName,
      packages: packages,
      ignoreGlobs: ignoreGlobs,
    );
  }

  Future<void> run({
    required String flutterPackageName,
    required Set<RegExp> packagesRegExps,
    required Set<Glob> ignoreGlobs,
    bool includeWorkspacePackages = false,
  }) async {
    final dir = dataDirectory;
    final files = dir.existsSync()
        ? dir
              .listSync()
              .whereType<File>()
              .where((file) => file.path.endsWith('.json'))
              .toList()
        : <File>[];

    if (files.isEmpty) {
      _logger.warn(
        'No web coverage data was collected, skipping coverage report. '
        'Make sure the tests are running on Chromium.',
      );
      return;
    }

    final packages = await getCoveragePackages(
      rootDirectory: _rootDirectory,
      packagesRegExps: packagesRegExps,
      includeWorkspacePackages: includeWorkspacePackages,
      logger: _logger,
    );

    // Read and merge one capture at a time. Raw V8 coverage can be large even
    // after the source assets have been moved out of the per-test file.
    final excludedMaps = <(String, String?)>{};
    final hitMap = <String, coverage.HitMap>{};
    var converted = 0;
    for (final file in files) {
      try {
        final testHitMap = await _parseTestCoverage(
          file,
          flutterPackageName,
          packages,
          excludedMaps,
        );
        if (testHitMap != null) {
          hitMap.merge(testHitMap);
          converted++;
        }
      } on Object catch (err) {
        _logger.warn('Skipping unreadable coverage file ${file.path}: $err');
      }
    }
    _logger.info('Converted $converted / ${files.length} web coverages');

    if (hitMap.isEmpty) {
      _logger.warn(
        'Web coverage data did not map back to any Dart sources, '
        'skipping coverage report.',
      );
      return;
    }

    await formatAndSaveLcovReport(
      fs: _fs,
      hitMap: hitMap,
      packagePath: _rootDirectory.path,
      ignoreGlobs: ignoreGlobs,
      logger: _logger,
    );
  }

  Future<Map<String, coverage.HitMap>?> _parseTestCoverage(
    File file,
    String flutterPackageName,
    Set<String> packages,
    Set<(String, String?)> excludedMaps,
  ) async {
    final entries = await _readCoverageEntries(file);
    if (entries == null) {
      return null;
    }
    final byId = {for (final e in entries) e['scriptId'] as String: e};

    Uri? resolveSource(String sourceUrl, String? scriptUrl) {
      final uri = resolveDartSourceUri(
        sourceUrl: sourceUrl,
        scriptUrl: scriptUrl,
        appPackageName: flutterPackageName,
      );
      if (packages.isEmpty || packages.contains(_packageNameOf(uri))) {
        return uri;
      }
      return null;
    }

    final parsed = await coverage.parseChromeCoverage(
      entries,
      (id) => _readAsset(byId[id]!, 'source', 'js'),
      (id) async {
        final entry = byId[id]!;
        final scriptUrl = entry['url'] as String?;
        final mapHash = entry['sourceMapHash'];
        // Relative source paths can resolve differently for the same map.
        final key = mapHash is String ? (mapHash, scriptUrl) : null;
        if (key != null && excludedMaps.contains(key)) {
          return null;
        }
        final sourceMap = await _readAsset(entry, 'sourceMap', 'map');
        if (sourceMap != null &&
            packages.isNotEmpty &&
            !_hasSelectedSource(
              sourceMap,
              (url) => resolveSource(url, scriptUrl),
            )) {
          if (key != null) {
            excludedMaps.add(key);
          }
          return null;
        }
        return sourceMap;
      },
      (sourceUrl, id) async =>
          resolveSource(sourceUrl, byId[id]?['url'] as String?),
    );

    return coverage.HitMap.parseJson(
      (parsed['coverage'] as List).cast<Map<String, dynamic>>(),
    );
  }

  /// The files come from a separate process, so a malformed one is skipped
  /// rather than fatal.
  Future<List<Map<String, dynamic>>?> _readCoverageEntries(File file) async {
    final Object? json;
    try {
      json = jsonDecode(await file.readAsString());
    } on FormatException catch (err) {
      _logger.warn('Skipping malformed coverage file ${file.path}: $err');
      return null;
    }
    if (json is! Map<String, dynamic> || json['entries'] is! List) {
      _logger.warn('Skipping malformed coverage file ${file.path}');
      return null;
    }
    return (json['entries'] as List)
        .whereType<Map<String, dynamic>>()
        .where((e) => e['scriptId'] is String)
        .toList();
  }

  Future<String?> _readAsset(
    Map<String, dynamic> entry,
    String field,
    String extension,
  ) async {
    // Older Patrol packages still include assets in each capture.
    final content = entry[field];
    if (content is String) {
      return content;
    }
    final hash = entry['${field}Hash'];
    if (hash is! String || !_assetHash.hasMatch(hash)) {
      return null;
    }
    return dataDirectory
        .childDirectory('assets')
        .childFile('$hash.$extension')
        .readAsString();
  }
}

/// A run-scoped coverage receiver. Reading one HTTP request at a time lets
/// socket backpressure keep concurrent browser workers from filling the heap.
class WebCoverageStream {
  WebCoverageStream._({
    required io.HttpServer server,
    required Directory rootDirectory,
    required FileSystem fs,
    required Logger logger,
    required String appPackageName,
    required Set<String> packages,
    required Set<Glob> ignoreGlobs,
  }) : _server = server,
       _rootDirectory = rootDirectory,
       _fs = fs,
       _logger = logger,
       _appPackageName = appPackageName,
       _packages = packages,
       _ignoreGlobs = ignoreGlobs {
    unawaited(_serve());
  }

  final io.HttpServer _server;
  final Directory _rootDirectory;
  final FileSystem _fs;
  final Logger _logger;
  final String _appPackageName;
  final Set<String> _packages;
  final Set<Glob> _ignoreGlobs;
  final _route = '/${const Uuid().v4()}';
  final _hitMap = <String, coverage.HitMap>{};
  final _pending = <String, Map<String, coverage.HitMap>>{};
  final _completed = <String>{};
  final _assets = <String, (String, String, CompiledWebCoverage?)>{};
  final _excluded = <String>{};
  final _compileMaps =
      io.Platform.environment['PATROL_WEB_COVERAGE_COMPILED_MAPS'] == 'true';
  final _timings = io.Platform.environment['PATROL_WEB_COVERAGE_TIMINGS'];
  static const _cacheLimit = 128 * 1024 * 1024;
  var _cacheBytes = 0;

  Uri get endpoint => Uri(
    scheme: 'http',
    host: _server.address.address,
    port: _server.port,
    path: _route,
  );

  Future<void> close() => _server.close(force: true);

  Future<int> writeReport() async {
    _pending.values.forEach(_hitMap.merge);
    final count = _completed.length + _pending.length;
    _logger.info('Streamed web coverage from $count tests');
    if (_hitMap.isEmpty) {
      _logger.warn('Streamed coverage did not map to any Dart sources');
      return 0;
    }
    await formatAndSaveLcovReport(
      fs: _fs,
      hitMap: _hitMap,
      packagePath: _rootDirectory.path,
      ignoreGlobs: _ignoreGlobs,
      logger: _logger,
    );
    return count;
  }

  Future<void> _serve() async {
    await for (final request in _server) {
      final response = request.response;
      final testId = request.headers.value('x-patrol-test-id');
      if (request.method != 'POST' ||
          request.uri.path != _route ||
          testId == null) {
        response.statusCode = io.HttpStatus.notFound;
        await response.close();
        continue;
      }
      try {
        final conversionTime = Stopwatch();
        final testHits = <String, coverage.HitMap>{};
        final cached = <String>{};
        final excluded = <String>{};
        await for (final line
            in utf8.decoder.bind(request).transform(const LineSplitter())) {
          final entry = jsonDecode(line) as Map<String, dynamic>;
          if (_timings != null) {
            conversionTime.start();
          }
          await _convertScript(entry, testHits, cached, excluded);
          conversionTime.stop();
        }
        if (request.headers.value('x-patrol-final-attempt') == 'true') {
          if (_completed.add(testId)) {
            _pending.remove(testId);
            _hitMap.merge(testHits);
          }
        } else if (!_completed.contains(testId)) {
          _pending[testId] = testHits;
        }
        if (_timings case final path?) {
          io.File(path).writeAsStringSync(
            '${jsonEncode({'phase': 'convert', 'ms': conversionTime.elapsedMicroseconds / 1000})}\n',
            mode: io.FileMode.append,
          );
        }
        response.headers.contentType = io.ContentType.json;
        response.write(
          jsonEncode({
            'cached': cached.toList(),
            'excluded': excluded.toList(),
          }),
        );
        await response.close();
      } on Object catch (error) {
        _logger.warn('Web coverage stream failed for $testId: $error');
        response.statusCode = io.HttpStatus.badRequest;
        await response.close();
      }
    }
  }

  Future<void> _convertScript(
    Map<String, dynamic> entry,
    Map<String, coverage.HitMap> testHits,
    Set<String> cached,
    Set<String> excluded,
  ) async {
    final key = entry['key'] as String;
    final scriptUrl = entry['url'] as String;
    if (_excluded.contains(key)) {
      excluded.add(key);
      return;
    }

    Uri? resolveSource(String sourceUrl) {
      final uri = resolveDartSourceUri(
        sourceUrl: sourceUrl,
        scriptUrl: scriptUrl,
        appPackageName: _appPackageName,
      );
      return _packages.isEmpty || _packages.contains(_packageNameOf(uri))
          ? uri
          : null;
    }

    final asset = _assets[key];
    final sourceMap = asset?.$2 ?? entry['sourceMap'] as String;
    if (asset == null &&
        _packages.isNotEmpty &&
        !_hasSelectedSource(sourceMap, resolveSource)) {
      _excluded.add(key);
      excluded.add(key);
      return;
    }
    final source = asset?.$1 ?? entry['source'] as String;
    CompiledWebCoverage? compiled = asset?.$3;
    if (asset != null) {
      cached.add(key);
    } else {
      if (_compileMaps) {
        try {
          compiled = CompiledWebCoverage.prepare(
            source,
            sourceMap,
            resolveSource,
          );
        } on FormatException {
          // Use the existing converter's handling of invalid source maps.
        }
      }
      final bytes =
          (source.length + sourceMap.length) * 2 +
          (compiled?.estimatedBytes ?? 0);
      if (_cacheBytes + bytes <= _cacheLimit) {
        _assets[key] = (source, sourceMap, compiled);
        _cacheBytes += bytes;
        cached.add(key);
      }
    }

    final Map<String, coverage.HitMap> scriptHits;
    if (compiled != null) {
      scriptHits = compiled.hits(entry);
    } else {
      final parsed = await coverage.parseChromeCoverage(
        [entry],
        (_) async => source,
        (_) async => sourceMap,
        (url, _) async => resolveSource(url),
      );
      scriptHits = await coverage.HitMap.parseJson(
        (parsed['coverage'] as List).cast<Map<String, dynamic>>(),
      );
    }
    // Match the existing converter's union of covered lines within one test,
    // even if several scripts map back to the same Dart line.
    for (final sourceHits in scriptHits.entries) {
      final lines = testHits
          .putIfAbsent(sourceHits.key, coverage.HitMap.new)
          .lineHits;
      for (final hit in sourceHits.value.lineHits.entries) {
        if (hit.value > (lines[hit.key] ?? -1)) {
          lines[hit.key] = hit.value;
        }
      }
    }
  }
}

final _assetHash = RegExp(r'^[a-f0-9]{64}$');

// Inspect the source list before package:coverage loads the script and maps
// its execution ranges. Let the parser handle unrecognized or malformed maps.
bool _hasSelectedSource(String sourceMap, Uri? Function(String) resolve) {
  try {
    final decoded = jsonDecode(sourceMap);
    if (decoded is Map<String, dynamic> && !decoded.containsKey('sections')) {
      final sources = decoded['sources'];
      if (sources is List<Object?>) {
        return sources.any(
          (source) => source is! String || resolve(source) != null,
        );
      }
    }
  } on FormatException {
    return true;
  }
  return true;
}

String? _packageNameOf(Uri? uri) {
  if (uri == null || uri.scheme != 'package' || uri.pathSegments.isEmpty) {
    return null;
  }
  return uri.pathSegments.first;
}

/// Maps a source map `sources` entry to a Dart URI the `package:coverage`
/// Resolver understands. Unattributable sources return null and are excluded
/// from the report; SDK sources are already filtered by `parseChromeCoverage`.
///
/// Relative sources are resolved against the script's URL, where the dev server
/// exposes dependencies under `/packages/<name>/`.
Uri? resolveDartSourceUri({
  required String sourceUrl,
  required String? scriptUrl,
  required String appPackageName,
}) {
  final uri = Uri.tryParse(sourceUrl);
  if (uri != null && uri.hasScheme) {
    return switch (uri.scheme) {
      'package' || 'file' => uri,
      'org-dartlang-app' => _packageUriFromPath(
        uri.pathSegments,
        appPackageName,
      ),
      _ => null,
    };
  }

  if (scriptUrl == null) {
    return null;
  }
  final script = Uri.tryParse(scriptUrl);
  if (script == null) {
    return null;
  }
  final Uri resolved;
  try {
    resolved = script.resolve(sourceUrl);
  } on FormatException {
    return null;
  }
  return _packageUriFromPath(resolved.pathSegments, appPackageName);
}

/// Attributes a server/app-root path to a package: `packages/<name>/<path>`
/// is a dependency, while a top-level `lib/` belongs to the app package.
///
/// Both prefixes are only recognized at the root, so an app source living under
/// e.g. `lib/packages/widgets/button.dart` stays with the app package instead
/// of being attributed to a `widgets` dependency.
Uri? _packageUriFromPath(List<String> pathSegments, String appPackageName) {
  final segments = pathSegments.where((s) => s.isNotEmpty).toList();

  return switch (segments) {
    ['packages', final package, final first, ...final rest] => Uri(
      scheme: 'package',
      pathSegments: [package, first, ...rest],
    ),
    ['lib', final first, ...final rest] => Uri(
      scheme: 'package',
      pathSegments: [appPackageName, first, ...rest],
    ),
    _ => null,
  };
}
