Tool for vendoring packages into a Dart project, rewriting imports to the
vendored copy, and maintaining patches for it.

**Disclaimer:** This is not an officially supported Google product.

Pub resolves a single version of each package. When you need a fix that is not
released, or a version that conflicts with your other dependencies, you can
copy the package into your own: `package:vendor` copies it into
`lib/src/third_party/<name>/`, keeps your changes as patch files, merges them
when you upgrade, and removes the copy again once it is no longer needed.

This works for pure Dart packages whose types are not part of your public API.
It does not work for:
 * Packages with build hooks,
 * Flutter plugins, and,
 * Packages reading their own source from `PUB_CACHE`.

## Vendoring a package

Add `package:vendor` as a dev dependency and vendor a package.

```console
$ dart pub add dev:vendor
$ dart run vendor add http_methods
```

This copies the package into `lib/src/third_party/http_methods/`, moves its
dependencies into your `pubspec.yaml`, and rewrites your imports:

```dart @example example/bin/main.dart#main
import 'package:example/src/third_party/http_methods/lib/http_methods.dart';

void main() {
  print(isHttpMethod(' get '));
}
```

It also writes `vendor.yaml`, which you can edit by hand and apply with
`dart run vendor`:

```yaml @example example/vendor.yaml
# Rewrites applied to the Dart files of this package when an entry is added,
# and reversed when it is removed:
#   import 'package:http_methods/...'
# becomes
#   import 'package:example/src/third_party/http_methods/lib/...'
import_rewrites:
  http_methods: http_methods

vendored_dependencies:
  # Vendored into lib/src/third_party/http_methods/
  http_methods:
    package: http_methods
    hosted:
      version: 1.1.1
    # Applied to the vendored folder in this order, the files are
    # lib/src/third_party/patch/http_methods-<slug>.patch
    patches:
      - trim-whitespace
```

Check `vendor.yaml`, `vendor.lock` and `lib/src/third_party/` into `git`.
`dart run vendor remove http_methods` reverses all of it.

## Patching a vendored package

Edit the files in `lib/src/third_party/http_methods/`, then capture the change
as a patch:

```console
$ dart run vendor patch new http_methods trim-whitespace \
    -m 'Ignores whitespace around the method in isHttpMethod().'
```

A patch is the output of `git diff` for the vendored folder, with an optional
description on top:

```diff @example example/lib/src/third_party/patch/http_methods-trim-whitespace.patch
Ignores whitespace around the method in isHttpMethod().

diff --git a/lib/http_methods.dart b/lib/http_methods.dart
index 05b7dcc32096558a3678db5b6aa272fde8f09512..9c10c900cd95348e4847d39864906984811899f4 100644
--- a/lib/http_methods.dart
+++ b/lib/http_methods.dart
@@ -24,8 +24,10 @@ library http_methods;

 /// True, if the [method] given is an IANA registered HTTP method.
 ///
-/// This method does a case-insensitive comparison.
-bool isHttpMethod(String method) => httpMethods.contains(method.toUpperCase());
+/// This method does a case-insensitive comparison, and ignores whitespace
+/// around [method].
+bool isHttpMethod(String method) =>
+    httpMethods.contains(method.trim().toUpperCase());

 /// True, if the [method] given is specified in HTTP 1.1, and thus, MUST be
 /// supported by all HTTP servers.
```

The vendored folder is the package with its patches applied in the order
`vendor.yaml` lists them. To change a patch that is not the last one,
`patch pop` until it is, edit, `patch fixup`, then `patch push` the rest.

## Upgrading

```console
$ dart run vendor upgrade http_methods
```

The patches are merged into the new version and the patch files are rewritten.
A patch that does not merge leaves conflict markers in the vendored folder:
resolve them and run `dart run vendor continue`, or run
`dart run vendor abort`.

## Checking in continuous integration

```console
$ dart run vendor verify
```

This fails when the vendored folders are not what `vendor.yaml`, `vendor.lock`
and the patch files describe, and changes nothing.

## Commands

| Command | Does |
|---------|------|
| `add <package>[@<version>]` | Adds a package to `vendor.yaml`, updates `pubspec.yaml`, then syncs. Takes `--name`, `--git-url`, `--git-ref`, `--git-path` and `--no-rewrite`. |
| `remove <name>` | Removes a package from `vendor.yaml`, deletes its folder and patches, reverses the rewrites and adds the package back to `pubspec.yaml`, unless it is there already. |
| `upgrade <name> [<version>]` | Changes the version, or moves a git source to the newest commit, then syncs. |
| `sync` | Makes the vendored folders what `vendor.yaml` asks for. The default command. Never edits `pubspec.yaml`. |
| `verify` | Checks that the vendored folders are up to date. |
| `status` | Shows edited files, patches, conflicts and missing dependencies. |
| `patch list <name>` | Lists the patches of a vendored folder in order: `+` applied, `-` not applied, `*` has conflicts. |
| `patch new <name> <slug> [-m <text>]` | Captures the changes in a vendored folder as a new patch. |
| `patch fixup <name>` | Folds the changes in a vendored folder into the last applied patch. |
| `patch pop <name>` | Un-applies the last applied patch. |
| `patch push <name>` | Applies the next patch. |
| `continue` | Continues after a conflict has been resolved. |
| `abort` | Gives up after a conflict and restores the folder. |

Run them as `dart run vendor <command>`. All commands take `--json`.

## vendor.yaml

| Key | Meaning |
|-----|---------|
| `import_rewrites` | Map from package name to vendored folder name. Applied to the Dart files of your package when an entry is added, reversed when it is removed. Imports written later are left alone, so both copies can be used. |
| `vendored_dependencies.<name>` | A package to vendor into `lib/src/third_party/<name>/`. |
| `package` | Name of the package. |
| `hosted` | `version` to fetch from a package repository, with optional `url` of the repository, which defaults to `PUB_HOSTED_URL`, or `https://pub.dev`. |
| `git` | Instead of `hosted`: `url` of a git repository, with optional `ref` and `path`. |
| `language_version` | `inherit`, `upstream` or a version in quotes such as `"3.5"`, see below. |
| `import_rewrites` | Rewrites applied inside the vendored folder, to use other vendored packages. |
| `include` | Glob patterns for the files to copy. Defaults to `pubspec.yaml`, `README.md`, `LICENSE`, `CHANGELOG.md`, `lib/**` and `analysis_options.yaml`. |
| `patches` | Names of the patches for the vendored folder, in the order they apply. |

Every dependency of a vendored package must either:
 * be vendored and listed in its `import_rewrites`, or,
 * be a dependency in your `pubspec.yaml`.

Using `vendor add <package>` will take care of this.

## What vendoring does to a package

 * Files matching `include` are copied, `pubspec.yaml` is renamed to
   `vendored-pubspec.yaml`.
 * URIs in `import`, `export`, `part`, `part of` and `/// @docImport` are
   rewritten: those of the package itself and those in `import_rewrites`.
 * Dart files get a `// @dart=` marker, depending on `language_version`.
 * Dart files are formatted with `dart format`, text files get LF line endings.
 * `analysis_options.yaml` is replaced by one that enables no lints:

```yaml @example example/lib/src/third_party/http_methods/analysis_options.yaml
# Generated by package:vendor. Lints are disabled for vendored code.
#
# Upstream analysis_options.yaml:
#
# include: package:lints/recommended.yaml
```

Patches apply to the rewritten and reformatted result. Thus, when formatting
changes `verify` fails until `sync` has rebased the patches.

Generally, `package:vendor` will:
 * Be agnostic towards line-endings.
 * Ignore file modes when vendoring files and applying patches.
 * Vendor a symlink to a file as that file when vendoring from a git
   repository (not on Windows, where `git` checks out a symlink as a file
   holding its path).

`language_version` has three values:

 * `inherit` language version from your root package.
 * `"X.Y"`, for example `"3.5"`, marks every library and part with
   `// @dart=3.5`.
 * `upstream` marks every library and part with the default language version of
   the vendored package.

## vendor.lock

`vendor.lock` records what was applied and pins every source: the sha256 of the
archive of a hosted package, the commit of a git repository.

```yaml @example example/vendor.lock
# Generated by package:vendor. Do not edit.
version: 1.0.0
root_package: example
import_rewrites:
  http_methods: http_methods
vendored_dependencies:
  http_methods:
    package: http_methods
    hosted:
      version: 1.1.1
      url: https://pub.dev
      sha256: 6bccce8f1ec7b5d701e7921dca35e202d425b57e317ba1a37f2638590e29e566
    import_rewrites: {}
    include:
      - pubspec.yaml
      - README.md
      - LICENSE
      - CHANGELOG.md
      - lib/**
      - analysis_options.yaml
    patches:
      - trim-whitespace
```

Only the folders named in `vendor.lock` and `lib/src/third_party/patch/` belong
to `package:vendor`.

## Skill for AI agents

The [vendor-packages](skills/vendor-packages/SKILL.md) skill teaches an agent
these workflows. Install it with `dart run skills@ get`.
