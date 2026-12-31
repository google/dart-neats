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

import 'adapter/adapter.dart';
import 'dialect/dialect.dart';

/// A database backend: the [DatabaseAdapter] that talks to the database and
/// the [SqlDialect] that renders SQL for it.
///
/// Backends are created by the backend packages, for example
/// `sqliteBackend` from `package:typed_sql_sqlite`, and passed to `Database`.
final class Backend {
  /// The adapter used to execute SQL.
  final DatabaseAdapter adapter;

  /// The dialect used to render SQL.
  final SqlDialect dialect;

  Backend(this.adapter, this.dialect);

  /// Close the underlying [adapter], see [DatabaseAdapter.close].
  Future<void> close({bool force = false}) => adapter.close(force: force);
}
