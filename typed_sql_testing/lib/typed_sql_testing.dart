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

/// Shared test infrastructure for `package:typed_sql` and its backends.
///
/// `TestRunner` runs the same tests against SQLite, PostgreSQL and MariaDB.
library;

export 'package:checks/checks.dart';
export 'package:test/test.dart' show fail;

export 'src/testrunner.dart' show TestRunner;
export 'src/types/checks_helper.dart';
