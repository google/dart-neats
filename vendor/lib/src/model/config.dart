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

import 'package:checked_yaml/checked_yaml.dart' show checkedYamlDecode;
import 'package:glob/glob.dart' show Glob;
import 'package:json_annotation/json_annotation.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart' show Version;

part 'config.g.dart';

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
final _digits = RegExp(r'^[0-9]+$');

/// Whether [slug] can be the name of a patch.
bool isValidSlug(String slug) => _slugPattern.hasMatch(slug);

/// Whether [name] can be the name of a package or of a vendored folder.
bool isValidName(String name) => _namePattern.hasMatch(name);

/// Whether [url] can be the URL of a package repository.
bool isHostedUrl(Uri url) => url.isScheme('http') || url.isScheme('https');

/// Checks the names of the folders in `vendored_dependencies`.
///
/// Throws if one of [names] cannot be the name of a vendored folder.
void checkVendoredNames(Iterable<String> names) {
  for (final name in names) {
    if (!isValidName(name) || reservedNames.contains(name)) {
      throw ArgumentError.value(
        name,
        'dependencies',
        '"$name" cannot be the name of a vendored package',
      );
    }
  }
}

/// Checks the keys that an entry has in both `vendor.yaml` and `vendor.lock`.
///
/// Throws if:
///  * [package] is not a package name,
///  * not exactly one of [hosted] and [git] is given,
///  * one of [include] is not a glob pattern,
///  * one of [patches] cannot be the name of a patch, or is listed more than
///    once.
void checkEntry({
  required String package,
  required Object? hosted,
  required Object? git,
  required List<String> include,
  required List<String> patches,
}) {
  if (!isValidName(package)) {
    throw ArgumentError.value(
      package,
      'package',
      '"$package" is not a package name',
    );
  }
  if ((hosted == null) == (git == null)) {
    throw ArgumentError('Exactly one of "hosted" and "git" must be given');
  }
  for (final pattern in include) {
    try {
      Glob(pattern, context: p.posix);
    } on FormatException catch (e) {
      throw ArgumentError.value(
        pattern,
        'include',
        '"$pattern" is not a glob pattern: ${e.message}',
      );
    }
  }
  for (final slug in patches) {
    if (!isValidSlug(slug)) {
      throw ArgumentError.value(
        slug,
        'patches',
        '"$slug" cannot be the name of a patch, use lowercase letters, '
            'digits, "-" and "_"',
      );
    }
  }
  if (patches.toSet().length != patches.length) {
    throw ArgumentError.value(
      patches,
      'patches',
      'A patch is listed more than once',
    );
  }
}

/// What the vendored packages should be, as written in `vendor.yaml`.
@JsonSerializable(disallowUnrecognizedKeys: true)
final class VendorConfig {
  /// Rewrites for the root package, from package name to the name of the
  /// vendored folder that replaces it.
  final Map<String, String> importRewrites;

  /// Vendored packages by folder name in `lib/src/third_party/`.
  @JsonKey(name: 'vendored_dependencies')
  final Map<String, VendoredDependency> dependencies;

  /// Creates a configuration.
  ///
  /// Throws if:
  ///  * a name in [dependencies] cannot be the name of a vendored folder,
  ///  * [importRewrites] breaks the rules for the rewrites of one scope, see
  ///    [VendoredDependency.new],
  ///  * a package is rewritten to a folder that is not in [dependencies].
  VendorConfig({this.importRewrites = const {}, this.dependencies = const {}}) {
    checkVendoredNames(dependencies.keys);
    _checkRewrites(importRewrites, null);
    for (final MapEntry(key: from, value: to) in importRewrites.entries) {
      if (!dependencies.containsKey(to)) {
        throw ArgumentError.value(
          to,
          'importRewrites',
          'Cannot rewrite package:$from to "$to", which is not in '
              'vendored_dependencies',
        );
      }
    }
    for (final MapEntry(key: name, value: dependency) in dependencies.entries) {
      for (final MapEntry(key: from, value: to)
          in dependency.importRewrites.entries) {
        if (!dependencies.containsKey(to)) {
          throw ArgumentError.value(
            to,
            'dependencies',
            'Cannot rewrite package:$from to "$to" in $name, which is not in '
                'vendored_dependencies',
          );
        }
      }
    }
  }

  factory VendorConfig.fromJson(Map json) => _$VendorConfigFromJson(json);

  /// Parses the contents of a `vendor.yaml` file.
  ///
  /// An empty file is an empty configuration.
  ///
  /// Throws `ParsedYamlException` if [yaml] is not a valid configuration.
  factory VendorConfig.fromYaml(String yaml, {Uri? sourceUrl}) =>
      checkedYamlDecode(
        yaml,
        (json) => json == null ? VendorConfig() : VendorConfig.fromJson(json),
        sourceUrl: sourceUrl,
        allowNull: true,
      );

  Map<String, Object?> toJson() => _$VendorConfigToJson(this);
}

/// Checks the `import_rewrites` of one scope, see [VendoredDependency.new].
void _checkRewrites(Map<String, String> rewrites, String? ownPackage) {
  final targets = <String, String>{};
  for (final MapEntry(key: from, value: to) in rewrites.entries) {
    final String? message;
    if (!isValidName(from)) {
      message = '"$from" is not a package name';
    } else if (from == ownPackage) {
      message = 'Imports of package:$from within itself are always rewritten';
    } else if (targets[to] case final other?) {
      message = 'Cannot rewrite both package:$other and package:$from to "$to"';
    } else {
      message = null;
    }
    if (message != null) {
      throw ArgumentError.value(from, 'importRewrites', message);
    }
    targets[to] = from;
  }
}

/// A package to vendor, an entry of `vendored_dependencies` in `vendor.yaml`.
@JsonSerializable(disallowUnrecognizedKeys: true)
final class VendoredDependency {
  /// Name of the package.
  final String package;

  /// The package repository that the package is fetched from, `null` when it
  /// comes from [git].
  final HostedSource? hosted;

  /// The git repository that the package is fetched from, `null` when it comes
  /// from [hosted].
  final GitSource? git;

  /// Language version of the vendored libraries.
  @JsonKey(toJson: languageVersionToJson)
  final LanguageVersion languageVersion;

  /// Rewrites for the vendored package, from package name to the name of the
  /// vendored folder that replaces it.
  final Map<String, String> importRewrites;

  /// Glob patterns for the files to copy, relative to the package root.
  final List<String> include;

  /// Names of the patches for the vendored folder, in the order they apply.
  final List<String> patches;

  /// Creates an entry.
  ///
  /// Throws if:
  ///  * [package] is not a package name,
  ///  * not exactly one of [hosted] and [git] is given,
  ///  * a key of [importRewrites] is not a package name, or is [package],
  ///    whose imports within itself are always rewritten,
  ///  * [importRewrites] has two packages for one folder, which could not be
  ///    told apart when the rewrite is reversed,
  ///  * one of [include] is not a glob pattern,
  ///  * one of [patches] cannot be the name of a patch, or is listed more than
  ///    once.
  VendoredDependency({
    required this.package,
    this.hosted,
    this.git,
    this.languageVersion = LanguageVersion.inherit,
    this.importRewrites = const {},
    this.include = defaultInclude,
    this.patches = const [],
  }) {
    checkEntry(
      package: package,
      hosted: hosted,
      git: git,
      include: include,
      patches: patches,
    );
    _checkRewrites(importRewrites, package);
  }

  factory VendoredDependency.fromJson(Map json) =>
      _$VendoredDependencyFromJson(json);

  /// Where the package is fetched from.
  Source get source => hosted ?? git!;

  Map<String, Object?> toJson() => _$VendoredDependencyToJson(this);
}

/// Where a vendored package is fetched from.
sealed class Source {
  const Source();

  /// The keys of this source in an entry of `vendor.yaml`.
  Map<String, Object?> toJson();
}

/// A version of a package in a package repository such as pub.dev.
@JsonSerializable(disallowUnrecognizedKeys: true)
@VersionConverter()
final class HostedSource extends Source {
  final Version version;

  /// URL of the package repository, or `null` to use `PUB_HOSTED_URL`.
  final Uri? url;

  /// Creates a source.
  ///
  /// Throws if [url] is not an `http` or `https` URL.
  HostedSource(this.version, {this.url}) {
    if (url != null && !isHostedUrl(url!)) {
      throw ArgumentError.value(
        url,
        'url',
        '"$url" must be an http:// or https:// URL',
      );
    }
  }

  factory HostedSource.fromJson(Map json) => _$HostedSourceFromJson(json);

  @override
  Map<String, Object?> toJson() => _$HostedSourceToJson(this);
}

/// A package in a git repository.
@JsonSerializable(disallowUnrecognizedKeys: true)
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

  factory GitSource.fromJson(Map json) => _$GitSourceFromJson(json);

  @override
  Map<String, Object?> toJson() => _$GitSourceToJson(this);
}

/// Reads and writes a [Version] as a string.
final class VersionConverter implements JsonConverter<Version, String> {
  const VersionConverter();

  @override
  Version fromJson(String json) => Version.parse(json);

  @override
  String toJson(Version object) => object.toString();
}

/// The `language_version` of an entry in `vendor.yaml`.
///
/// This decides which `// @dart=` marker the vendored libraries and their
/// parts get.
sealed class LanguageVersion {
  /// No marker is written: the code has the language version of the root
  /// package.
  static const inherit = InheritLanguageVersion._();

  /// Every library and part gets a marker for the language version that the
  /// vendored package has according to its own `pubspec.yaml`.
  static const upstream = UpstreamLanguageVersion._();

  const LanguageVersion();

  /// Parses the string `inherit`, `upstream` or a version of the form `X.Y`.
  ///
  /// Throws [FormatException] if [json] is anything else, such as a number:
  /// YAML reads `3.10` without quotes as the number 3.1.
  factory LanguageVersion.fromJson(Object? json) {
    if (json == 'inherit') {
      return inherit;
    }
    if (json == 'upstream') {
      return upstream;
    }
    final parts = json is String ? json.split('.') : const <String>[];
    if (parts.length == 2 && parts.every(_digits.hasMatch)) {
      final major = int.tryParse(parts[0]);
      final minor = int.tryParse(parts[1]);
      if (major != null && minor != null) {
        return ExactLanguageVersion(major, minor);
      }
    }
    throw FormatException(
      'language_version must be "inherit", "upstream" or a version in quotes '
      'such as "3.5"',
    );
  }

  String toJson();
}

/// The value of `language_version` for [version], `null` to leave the key
/// out.
String? languageVersionToJson(LanguageVersion version) =>
    version == LanguageVersion.inherit ? null : version.toJson();

/// The type of [LanguageVersion.inherit].
final class InheritLanguageVersion extends LanguageVersion {
  const InheritLanguageVersion._();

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

/// The type of [LanguageVersion.upstream].
final class UpstreamLanguageVersion extends LanguageVersion {
  const UpstreamLanguageVersion._();

  @override
  String toJson() => 'upstream';
}
