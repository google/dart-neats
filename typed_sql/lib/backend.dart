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

/// API for implementing a database backend (adapter and dialect) for
/// `package:typed_sql`.
///
/// This is used by `package:typed_sql_sqlite`, `package:typed_sql_postgres`
/// and `package:typed_sql_mysql`. Application code should not need it.
///
/// > [!WARNING]
/// > This API is NOT stable yet, newer versions of this package may change it
/// > without a major version bump!
library;

export 'src/adapter/adapter.dart';
export 'src/backend.dart';
export 'src/dialect/dialect.dart';
export 'src/dialect/shared_dialect.dart';
export 'src/dialect/shared_select.dart';
export 'src/utils/normalize_json.dart';
export 'src/utils/notifier.dart';
export 'src/utils/socket_path.dart';
export 'src/utils/uuid.dart';
