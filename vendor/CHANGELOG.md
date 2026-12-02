## v1.0.0-wip
 * Import rewrites are applied to every Dart file in the root package, not only
   to `lib/`, `test/`, `bin/` and `benchmark/`. Nested packages and folders of
   vendored packages are skipped.
 * URIs in `part`, `part of` and `/// @docImport` directives are rewritten.
 * Directives are rewritten in files that have syntax errors, and in files that
   use language features newer than the language version of the root package.
 * Relative imports of a vendored package are rewritten when its import rewrite
   is removed.
 * `--dry-run` on a project without vendored packages no longer prints
   "Failed to check dependencies".
 * The default package repository is `https://pub.dev`.
 * Paths are handled correctly on Windows.

## v0.9.8
 * Bump `package:analyzer` to `^10.0.0`.

## v0.9.7
 * Bump constraint on `package:tar` to `^2.0.0`.

## v0.9.6
 * Bump `package:analyzer` to `>= 2.7.0 <7.0.0`.

## v0.9.5
 * Bump `package:http` to `^1.0.0`.

## v0.9.4
 * Bump lower-bound SDK constraint to `2.14`.

## v0.9.3
 * Added `topics` to `pubspec.yaml`.

## v0.9.2
 * Fix import-path rewriting logic.
 * Bump `package:analyzer` to `>= 2.7.0 <6.0.0`.

## v0.9.1

 * Bump `package:analyzer` to `>= 2.7.0 <5.0.0`.

## v0.9.0

 * Initial release.
