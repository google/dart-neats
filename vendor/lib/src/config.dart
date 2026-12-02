// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:source_span/source_span.dart'
    show SourceSpan, SourceSpanFormatException;

import 'yaml_reader.dart';

/// Files copied from a package when `include` is not given in `vendor.yaml`.
const defaultInclude = [
  'pubspec.yaml',
  'README.md',
  'LICENSE',
  'CHANGELOG.md',
  'lib/**',
  'analysis_options.yaml',
];

/// Folder names that cannot be used for a vendored package.
const reservedNames = {'patch'};

final _namePattern = RegExp(r'^[a-z_][a-z0-9_]*$');
final _slugPattern = RegExp(r'^[a-z0-9_-]+$');

/// Whether [slug] can be the name of a patch.
bool isValidSlug(String slug) => _slugPattern.hasMatch(slug);

/// Whether [name] can be the name of a package or of a vendored folder.
bool isValidName(String name) => _namePattern.hasMatch(name);

/// Checks that [name], written at [span], can be the name of a vendored
/// folder.
///
/// Throws [FormatException] if it cannot.
void checkVendoredName(String name, SourceSpan span) {
  if (!isValidName(name) || reservedNames.contains(name)) {
    throw SourceSpanFormatException(
      '"$name" cannot be the name of a vendored package',
      span,
    );
  }
}

/// Reads the name of the package of an entry from [reader].
///
/// Throws [FormatException] if there is none, or if it is not a package name.
String readPackageName(YamlReader reader) {
  final package = reader.requiredString('package');
  if (!isValidName(package)) {
    throw SourceSpanFormatException(
      '"$package" is not a package name',
      reader.spanOf('package'),
    );
  }
  return package;
}

/// Reads the names of the patches of an entry from [reader].
///
/// Throws [FormatException] if one of them cannot be the name of a patch, or
/// is listed more than once.
List<String> readPatches(YamlReader reader) {
  final patches = reader.stringList('patches') ?? const <String>[];
  for (final slug in patches) {
    if (!isValidSlug(slug)) {
      throw SourceSpanFormatException(
        '"$slug" cannot be the name of a patch, use lowercase letters, '
        'digits, "-" and "_"',
        reader.spanOf('patches'),
      );
    }
  }
  if (patches.toSet().length != patches.length) {
    throw SourceSpanFormatException(
      'A patch is listed more than once',
      reader.spanOf('patches'),
    );
  }
  return patches;
}

/// What the vendored packages should be, as written in `vendor.yaml`.
final class VendorConfig {
  /// Rewrites for the root package, from package name to the name of the
  /// vendored folder that replaces it.
  final Map<String, String> importRewrites;

  /// Vendored packages by folder name in `lib/src/third_party/`.
  final Map<String, VendoredDependency> dependencies;

  VendorConfig({this.importRewrites = const {}, this.dependencies = const {}});

  /// Parses the contents of a `vendor.yaml` file.
  ///
  /// Throws [FormatException] if [yaml] is not a valid configuration.
  factory VendorConfig.fromYaml(String yaml, {Uri? sourceUrl}) {
    final reader = readYamlMap(yaml, sourceUrl: sourceUrl);
    final dependencies = <String, VendoredDependency>{};
    final entries = reader.map('vendored_dependencies');
    for (final name in entries?.keys ?? const <String>[]) {
      checkVendoredName(name, entries!.spanOf(name));
      dependencies[name] = VendoredDependency._read(entries.requiredMap(name));
    }
    final config = VendorConfig(
      importRewrites: reader.stringMap('import_rewrites'),
      dependencies: dependencies,
    );
    reader.done();

    _checkRewrites(config.importRewrites, dependencies, reader, null);
    for (final MapEntry(key: name, value: dependency) in dependencies.entries) {
      _checkRewrites(
        dependency.importRewrites,
        dependencies,
        entries!.requiredMap(name),
        dependency.package,
      );
    }
    return config;
  }

  Map<String, Object?> toJson() => {
    'import_rewrites': importRewrites,
    'vendored_dependencies': {
      for (final MapEntry(:key, :value) in dependencies.entries)
        key: value.toJson(),
    },
  };
}

/// Checks the `import_rewrites` of one scope.
///
/// Two packages rewritten to the same vendored folder could not be told apart
/// when the rewrite is reversed.
void _checkRewrites(
  Map<String, String> rewrites,
  Map<String, VendoredDependency> dependencies,
  YamlReader scope,
  String? ownPackage,
) {
  final span = scope.spanOf('import_rewrites');
  final targets = <String, String>{};
  for (final MapEntry(key: from, value: to) in rewrites.entries) {
    if (!isValidName(from)) {
      throw SourceSpanFormatException('"$from" is not a package name', span);
    }
    if (!dependencies.containsKey(to)) {
      throw SourceSpanFormatException(
        'Cannot rewrite package:$from to "$to", which is not in '
        'vendored_dependencies',
        span,
      );
    }
    if (from == ownPackage) {
      throw SourceSpanFormatException(
        'Imports of package:$from within itself are always rewritten',
        span,
      );
    }
    final other = targets[to];
    if (other != null) {
      throw SourceSpanFormatException(
        'Cannot rewrite both package:$other and package:$from to "$to"',
        span,
      );
    }
    targets[to] = from;
  }
}

/// A package to vendor, an entry of `vendored_dependencies` in `vendor.yaml`.
final class VendoredDependency {
  /// Name of the package.
  final String package;

  /// Where the package is fetched from.
  final Source source;

  /// Language version of the vendored libraries.
  final LanguageVersion languageVersion;

  /// Rewrites for the vendored package, from package name to the name of the
  /// vendored folder that replaces it.
  final Map<String, String> importRewrites;

  /// Glob patterns for the files to copy, relative to the package root.
  final List<String> include;

  /// Names of the patches for the vendored folder, in the order they apply.
  final List<String> patches;

  VendoredDependency({
    required this.package,
    required this.source,
    this.languageVersion = const InheritLanguageVersion(),
    this.importRewrites = const {},
    this.include = defaultInclude,
    this.patches = const [],
  });

  factory VendoredDependency._read(YamlReader reader) {
    final package = readPackageName(reader);
    final dependency = VendoredDependency(
      package: package,
      source: Source._read(reader),
      languageVersion: LanguageVersion._read(reader),
      importRewrites: reader.stringMap('import_rewrites'),
      include: reader.globList('include') ?? defaultInclude,
      patches: readPatches(reader),
    );
    reader.done();
    return dependency;
  }

  Map<String, Object?> toJson() => {
    'package': package,
    ...source.toJson(),
    if (languageVersion is! InheritLanguageVersion)
      'language_version': languageVersion.toJson(),
    'import_rewrites': importRewrites,
    'include': include,
    'patches': patches,
  };
}

/// Where a vendored package is fetched from.
sealed class Source {
  const Source();

  factory Source._read(YamlReader reader) {
    final version = reader.scalarText('version');
    final hosted = reader.string('hosted');
    final git = reader.map('git');
    if ((version == null) == (git == null)) {
      throw SourceSpanFormatException(
        'Exactly one of "version" and "git" must be given',
        reader.span,
      );
    }
    if (git != null) {
      if (hosted != null) {
        throw SourceSpanFormatException(
          '"hosted" cannot be combined with "git"',
          reader.spanOf('hosted'),
        );
      }
      final source = GitSource(
        git.requiredString('url'),
        ref: git.string('ref'),
        path: git.string('path') ?? '.',
      );
      git.done();
      return source;
    }
    try {
      return HostedSource(
        Version.parse(version!),
        hostedUrl: hosted == null ? null : parseHostedUrl(hosted),
      );
    } on FormatException catch (e) {
      throw SourceSpanFormatException(
        e.message,
        reader.spanOf(hosted == null ? 'version' : 'hosted'),
      );
    }
  }

  /// The keys describing this source in an entry of `vendor.yaml`.
  Map<String, Object?> toJson();
}

/// A version of a package in a package repository such as pub.dev.
final class HostedSource extends Source {
  final Version version;

  /// URL of the package repository, or `null` to use `PUB_HOSTED_URL`.
  final Uri? hostedUrl;

  const HostedSource(this.version, {this.hostedUrl});

  @override
  Map<String, Object?> toJson() => {
    'version': version.toString(),
    if (hostedUrl != null) 'hosted': hostedUrl.toString(),
  };
}

/// A package in a git repository.
final class GitSource extends Source {
  /// URL of the repository, anything that `git fetch` accepts.
  ///
  /// A relative path is relative to the root package.
  final String url;

  /// Branch, tag or commit to vendor, or `null` for the default branch.
  final String? ref;

  /// Folder of the package in the repository, with `/` as separator.
  final String path;

  const GitSource(this.url, {this.ref, this.path = '.'});

  @override
  Map<String, Object?> toJson() => {
    'git': {'url': url, 'ref': ?ref, 'path': path},
  };
}

/// Parses the URL of a package repository.
///
/// Throws [FormatException] if [url] is not an `http` or `https` URL.
Uri parseHostedUrl(String url) {
  final uri = Uri.parse(url);
  if (!uri.isScheme('http') && !uri.isScheme('https')) {
    throw FormatException('"$url" must be an http:// or https:// URL');
  }
  return uri;
}

/// The `language_version` of an entry in `vendor.yaml`.
///
/// This decides which `// @dart=` marker the vendored libraries and their
/// parts get.
sealed class LanguageVersion {
  const LanguageVersion();

  /// Parses `inherit`, `upstream` or a version of the form `X.Y`.
  ///
  /// Throws [FormatException] if [value] is neither.
  factory LanguageVersion.parse(String value) {
    if (value == 'inherit') {
      return const InheritLanguageVersion();
    }
    if (value == 'upstream') {
      return const UpstreamLanguageVersion();
    }
    final match = RegExp(r'^(\d+)\.(\d+)$').firstMatch(value);
    if (match == null) {
      throw FormatException(
        'language_version must be "inherit", "upstream" or of the form X.Y',
      );
    }
    return ExactLanguageVersion(int.parse(match[1]!), int.parse(match[2]!));
  }

  factory LanguageVersion._read(YamlReader reader) {
    final value = reader.scalarText('language_version');
    if (value == null) {
      return const InheritLanguageVersion();
    }
    try {
      return LanguageVersion.parse(value);
    } on FormatException catch (e) {
      throw SourceSpanFormatException(
        e.message,
        reader.spanOf('language_version'),
      );
    }
  }

  String toJson();
}

/// No marker is written: the code has the language version of the root
/// package.
final class InheritLanguageVersion extends LanguageVersion {
  const InheritLanguageVersion();

  @override
  String toJson() => 'inherit';
}

/// Every library and part gets a marker for the language version
/// [major].[minor].
final class ExactLanguageVersion extends LanguageVersion {
  final int major;
  final int minor;

  const ExactLanguageVersion(this.major, this.minor);

  @override
  String toJson() => '$major.$minor';
}

/// Every library and part gets a marker for the language version that the
/// vendored package has according to its own `pubspec.yaml`.
final class UpstreamLanguageVersion extends LanguageVersion {
  const UpstreamLanguageVersion();

  @override
  String toJson() => 'upstream';
}
