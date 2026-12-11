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

import 'dart:convert' show jsonEncode, utf8;
import 'dart:io' show Directory, File, IOException, Platform;

import 'package:checked_yaml/checked_yaml.dart' show ParsedYamlException;
import 'package:glob/glob.dart' show Glob;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:pubspec_parse/pubspec_parse.dart' show Pubspec;

import 'context.dart';
import 'model/config.dart';
import 'model/lock.dart';
import 'model/operation.dart';
import 'repository.dart';
import 'rewrite/mechanical.dart';
import 'root_package.dart';
import 'source/model.dart';
import 'source/upstream.dart';
import 'util/exceptions.dart';
import 'util/line_endings.dart';
import 'version.dart';

/// Ref of the commit holding the last tree that the mechanical step built in
/// a scratch repository.
const _baseRef = 'refs/vendor/base';

/// A root package with its `vendor.yaml` and `vendor.lock`.
final class Project {
  final VendorContext ctx;
  final RootPackage root;
  final Git git;

  /// What the vendored packages should be.
  final VendorConfig config;

  /// What the vendored packages are, updated by [saveLock].
  VendorLock lock;

  Project._(this.ctx, this.root, this.config, this.lock)
    : git = Git(
        ctx.environment,
        emptyFile: ctx.resolve('.dart_tool/vendor/gitconfig'),
      );

  /// Reads `pubspec.yaml`, `vendor.yaml` and `vendor.lock` of the root
  /// package of [ctx].
  ///
  /// A missing `vendor.lock` is an empty one.
  ///
  /// Throws [VendorFailure] if:
  ///  * a file cannot be read or is not valid,
  ///  * a command stopped on a conflict and has neither been continued nor
  ///    aborted, unless [duringOperation] is set.
  factory Project.load(VendorContext ctx, {bool duringOperation = false}) {
    final operation = Operation.read(ctx);
    if (operation != null && !duringOperation) {
      throw VendorFailure(
        ExitCode.tempFail,
        'The command "${operation.command}" stopped on a conflict in '
        '$thirdPartyFolder/${operation.name}. Resolve the conflict and run '
        '`dart run vendor continue`, or run `dart run vendor abort`.',
      );
    }
    final root = RootPackage.read(ctx);
    final configFile = File(ctx.resolve('vendor.yaml'));
    final lockFile = File(ctx.resolve('vendor.lock'));
    try {
      if (!configFile.existsSync()) {
        throw VendorFailure(
          ExitCode.config,
          'There is no vendor.yaml in ${ctx.root}.',
        );
      }
      final config = VendorConfig.fromYaml(
        configFile.readAsStringSync(),
        sourceUrl: configFile.uri,
      );
      var lock = VendorLock(rootPackage: root.name);
      if (lockFile.existsSync()) {
        lock = VendorLock.fromYaml(
          lockFile.readAsStringSync(),
          sourceUrl: lockFile.uri,
        );
        if (lock.version >= Version.parse(packageVersion).nextMinor) {
          throw VendorFailure(
            ExitCode.data,
            'vendor.lock was written by package:vendor ${lock.version}, '
            'which is newer than $packageVersion. Upgrade package:vendor.',
          );
        }
      }
      return Project._(ctx, root, config, lock);
    } on ParsedYamlException catch (e) {
      throw VendorFailure(ExitCode.config, e.formattedMessage ?? e.message);
    } on IOException catch (e) {
      throw VendorFailure(ExitCode.ioError, 'Unable to read configuration: $e');
    }
  }

  /// Writes [lock] to `vendor.lock` and makes it the current lock.
  ///
  /// The file keeps its line ending, and is left alone when it has the same
  /// contents already.
  void saveLock(VendorLock lock) {
    final file = File(ctx.resolve('vendor.lock'));
    writeTextFile(
      file,
      utf8.encode(lock.toYaml()),
      lineEnding: lineEndingOf(file),
    );
    this.lock = lock;
  }

  /// Opens the scratch repository of the vendored package [name].
  Future<Repository> repository(String name) =>
      Repository.open(git, ctx.cacheFolder(name));

  /// Builds the tree that the folder of [name] has for [dependency], before
  /// any patches.
  ///
  /// Fetches the package, unless [repository] holds it already, and runs the
  /// mechanical step for the root package named [rootPackageName], unless
  /// [repository] holds its result for the same input and the same SDK. When
  /// [pin] is given the package must be what was pinned.
  ///
  /// Throws [VendorFailure] if the package cannot be fetched, differs from
  /// [pin], or needs a newer SDK than the root package allows.
  Future<(TreeId tree, LockedDependency locked)> buildBase(
    Repository repository,
    String name,
    VendoredDependency dependency, {
    LockedSource? pin,
    String? rootPackageName,
  }) {
    final key = jsonEncode([
      name,
      dependency.toJson(),
      pin?.toJson(),
      rootPackageName ?? root.name,
    ]);
    return _bases[key] ??= _buildBase(
      repository,
      name,
      dependency,
      pin: pin,
      rootPackageName: rootPackageName ?? root.name,
    );
  }

  /// Results of [buildBase], which is deterministic within one invocation.
  final _bases = <String, Future<(TreeId, LockedDependency)>>{};

  Future<(TreeId, LockedDependency)> _buildBase(
    Repository repository,
    String name,
    VendoredDependency dependency, {
    required LockedSource? pin,
    required String rootPackageName,
  }) async {
    final upstream = await fetchUpstream(
      ctx,
      repository,
      package: dependency.package,
      source: dependency.source,
      pin: pin,
    );
    root.checkSdk(name, dependency, upstream.pubspec);
    _checkIncluded(dependency, upstream.unsupportedEntries);

    // The mechanical step gives the same tree for the same input, as long as
    // the SDK and with it `dart format` are the same.
    final key = jsonEncode({
      'vendor': packageVersion,
      'sdk': Platform.version,
      'upstream': upstream.tree,
      'name': name,
      'package': dependency.package,
      'language_version': dependency.languageVersion.toJson(),
      'import_rewrites': dependency.importRewrites,
      'include': dependency.include,
      'root_package': rootPackageName,
      'root_language_version': root.languageVersion,
    });
    final built = await repository.readCommit(_baseRef);
    if (built != null && built.message == key) {
      return (built.tree, LockedDependency.pin(dependency, upstream.source));
    }
    final tree = await ctx.withTempFolder((folder) async {
      final source = p.join(folder, 'upstream');
      final output = p.join(folder, 'output');
      await repository.exportTree(upstream.tree, source);
      await buildVendoredPackage(
        ctx,
        upstreamFolder: source,
        outputFolder: output,
        name: name,
        dependency: dependency,
        upstreamPubspec: upstream.pubspec,
        rootPackageName: rootPackageName,
        rootLanguageVersion: root.languageVersion,
      );
      return await _folderTree(repository, output, name);
    });
    await repository.updateRef(
      _baseRef,
      await repository.commit(tree, message: key),
    );
    return (tree, LockedDependency.pin(dependency, upstream.source));
  }

  /// The source pin that applies to [dependency], given what is [locked].
  ///
  /// The pin holds as long as `vendor.yaml` names the same package and the
  /// same source.
  LockedSource? pinFor(
    VendoredDependency dependency,
    LockedDependency? locked,
  ) {
    if (locked == null || locked.package != dependency.package) {
      return null;
    }
    return switch ((dependency.source, locked.source)) {
      (HostedSource(:final version, :final url), final LockedHostedSource pin)
          when version == pin.version && (url == null || url == pin.url) =>
        pin,
      (
        GitSource(:final url, :final ref, :final path),
        final LockedGitSource pin,
      )
          when url == pin.url && ref == pin.ref && path == pin.path =>
        pin,
      _ => null,
    };
  }

  /// Lists the dependencies of the vendored package [name] that it takes from
  /// pub: those that its entry does not rewrite to a vendored package.
  ///
  /// The dependencies are read from the `vendored-pubspec.yaml` in its folder,
  /// the list is empty without one.
  List<String> pubDependencies(String name) {
    final dependency = config.dependencies[name];
    final file = File(
      p.join(ctx.vendoredFolder(name), 'vendored-pubspec.yaml'),
    );
    if (dependency == null || !file.existsSync()) {
      return const [];
    }
    final Pubspec pubspec;
    try {
      pubspec = parsePubspec(file.readAsStringSync());
    } on FormatException {
      return const [];
    }
    return [
      for (final package in pubspec.dependencies.keys)
        if (!dependency.importRewrites.containsKey(package)) package,
    ];
  }

  /// Lists the dependencies of the vendored package [name] that nothing
  /// provides.
  ///
  /// A dependency is provided when the entry of [name] rewrites it to a
  /// vendored package, or when the root package depends on it.
  List<String> missingDependencies(String name) => [
    for (final package in pubDependencies(name))
      if (!root.pubspec.dependencies.containsKey(package)) package,
  ];

  /// Returns the tree of the files in the folder of [name], or `null` if the
  /// folder does not exist.
  ///
  /// Throws [VendorFailure] if a file can be neither text nor binary, see
  /// [readFile].
  Future<TreeId?> diskTree(Repository repository, String name) async {
    final folder = ctx.vendoredFolder(name);
    if (!Directory(folder).existsSync()) {
      return null;
    }
    return await _folderTree(repository, folder, name);
  }

  /// Stores the files in [folder], which are or become the folder of [name],
  /// as a tree and returns its id.
  ///
  /// Text files are stored as [toLf] gives them. Every tree that a folder is
  /// compared with, or that a patch applies to, is stored by this function or
  /// derived from such trees with patch files, which are read with [toLf].
  Future<TreeId> _folderTree(
    Repository repository,
    String folder,
    String name,
  ) => ctx.withTempFolder((copy) async {
    copyFolder(folder, copy, '$thirdPartyFolder/$name');
    return await repository.importTree(copy);
  });

  /// Replaces the folder of [name] with the files of [tree].
  ///
  /// A text file that is in the folder already keeps its line endings. The
  /// files are written to a temporary folder that is then renamed into place.
  Future<void> place(Repository repository, String name, TreeId tree) =>
      ctx.withTempFolder((folder) async {
        final target = ctx.vendoredFolder(name);
        final files = p.join(folder, 'new');
        await repository.exportTree(tree, files);
        Directory(p.dirname(target)).createSync(recursive: true);
        if (exists(target)) {
          keepLineEndings(files, target);
          Directory(target).renameSync(p.join(folder, 'old'));
        }
        Directory(files).renameSync(target);
      });
}

/// Checks that [dependency] includes none of [unsupportedEntries].
///
/// Throws [VendorFailure] if it does.
void _checkIncluded(
  VendoredDependency dependency,
  List<UnsupportedEntry> unsupportedEntries,
) {
  final include = [
    for (final pattern in dependency.include)
      Glob(pattern, context: p.posix, caseSensitive: true),
  ];
  final included = [
    for (final entry in unsupportedEntries)
      if (include.any((glob) => glob.matches(entry.path)))
        '  ${entry.path} (${entry.reason})\n',
  ];
  if (included.isNotEmpty) {
    throw VendorFailure(
      ExitCode.data,
      'Package ${dependency.package} has entries that are not files, which '
      'cannot be vendored:\n'
      '${included.join()}'
      'Leave them out with `include` in vendor.yaml.',
    );
  }
}
