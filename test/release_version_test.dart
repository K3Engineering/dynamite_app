import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../tool/release_version.dart';

void main() {
  group('ReleaseVersion parsing', () {
    test('derives every store representation', () {
      final version = ReleaseVersion.tryParse('v2.1.0-b10');

      expect(version, isNotNull);
      expect(version!.major, 2);
      expect(version.minor, 1);
      expect(version.buildNumber, 10);
      expect(version.buildName, '2.1.0');
      expect(version.msixVersion, '2.1.10.0');
    });

    test('rejects non-canonical and non-release tags', () {
      const invalid = [
        '2.1.0-b10',
        'v2.1.0',
        'v2.1.1-b10',
        'v2.1-b10',
        'v2.1.0-b0',
        'v2.1.0-b-1',
        'v02.1.0-b10',
        'v2.01.0-b10',
        'v2.1.0-b01',
        'v2.1.0-b10-extra',
      ];

      for (final tag in invalid) {
        expect(ReleaseVersion.tryParse(tag), isNull, reason: tag);
      }
    });
  });

  group('ReleaseVersion selection', () {
    test('uses numeric rather than lexical build ordering', () {
      final selected = ReleaseVersion.select([
        'v2.0.0-b9',
        'v1.9.0-b10',
        'v2.1.0-b2',
      ]);

      expect(selected.tag, 'v1.9.0-b10');
    });

    test('ignores unrelated tags', () {
      final selected = ReleaseVersion.select([
        'nightly',
        'firmware-v9.4.0',
        'v3.2.0-b12',
      ]);

      expect(selected.tag, 'v3.2.0-b12');
    });

    test('fails without a valid tag', () {
      expect(
        () => ReleaseVersion.select(['nightly']),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('No valid'),
          ),
        ),
      );
    });

    test('fails when the largest build number is tied', () {
      expect(
        () => ReleaseVersion.select(['v2.1.0-b10', 'v3.0.0-b10']),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('Ambiguous'),
          ),
        ),
      );
    });
  });

  group('release_version Git integration', () {
    late Directory checkout;

    Future<String> git(List<String> arguments) async {
      final result = await Process.run(
        'git',
        arguments,
        workingDirectory: checkout.path,
      );
      if (result.exitCode != 0) {
        throw ProcessException(
          'git',
          arguments,
          result.stderr as String,
          result.exitCode,
        );
      }
      return (result.stdout as String).trim();
    }

    Future<void> commit(String contents) async {
      File('${checkout.path}${Platform.pathSeparator}version.txt')
          .writeAsStringSync(contents);
      await git(['add', 'version.txt']);
      await git(['commit', '-m', contents]);
    }

    Future<ProcessResult> runScript(List<String> arguments) {
      final script = [
        Directory.current.path,
        'tool',
        'release_version.dart',
      ].join(Platform.pathSeparator);
      return Process.run(
        'dart',
        ['run', script, ...arguments],
        workingDirectory: checkout.path,
        runInShell: Platform.isWindows,
      );
    }

    Future<ProcessResult> resolve([String? triggeringTag]) =>
        runScript([?triggeringTag]);

    setUp(() async {
      checkout = Directory.systemTemp.createTempSync('app_version_test');
      await git(['init', '--quiet']);
      await git(['config', 'user.name', 'Version Test']);
      await git(['config', 'user.email', 'version@example.invalid']);
    });

    tearDown(() => checkout.deleteSync(recursive: true));

    test('annotated and lightweight tags select one release on HEAD', () async {
      await commit('release');
      await git(['tag', 'v2.1.0-b9']);
      await git(['tag', '-a', 'v2.1.0-b10', '-m', 'build 10']);

      final lowerTrigger = await resolve('v2.1.0-b9');
      expect(lowerTrigger.exitCode, 0, reason: '${lowerTrigger.stderr}');
      expect(lowerTrigger.stdout, contains('tag=v2.1.0-b10'));
      expect(lowerTrigger.stdout, contains('build_name=2.1.0'));
      expect(lowerTrigger.stdout, contains('build_number=10'));
      expect(lowerTrigger.stdout, contains('publish=false'));

      final selectedTrigger = await resolve('v2.1.0-b10');
      expect(selectedTrigger.exitCode, 0, reason: '${selectedTrigger.stderr}');
      expect(selectedTrigger.stdout, contains('publish=true'));
    });

    test('does not inherit an ancestor release tag', () async {
      await commit('tagged');
      await git(['tag', 'v2.1.0-b10']);
      await commit('later development');

      final result = await resolve();
      expect(result.exitCode, isNonZero);
      expect(result.stderr, contains('No valid'));
    });

    test('rejects a dirty release checkout', () async {
      await commit('tagged');
      await git(['tag', 'v2.1.0-b10']);
      File('${checkout.path}${Platform.pathSeparator}dirty.txt')
          .writeAsStringSync('uncommitted');

      final result = await resolve('v2.1.0-b10');
      expect(result.exitCode, isNonZero);
      expect(result.stderr, contains('clean working tree'));
    });

    test('rejects an invalid triggering tag', () async {
      await commit('tagged');
      await git(['tag', 'v2.1.1-b10']);

      final result = await resolve('v2.1.1-b10');
      expect(result.exitCode, isNonZero);
      expect(result.stderr, contains('Invalid release tag'));
    });

    test('rejects a triggering tag which does not point at HEAD', () async {
      await commit('tagged');
      await git(['tag', 'v2.1.0-b10']);

      final result = await resolve('v2.1.0-b11');
      expect(result.exitCode, isNonZero);
      expect(result.stderr, contains('no longer points at HEAD'));
    });

    test('rejects extra command-line arguments before reading Git', () async {
      final result = await runScript(['v2.1.0-b10', 'extra']);

      expect(result.exitCode, isNonZero);
      expect(result.stderr, contains('Usage:'));
    });
  });
}
