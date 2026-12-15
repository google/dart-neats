// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'config.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

VendorConfig _$VendorConfigFromJson(Map json) => $checkedCreate(
  'VendorConfig',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const ['import_rewrites', 'vendored_dependencies'],
    );
    final val = VendorConfig(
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
                  MapEntry(k as String, VendoredDependency.fromJson(e as Map)),
            ) ??
            const {},
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'importRewrites': 'import_rewrites',
    'dependencies': 'vendored_dependencies',
  },
);

Map<String, dynamic> _$VendorConfigToJson(VendorConfig instance) =>
    <String, dynamic>{
      'import_rewrites': instance.importRewrites,
      'vendored_dependencies': instance.dependencies.map(
        (k, e) => MapEntry(k, e.toJson()),
      ),
    };

VendoredDependency _$VendoredDependencyFromJson(Map json) => $checkedCreate(
  'VendoredDependency',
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
    final val = VendoredDependency(
      package: $checkedConvert('package', (v) => v as String),
      hosted: $checkedConvert(
        'hosted',
        (v) => v == null ? null : HostedSource.fromJson(v as Map),
      ),
      git: $checkedConvert(
        'git',
        (v) => v == null ? null : GitSource.fromJson(v as Map),
      ),
      languageVersion: $checkedConvert(
        'language_version',
        (v) =>
            v == null ? LanguageVersion.inherit : LanguageVersion.fromJson(v),
      ),
      importRewrites: $checkedConvert(
        'import_rewrites',
        (v) =>
            (v as Map?)?.map((k, e) => MapEntry(k as String, e as String)) ??
            const {},
      ),
      include: $checkedConvert(
        'include',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ??
            defaultInclude,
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

Map<String, dynamic> _$VendoredDependencyToJson(VendoredDependency instance) =>
    <String, dynamic>{
      'package': instance.package,
      'hosted': ?instance.hosted?.toJson(),
      'git': ?instance.git?.toJson(),
      'language_version': ?languageVersionToJson(instance.languageVersion),
      'import_rewrites': instance.importRewrites,
      'include': instance.include,
      'patches': instance.patches,
    };

HostedSource _$HostedSourceFromJson(Map json) =>
    $checkedCreate('HostedSource', json, ($checkedConvert) {
      $checkKeys(json, allowedKeys: const ['version', 'url']);
      final val = HostedSource(
        $checkedConvert(
          'version',
          (v) => const VersionConverter().fromJson(v as String),
        ),
        url: $checkedConvert(
          'url',
          (v) => v == null ? null : Uri.parse(v as String),
        ),
      );
      return val;
    });

Map<String, dynamic> _$HostedSourceToJson(HostedSource instance) =>
    <String, dynamic>{
      'version': const VersionConverter().toJson(instance.version),
      'url': ?instance.url?.toString(),
    };

GitSource _$GitSourceFromJson(Map json) =>
    $checkedCreate('GitSource', json, ($checkedConvert) {
      $checkKeys(json, allowedKeys: const ['url', 'ref', 'path']);
      final val = GitSource(
        $checkedConvert('url', (v) => v as String),
        ref: $checkedConvert('ref', (v) => v as String?),
        path: $checkedConvert('path', (v) => v as String? ?? '.'),
      );
      return val;
    });

Map<String, dynamic> _$GitSourceToJson(GitSource instance) => <String, dynamic>{
  'url': instance.url,
  'ref': ?instance.ref,
  'path': instance.path,
};
