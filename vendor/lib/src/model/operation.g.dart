// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'operation.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

Operation _$OperationFromJson(Map json) =>
    $checkedCreate('Operation', json, ($checkedConvert) {
      final val = Operation(
        command: $checkedConvert('command', (v) => v as String),
        name: $checkedConvert('name', (v) => v as String),
        locked: $checkedConvert(
          'locked',
          (v) => Map<String, Object?>.from(v as Map),
        ),
        tip: $checkedConvert(
          'tip',
          (v) => const _CommitIdConverter().fromJson(v as String),
        ),
        applied: $checkedConvert(
          'applied',
          (v) => (v as List<dynamic>).map((e) => e as String).toList(),
        ),
        conflict: $checkedConvert('conflict', (v) => v as String),
        files: $checkedConvert(
          'files',
          (v) => (v as List<dynamic>).map((e) => e as String).toList(),
        ),
        remaining: $checkedConvert(
          'remaining',
          (v) => (v as List<dynamic>).map((e) => e as String).toList(),
        ),
      );
      return val;
    });

Map<String, dynamic> _$OperationToJson(Operation instance) => <String, dynamic>{
  'command': instance.command,
  'name': instance.name,
  'locked': instance.locked,
  'tip': const _CommitIdConverter().toJson(instance.tip),
  'applied': instance.applied,
  'conflict': instance.conflict,
  'files': instance.files,
  'remaining': instance.remaining,
};
