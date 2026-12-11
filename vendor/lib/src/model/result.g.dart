// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'result.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

SyncResult _$SyncResultFromJson(Map json) =>
    $checkedCreate('SyncResult', json, ($checkedConvert) {
      final val = SyncResult(
        packages: $checkedConvert(
          'packages',
          (v) => (v as List<dynamic>)
              .map(
                (e) =>
                    PackageChange.fromJson(Map<String, Object?>.from(e as Map)),
              )
              .toList(),
        ),
        rewrittenFiles: $checkedConvert(
          'rewritten_files',
          (v) => (v as List<dynamic>).map((e) => e as String).toList(),
        ),
        conflict: $checkedConvert(
          'conflict',
          (v) => v == null
              ? null
              : Conflict.fromJson(Map<String, Object?>.from(v as Map)),
        ),
      );
      return val;
    }, fieldKeyMap: const {'rewrittenFiles': 'rewritten_files'});

Map<String, dynamic> _$SyncResultToJson(SyncResult instance) =>
    <String, dynamic>{
      'packages': instance.packages.map((e) => e.toJson()).toList(),
      'rewritten_files': instance.rewrittenFiles,
      'conflict': ?instance.conflict?.toJson(),
    };

Conflict _$ConflictFromJson(Map json) =>
    $checkedCreate('Conflict', json, ($checkedConvert) {
      final val = Conflict(
        name: $checkedConvert('name', (v) => v as String),
        patch: $checkedConvert('patch', (v) => v as String),
        files: $checkedConvert(
          'files',
          (v) => (v as List<dynamic>).map((e) => e as String).toList(),
        ),
      );
      return val;
    });

Map<String, dynamic> _$ConflictToJson(Conflict instance) => <String, dynamic>{
  'name': instance.name,
  'patch': instance.patch,
  'files': instance.files,
};

PatchResult _$PatchResultFromJson(Map json) =>
    $checkedCreate('PatchResult', json, ($checkedConvert) {
      final val = PatchResult(
        name: $checkedConvert('name', (v) => v as String),
        applied: $checkedConvert(
          'applied',
          (v) => (v as List<dynamic>).map((e) => e as String).toList(),
        ),
        conflict: $checkedConvert(
          'conflict',
          (v) => v == null
              ? null
              : Conflict.fromJson(Map<String, Object?>.from(v as Map)),
        ),
      );
      return val;
    });

Map<String, dynamic> _$PatchResultToJson(PatchResult instance) =>
    <String, dynamic>{
      'name': instance.name,
      'applied': instance.applied,
      'conflict': ?instance.conflict?.toJson(),
    };

PatchListResult _$PatchListResultFromJson(Map json) =>
    $checkedCreate('PatchListResult', json, ($checkedConvert) {
      final val = PatchListResult(
        name: $checkedConvert('name', (v) => v as String),
        patches: $checkedConvert(
          'patches',
          (v) => (v as List<dynamic>)
              .map(
                (e) =>
                    ListedPatch.fromJson(Map<String, Object?>.from(e as Map)),
              )
              .toList(),
        ),
      );
      return val;
    });

Map<String, dynamic> _$PatchListResultToJson(PatchListResult instance) =>
    <String, dynamic>{
      'name': instance.name,
      'patches': instance.patches.map((e) => e.toJson()).toList(),
    };

ListedPatch _$ListedPatchFromJson(Map json) =>
    $checkedCreate('ListedPatch', json, ($checkedConvert) {
      final val = ListedPatch(
        slug: $checkedConvert('slug', (v) => v as String),
        state: $checkedConvert(
          'state',
          (v) => $enumDecode(_$PatchStateEnumMap, v),
        ),
        summary: $checkedConvert('summary', (v) => v as String),
      );
      return val;
    });

Map<String, dynamic> _$ListedPatchToJson(ListedPatch instance) =>
    <String, dynamic>{
      'slug': instance.slug,
      'state': _$PatchStateEnumMap[instance.state]!,
      'summary': instance.summary,
    };

const _$PatchStateEnumMap = {
  PatchState.applied: 'applied',
  PatchState.conflict: 'conflict',
  PatchState.unapplied: 'unapplied',
};

AbortResult _$AbortResultFromJson(Map json) =>
    $checkedCreate('AbortResult', json, ($checkedConvert) {
      final val = AbortResult($checkedConvert('name', (v) => v as String));
      return val;
    });

Map<String, dynamic> _$AbortResultToJson(AbortResult instance) =>
    <String, dynamic>{'name': instance.name};

VerifyResult _$VerifyResultFromJson(Map json) =>
    $checkedCreate('VerifyResult', json, ($checkedConvert) {
      final val = VerifyResult(
        $checkedConvert(
          'problems',
          (v) => (v as List<dynamic>)
              .map((e) => Problem.fromJson(Map<String, Object?>.from(e as Map)))
              .toList(),
        ),
      );
      return val;
    });

Map<String, dynamic> _$VerifyResultToJson(VerifyResult instance) =>
    <String, dynamic>{
      'problems': instance.problems.map((e) => e.toJson()).toList(),
    };

AddResult _$AddResultFromJson(Map json) => $checkedCreate(
  'AddResult',
  json,
  ($checkedConvert) {
    final val = AddResult(
      name: $checkedConvert('name', (v) => v as String),
      entry: $checkedConvert(
        'entry',
        (v) => Map<String, Object?>.from(v as Map),
      ),
      addedDependencies: $checkedConvert(
        'added_dependencies',
        (v) => (v as List<dynamic>).map((e) => e as String).toList(),
      ),
      removedDependency: $checkedConvert(
        'removed_dependency',
        (v) => v as bool,
      ),
      sdkConstraint: $checkedConvert('sdk_constraint', (v) => v as String?),
      rewrittenFiles: $checkedConvert(
        'rewritten_files',
        (v) => (v as List<dynamic>).map((e) => e as String).toList(),
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'addedDependencies': 'added_dependencies',
    'removedDependency': 'removed_dependency',
    'sdkConstraint': 'sdk_constraint',
    'rewrittenFiles': 'rewritten_files',
  },
);

Map<String, dynamic> _$AddResultToJson(AddResult instance) => <String, dynamic>{
  'name': instance.name,
  'entry': instance.entry,
  'added_dependencies': instance.addedDependencies,
  'removed_dependency': instance.removedDependency,
  'sdk_constraint': ?instance.sdkConstraint,
  'rewritten_files': instance.rewrittenFiles,
};

RemoveResult _$RemoveResultFromJson(Map json) => $checkedCreate(
  'RemoveResult',
  json,
  ($checkedConvert) {
    final val = RemoveResult(
      name: $checkedConvert('name', (v) => v as String),
      addedDependency: $checkedConvert('added_dependency', (v) => v as String?),
      rewrittenFiles: $checkedConvert(
        'rewritten_files',
        (v) => (v as List<dynamic>).map((e) => e as String).toList(),
      ),
      conflict: $checkedConvert(
        'conflict',
        (v) => v == null
            ? null
            : Conflict.fromJson(Map<String, Object?>.from(v as Map)),
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'addedDependency': 'added_dependency',
    'rewrittenFiles': 'rewritten_files',
  },
);

Map<String, dynamic> _$RemoveResultToJson(RemoveResult instance) =>
    <String, dynamic>{
      'name': instance.name,
      'added_dependency': ?instance.addedDependency,
      'rewritten_files': instance.rewrittenFiles,
      'conflict': ?instance.conflict?.toJson(),
    };

Problem _$ProblemFromJson(Map json) => $checkedCreate('Problem', json, (
  $checkedConvert,
) {
  final val = Problem(
    $checkedConvert('message', (v) => v as String),
    name: $checkedConvert('name', (v) => v as String?),
    files: $checkedConvert(
      'files',
      (v) =>
          (v as List<dynamic>?)
              ?.map(
                (e) => FileChange.fromJson(Map<String, Object?>.from(e as Map)),
              )
              .toList() ??
          const [],
    ),
  );
  return val;
});

Map<String, dynamic> _$ProblemToJson(Problem instance) => <String, dynamic>{
  'message': instance.message,
  'name': ?instance.name,
  'files': instance.files.map((e) => e.toJson()).toList(),
};

StatusResult _$StatusResultFromJson(Map json) =>
    $checkedCreate('StatusResult', json, ($checkedConvert) {
      final val = StatusResult(
        packages: $checkedConvert(
          'packages',
          (v) => (v as List<dynamic>)
              .map(
                (e) =>
                    PackageStatus.fromJson(Map<String, Object?>.from(e as Map)),
              )
              .toList(),
        ),
        conflict: $checkedConvert(
          'conflict',
          (v) => v == null
              ? null
              : Conflict.fromJson(Map<String, Object?>.from(v as Map)),
        ),
      );
      return val;
    });

Map<String, dynamic> _$StatusResultToJson(StatusResult instance) =>
    <String, dynamic>{
      'packages': instance.packages.map((e) => e.toJson()).toList(),
      'conflict': ?instance.conflict?.toJson(),
    };

PackageStatus _$PackageStatusFromJson(Map json) => $checkedCreate(
  'PackageStatus',
  json,
  ($checkedConvert) {
    final val = PackageStatus(
      name: $checkedConvert('name', (v) => v as String),
      package: $checkedConvert('package', (v) => v as String),
      state: $checkedConvert(
        'state',
        (v) => $enumDecode(_$PackageStateEnumMap, v),
      ),
      editedFiles: $checkedConvert(
        'edited_files',
        (v) =>
            (v as List<dynamic>?)
                ?.map(
                  (e) =>
                      FileChange.fromJson(Map<String, Object?>.from(e as Map)),
                )
                .toList() ??
            const [],
      ),
      patches: $checkedConvert(
        'patches',
        (v) =>
            (v as List<dynamic>?)
                ?.map(
                  (e) =>
                      ListedPatch.fromJson(Map<String, Object?>.from(e as Map)),
                )
                .toList() ??
            const [],
      ),
      unlistedPatches: $checkedConvert(
        'unlisted_patches',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      missingDependencies: $checkedConvert(
        'missing_dependencies',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'editedFiles': 'edited_files',
    'unlistedPatches': 'unlisted_patches',
    'missingDependencies': 'missing_dependencies',
  },
);

Map<String, dynamic> _$PackageStatusToJson(PackageStatus instance) =>
    <String, dynamic>{
      'name': instance.name,
      'package': instance.package,
      'state': _$PackageStateEnumMap[instance.state]!,
      'edited_files': instance.editedFiles.map((e) => e.toJson()).toList(),
      'patches': instance.patches.map((e) => e.toJson()).toList(),
      'unlisted_patches': instance.unlistedPatches,
      'missing_dependencies': instance.missingDependencies,
    };

const _$PackageStateEnumMap = {
  PackageState.notVendored: 'not-vendored',
  PackageState.outOfDate: 'out-of-date',
  PackageState.upToDate: 'up-to-date',
  PackageState.removed: 'removed',
};

FileChange _$FileChangeFromJson(Map json) =>
    $checkedCreate('FileChange', json, ($checkedConvert) {
      final val = FileChange(
        $checkedConvert('path', (v) => v as String),
        $checkedConvert('kind', (v) => $enumDecode(_$FileChangeKindEnumMap, v)),
      );
      return val;
    });

Map<String, dynamic> _$FileChangeToJson(FileChange instance) =>
    <String, dynamic>{
      'path': instance.path,
      'kind': _$FileChangeKindEnumMap[instance.kind]!,
    };

const _$FileChangeKindEnumMap = {
  FileChangeKind.added: 'added',
  FileChangeKind.modified: 'modified',
  FileChangeKind.deleted: 'deleted',
};
