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

import 'dart:io' show File, IOException;

import 'package:pub_semver/pub_semver.dart'
    show Version, VersionConstraint, VersionRange;
import 'package:pubspec_parse/pubspec_parse.dart' show Pubspec;
import 'package:yaml/yaml.dart'
    show YamlException, YamlMap, YamlNode, loadYamlNode;

import 'context.dart';
import 'model/config.dart';
import 'util/exceptions.dart';

/// The package that vendored packages are copied into.
final class RootPackage {
  final Pubspec pubspec;

  /// Lower bound of the SDK constraint.
  final Version sdk;

  RootPackage._(this.pubspec, this.sdk);

  /// Reads the `pubspec.yaml` of the root package of [ctx].
  ///
  /// Throws [VendorFailure] if there is no usable `pubspec.yaml`.
  factory RootPackage.read(VendorContext ctx) {
    final Pubspec pubspec;
    try {
      pubspec = parsePubspec(
        File(ctx.resolve('pubspec.yaml')).readAsStringSync(),
        sourceUrl: Uri.file(ctx.resolve('pubspec.yaml')),
      );
    } on IOException catch (e) {
      throw VendorFailure(ExitCode.config, 'Unable to read pubspec.yaml: $e');
    } on FormatException catch (e) {
      throw VendorFailure(ExitCode.config, e.message);
    }
    final sdk = sdkLowerBound(pubspec);
    if (sdk == null) {
      throw VendorFailure(
        ExitCode.config,
        'pubspec.yaml must have an SDK constraint with a lower bound.',
      );
    }
    return RootPackage._(pubspec, sdk);
  }

  String get name => pubspec.name;

  /// Language version of the libraries in the package, of the form `X.Y`.
  String get languageVersion => '${sdk.major}.${sdk.minor}';

  /// Checks that the SDKs allowed by this package can run [dependency].
  ///
  /// Throws [VendorFailure] if:
  ///  * [upstream] requires a newer SDK than this package does,
  ///  * the `language_version` of [dependency] is newer than the language
  ///    version of this package.
  void checkSdk(String name, VendoredDependency dependency, Pubspec upstream) {
    final required = sdkLowerBound(upstream);
    if (required != null && required > sdk) {
      throw VendorFailure(
        ExitCode.config,
        'Package ${dependency.package} requires Dart SDK $required, but the '
        'SDK constraint in pubspec.yaml allows $sdk. Raise the SDK constraint '
        'in pubspec.yaml to ^$required.',
      );
    }
    if (dependency.languageVersion
        case ExactLanguageVersion(:final major, :final minor)
        when Version(major, minor, 0) > Version(sdk.major, sdk.minor, 0)) {
      throw VendorFailure(
        ExitCode.config,
        'The language_version $major.$minor of $name is newer than the '
        'language version $languageVersion of the root package. Raise the '
        'SDK constraint in pubspec.yaml to ^$major.$minor.0.',
      );
    }
  }
}

/// Parses the contents of a `pubspec.yaml` that was read from [sourceUrl].
///
/// Throws [FormatException] if [source] is not a pubspec. The message says
/// where in [source] the problem is.
Pubspec parsePubspec(String source, {Uri? sourceUrl}) {
  // Syntax errors and a missing name are found here: [Pubspec.parse] does not
  // describe the former, and fails on the latter when it is lenient.
  final YamlNode yaml;
  try {
    yaml = loadYamlNode(source, sourceUrl: sourceUrl);
  } on YamlException catch (e) {
    throw FormatException('$e');
  }
  if (yaml is YamlMap) {
    final name = yaml['name'];
    if (name is! String || name.isEmpty) {
      throw FormatException(
        (yaml.nodes['name'] ?? yaml).span.message(
          'A pubspec must have a "name" that is a non-empty string.',
        ),
      );
    }
  }
  try {
    return Pubspec.parse(source, sourceUrl: sourceUrl, lenient: true);
  } on Exception catch (e) {
    throw FormatException('$e'.replaceFirst('ParsedYamlException: ', ''));
  }
}

/// The lower bound of the SDK constraint in [pubspec], if it has one.
Version? sdkLowerBound(Pubspec pubspec) => switch (pubspec.environment['sdk']) {
  final Version version => version,
  VersionRange(:final min?) => min,
  VersionConstraint() || null => null,
};

/// The `package:` URI prefix of the libraries in the vendored folder [name] of
/// the package [rootPackageName].
String vendoredPrefix(String rootPackageName, String name) =>
    'package:$rootPackageName/src/third_party/$name/lib/';
