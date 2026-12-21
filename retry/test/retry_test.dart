// Copyright 2018 Google LLC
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

import 'package:test/test.dart';
import 'package:retry/retry.dart';

void main() {
  group('RetryOptions', () {
    test('default delay', () {
      // Since this test is random we'll run it a 1k times...
      for (var j = 0; j < 1000; j++) {
        final ivt = [
          0,
          400,
          800,
          1600,
          3200,
          6400,
          12800,
          25600,
        ];
        var r = RetryOptions();
        for (var i = 0; i < ivt.length; i++) {
          final d = r.delay(i).inMilliseconds;
          expect(d, inInclusiveRange(ivt[i] * 0.74, ivt[i] * 1.26));
        }
      }
    });

    test('avoid overflow', () {
      final r = RetryOptions();
      expect(r.delay(64), r.maxDelay);
    });

    test('retry (success)', () async {
      var count = 0;
      final r = RetryOptions();
      final f = r.retry(() {
        count++;
        return true;
      });
      expect(f, completion(isTrue));
      expect(count, equals(1));
    });

    test('retry (unhandled exception)', () async {
      var count = 0;
      final r = RetryOptions(
        maxAttempts: 5,
      );
      final f = r.retry(() {
        count++;
        throw Exception('Retry will fail');
      }, retryIf: (e) => false);
      await expectLater(f, throwsA(isException));
      expect(count, equals(1));
    });

    test('retry (retryIf, exhaust retries)', () async {
      var count = 0;
      final r = RetryOptions(
        maxAttempts: 5,
        maxDelay: Duration(),
      );
      final f = r.retry(() {
        count++;
        throw FormatException('Retry will fail');
      }, retryIf: (e) => e is FormatException);
      await expectLater(f, throwsA(isFormatException));
      expect(count, equals(5));
    });

    test('retry (success after 2)', () async {
      var count = 0;
      final r = RetryOptions(
        maxAttempts: 5,
        maxDelay: Duration(),
      );
      final f = r.retry(() {
        count++;
        if (count == 1) {
          throw FormatException('Retry will be okay');
        }
        return true;
      }, retryIf: (e) => e is FormatException);
      await expectLater(f, completion(isTrue));
      expect(count, equals(2));
    });

    test('retry (no retryIf)', () async {
      var count = 0;
      final r = RetryOptions(
        maxAttempts: 5,
        maxDelay: Duration(),
      );
      final f = r.retry(() {
        count++;
        if (count == 1) {
          throw FormatException('Retry will be okay');
        }
        return true;
      });
      await expectLater(f, completion(isTrue));
      expect(count, equals(2));
    });

    test('retry (retryIfValue, success after 2)', () async {
      var count = 0;
      final r = RetryOptions(
        maxAttempts: 5,
        maxDelay: Duration(),
      );
      final f = r.retry(() {
        count++;
        return count;
      }, retryIfValue: (value) => value < 2);
      await expectLater(f, completion(equals(2)));
      expect(count, equals(2));
    });

    test('retry (retryIfValue, exhaust retries)', () async {
      var count = 0;
      final r = RetryOptions(
        maxAttempts: 3,
        maxDelay: Duration(),
      );
      final f = r.retry(() {
        count++;
        return 'retry-please';
      }, retryIfValue: (value) => value == 'retry-please');
      await expectLater(f, completion(equals('retry-please')));
      expect(count, equals(3));
    });

    test('retry (retryIfValue, never accepted)', () async {
      var count = 0;
      final r = RetryOptions(
        maxAttempts: 4,
        maxDelay: Duration(),
      );
      final f = r.retry(() {
        count++;
        return false;
      }, retryIfValue: (value) => !value);
      await expectLater(f, completion(isFalse));
      expect(count, equals(4));
    });

    test('retry (retryIfValue, exception is not retried by value)', () async {
      var count = 0;
      var checked = 0;
      final r = RetryOptions(
        maxAttempts: 5,
        maxDelay: Duration(),
      );
      final f = r.retry(
          () {
            count++;
            throw FormatException('Retry will fail');
          },
          retryIf: (e) => false,
          retryIfValue: (value) {
            checked++;
            return true;
          });
      await expectLater(f, throwsA(isFormatException));
      expect(count, equals(1));
      expect(checked, equals(0));
    });

    test('retry (retryIfValue, mixed exception and value)', () async {
      var count = 0;
      final r = RetryOptions(
        maxAttempts: 5,
        maxDelay: Duration(),
      );
      final f = r.retry(
          () {
            count++;
            if (count == 1) {
              throw FormatException('Retry will be okay');
            }
            return count;
          },
          retryIf: (e) => e is FormatException,
          retryIfValue: (value) {
            return value < 3;
          });
      await expectLater(f, completion(equals(3)));
      expect(count, equals(3));
    });

    test('retry (top-level retryIfValue)', () async {
      var count = 0;
      final f = retry(() {
        count++;
        return 'attempt $count';
      }, retryIfValue: (value) => value == 'attempt 1', maxDelay: Duration());
      await expectLater(f, completion(equals('attempt 2')));
      expect(count, equals(2));
    });

    test('retry (unhandled on 2nd try)', () async {
      var count = 0;
      final r = RetryOptions(
        maxAttempts: 5,
        maxDelay: Duration(),
      );
      final f = r.retry(() {
        count++;
        if (count == 1) {
          throw FormatException('Retry will be okay');
        }
        throw Exception('unhandled thing');
      }, retryIf: (e) => e is FormatException);
      await expectLater(f, throwsA(isException));
      expect(count, equals(2));
    });
  });
}
