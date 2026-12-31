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

/// API for packages that extend `package:typed_sql` with database-specific
/// types and functions.
///
/// An extension package can:
///  * declare a column type with a [CodecColumnType] (referenced from a
///    [CustomDataType] as `static const sqlType`), and
///  * declare SQL functions as [SqlFunction]s, expose them as extension methods
///    that build a [CallExpression], and provide renderers for each dialect
///    it supports, to be passed as `functions:` to the dialect.
///
/// > [!WARNING]
/// > This interface is NOT stable yet.
///
/// @docImport 'package:typed_sql/typed_sql.dart';
@experimental
library;

import 'package:meta/meta.dart';

export 'src/dialect/function_table.dart'
    show FnContext, FnRenderer, FunctionTable;
export 'src/typed_sql.dart'
    show
        CallExpression,
        CodecColumnType,
        ColumnType,
        CoreFunctions,
        SqlFunction,
        SqlTypeCodec;
