// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'lock.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

VendorLock _$VendorLockFromJson(Map json) => $checkedCreate(
  'VendorLock',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'version',
        'root_package',
        'import_rewrites',
        'vendored_dependencies',
      ],
      requiredKeys: const ['version'],
    );
    final val = VendorLock(
      version: $checkedConvert(
        'version',
        (v) => _$JsonConverterFromJson<String, Version>(
          v,
          const VersionConverter().fromJson,
        ),
      ),
      rootPackage: $checkedConvert('root_package', (v) => v as String),
      importRewrites: $checkedConvert(
        'import_rewrites',
        (v) =>
            (v as Map?)?.map((k, e) => MapEntry(k as String, e as String)) ??
            const {},
      ),
      dependencies: $checkedConvert(
        'vendored_dependencies',
        (v) =>
            (v as Map?)?.map(
              (k, e) =>
                  MapEntry(k as String, LockedDependency.fromJson(e as Map)),
            ) ??
            const {},
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'rootPackage': 'root_package',
    'importRewrites': 'import_rewrites',
    'dependencies': 'vendored_dependencies',
  },
);

Map<String, dynamic> _$VendorLockToJson(VendorLock instance) =>
    <String, dynamic>{
      'version': const VersionConverter().toJson(instance.version),
      'root_package': instance.rootPackage,
      'import_rewrites': instance.importRewrites,
      'vendored_dependencies': instance.dependencies.map(
        (k, e) => MapEntry(k, e.toJson()),
      ),
    };

Value? _$JsonConverterFromJson<Json, Value>(
  Object? json,
  Value? Function(Json json) fromJson,
) => json == null ? null : fromJson(json as Json);

LockedDependency _$LockedDependencyFromJson(Map json) => $checkedCreate(
  'LockedDependency',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'package',
        'hosted',
        'git',
        'language_version',
        'import_rewrites',
        'include',
        'patches',
      ],
    );
    final val = LockedDependency(
      package: $checkedConvert('package', (v) => v as String),
      hosted: $checkedConvert(
        'hosted',
        (v) => v == null ? null : LockedHostedSource.fromJson(v as Map),
      ),
      git: $checkedConvert(
        'git',
        (v) => v == null ? null : LockedGitSource.fromJson(v as Map),
      ),
      languageVersion: $checkedConvert(
        'language_version',
        (v) =>
            v == null ? LanguageVersion.inherit : LanguageVersion.fromJson(v),
      ),
      importRewrites: $checkedConvert(
        'import_rewrites',
        (v) => Map<String, String>.from(v as Map),
      ),
      include: $checkedConvert(
        'include',
        (v) => (v as List<dynamic>).map((e) => e as String).toList(),
      ),
      patches: $checkedConvert(
        'patches',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'languageVersion': 'language_version',
    'importRewrites': 'import_rewrites',
  },
);

Map<String, dynamic> _$LockedDependencyToJson(LockedDependency instance) =>
    <String, dynamic>{
      'package': instance.package,
      'hosted': ?instance.hosted?.toJson(),
      'git': ?instance.git?.toJson(),
      'language_version': ?languageVersionToJson(instance.languageVersion),
      'import_rewrites': instance.importRewrites,
      'include': instance.include,
      'patches': instance.patches,
    };

LockedHostedSource _$LockedHostedSourceFromJson(Map json) =>
    $checkedCreate('LockedHostedSource', json, ($checkedConvert) {
      $checkKeys(json, allowedKeys: const ['version', 'url', 'sha256']);
      final val = LockedHostedSource(
        $checkedConvert(
          'version',
          (v) => const VersionConverter().fromJson(v as String),
        ),
        url: $checkedConvert('url', (v) => Uri.parse(v as String)),
        sha256: $checkedConvert('sha256', (v) => v as String),
      );
      return val;
    });

Map<String, dynamic> _$LockedHostedSourceToJson(LockedHostedSource instance) =>
    <String, dynamic>{
      'version': const VersionConverter().toJson(instance.version),
      'url': instance.url.toString(),
      'sha256': instance.sha256,
    };

LockedGitSource _$LockedGitSourceFromJson(Map json) =>
    $checkedCreate('LockedGitSource', json, ($checkedConvert) {
      $checkKeys(json, allowedKeys: const ['url', 'ref', 'path', 'commit']);
      final val = LockedGitSource(
        $checkedConvert('url', (v) => v as String),
        ref: $checkedConvert('ref', (v) => v as String?),
        path: $checkedConvert('path', (v) => v as String),
        commit: $checkedConvert('commit', (v) => v as String),
      );
      return val;
    });

Map<String, dynamic> _$LockedGitSourceToJson(LockedGitSource instance) =>
    <String, dynamic>{
      'url': instance.url,
      'ref': ?instance.ref,
      'path': instance.path,
      'commit': instance.commit,
    };
