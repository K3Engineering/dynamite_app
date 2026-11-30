import 'dart:io';

/// A parsed `vX.Y.0-bN` app release tag.
class const ReleaseVersion({
  required final String tag,
  required final int major,
  required final int minor,
  required final int buildNumber,
}) {
  static final RegExp _pattern = RegExp(
    r'^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.0-b([1-9][0-9]*)$',
  );

  String get buildName => '$major.$minor.0';
  String get msixVersion => '$major.$minor.$buildNumber.0';

  static ReleaseVersion? tryParse(String tag) {
    final match = _pattern.firstMatch(tag);
    if (match == null) return null;

    final major = int.tryParse(match.group(1)!);
    final minor = int.tryParse(match.group(2)!);
    final buildNumber = int.tryParse(match.group(3)!);
    if (major == null || minor == null || buildNumber == null) return null;

    return ReleaseVersion(
      tag: tag,
      major: major,
      minor: minor,
      buildNumber: buildNumber,
    );
  }

  /// Selects the largest build on the current commit, ignoring unrelated tags.
  static ReleaseVersion select(Iterable<String> tags) {
    final candidates = tags.map(tryParse).nonNulls.toList();
    if (candidates.isEmpty) {
      throw const FormatException(
        'No valid vX.Y.0-bN release tag points at HEAD.',
      );
    }

    var selected = candidates.first;
    for (final candidate in candidates.skip(1)) {
      if (candidate.buildNumber > selected.buildNumber) selected = candidate;
    }

    final ties = candidates.where(
      (candidate) => candidate.buildNumber == selected.buildNumber,
    );
    if (ties.length != 1) {
      throw FormatException(
        'Ambiguous release tags with build ${selected.buildNumber}: '
        '${ties.map((candidate) => candidate.tag).join(', ')}.',
      );
    }
    return selected;
  }
}

Future<String> _git(List<String> arguments) async {
  final result = await Process.run('git', arguments);
  if (result.exitCode != 0) {
    throw ProcessException(
      'git',
      arguments,
      (result.stderr as String).trim(),
      result.exitCode,
    );
  }
  return (result.stdout as String).trim();
}

/// Prints GitHub Actions outputs for a tagged release.
///
/// The optional argument is the tag which triggered the workflow. `publish` is
/// true only for that workflow which selected the highest-build tag on HEAD.
Future<void> main(List<String> args) async {
  try {
    if (args.length > 1) {
      throw const FormatException(
        'Usage: dart run tool/release_version.dart [triggering-tag]',
      );
    }
    final triggeringTag = args.isEmpty ? null : args.single;
    if (triggeringTag != null &&
        ReleaseVersion.tryParse(triggeringTag) == null) {
      throw FormatException('Invalid release tag: $triggeringTag.');
    }

    if (await _git(['status', '--porcelain']) case final String status
        when status.isNotEmpty) {
      throw const FormatException(
        'Release builds require a clean working tree.',
      );
    }

    final tagOutput = await _git(['tag', '--points-at', 'HEAD']);
    final tags = tagOutput.split('\n').where((tag) => tag.isNotEmpty).toList();
    if (triggeringTag != null && !tags.contains(triggeringTag)) {
      throw FormatException(
        'Triggering tag $triggeringTag no longer points at HEAD.',
      );
    }

    final selected = ReleaseVersion.select(tags);
    stdout
      ..writeln('tag=${selected.tag}')
      ..writeln('build_name=${selected.buildName}')
      ..writeln('build_number=${selected.buildNumber}')
      ..writeln('msix_version=${selected.msixVersion}')
      ..writeln(
        'publish=${triggeringTag != null && triggeringTag == selected.tag}',
      );
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 1;
  } on ProcessException catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  }
}
