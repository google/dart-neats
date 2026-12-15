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

import 'dart:io' show Platform;

import 'package:pub_semver/pub_semver.dart' show Version;

/// The version of the Dart SDK that runs this program, such as `3.14.3` or
/// `3.15.0-12.0.dev`.
///
/// This is the first word of [Platform.version], which also has the time of
/// the build and the platform.
final Version sdkVersion = Version.parse(Platform.version.split(' ').first);
