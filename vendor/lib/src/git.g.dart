// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'git.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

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
