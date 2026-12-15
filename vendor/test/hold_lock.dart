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

import 'dart:io' show stdout;

import 'package:http/http.dart' as http;
import 'package:vendor/src/context.dart';

/// Takes the lock of the root package in the folder that is the only
/// argument, prints `locked` and waits to be killed.
Future<void> main(List<String> arguments) async {
  final context = VendorContext(
    root: arguments.single,
    defaultHostedUrl: Uri.https('pub.dev'),
    client: http.Client(),
    log: (_) {},
    warning: (_) {},
  );
  await context.lock();
  stdout.writeln('locked');
  await Future<void>.delayed(const Duration(days: 1));
}
