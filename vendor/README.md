# Vendoring packages in Dart

Tool for vendoring packages into a Dart project, and rewriting import/export
statements.

**Disclaimer:** This is not an officially supported Google product.

The pub package eco-system powering Dart and Flutter only supports a single
version of each package. This has many benefits, such as:
 * Avoids confusing type errors saying that an object of type `Foo` is not
   type `Foo`; which will happen if two versions of the same library providing
   `Foo` are used in the same codebase.
 * Discourages a bloated dependency trees, because these easily cause
   resolution conflicts.
 * Discourages use of outdated package versions, because these won't work in
   conjunction with other packages that require the newest version.

However, while it is almost always preferable to use well maintained
dependencies that themselves have up-to-date dependencies. It can on occasion be
necessary to keep using an unmaintained package or outdated package version.
Often this happens if there is no alternative package that is well maintained,
or maybe the changes necessary to upgrade are large and requires major
refactoring that you're not willing to undertake at this point.

Regardless, of the reasons, when using outdated packages in combination with
packages that are kept up-to-date it's easy to run into a version resolution
conflict because of mutual dependencies, and the single package version
limitation. If the changes between two versions of a package is minor, these
resolution conflicts can often be overruled using `dependency_overrides`.
This won't solve incompatibilities, but it can make the version solver ignore
them. Just because two version numbers are incompatible doesn't mean the code in
the package has breaking changes, or that those breaking changes affect your
usecase.

If two versions of a dependency is truly desired then `dependency_overrides`
won't solve the problem. In practice the only solution available is to either
fork the package, or copy/paste (vendor) the package into your project. This is
what `package:vendor` can help do: vendor a package into your project.

In short, `package:vendor` helps to manage _vendored packages_, that is
manage packages that are copied into your source tree.

## Usage

Add `package:vendor` as a dev dependency (`dart pub add dev:vendor`) and
describe the packages to vendor in `vendor.yaml`, next to `pubspec.yaml`.
`git` 2.32 or newer must be installed.

```yaml
# vendor.yaml
import_rewrites:
  # Rewrites applied to the root package when the entry is added, and reversed
  # when it is removed:
  #   import 'package:<package>/...'
  # becomes
  #   import 'package:<root>/src/third_party/<name>/lib/...'
  <package>: <name>
vendored_dependencies:
  # Vendored into lib/src/third_party/<name>/
  <name>:
    package: <package>
    # Either a version from a package repository:
    version: <version>
    # Optional, defaults to PUB_HOSTED_URL or https://pub.dev
    hosted: <url>
    # Or a git repository:
    git:
      url: <url or path>
      # Optional branch, tag or commit, defaults to the default branch
      ref: <ref>
      # Optional folder of the package in the repository, defaults to .
      path: <path>
    # Optional: inherit (default), upstream, or a version such as 3.5
    language_version: inherit
    import_rewrites:
      # Rewrites applied inside lib/src/third_party/<name>/
      <package>: <name>
    # Optional, glob patterns for the files to copy. Defaults to:
    include:
      - pubspec.yaml # renamed to vendored-pubspec.yaml
      - README.md
      - LICENSE
      - CHANGELOG.md
      - lib/**
      - analysis_options.yaml
```

`dart run vendor` then copies the packages, rewrites imports and records what
it did in `vendor.lock`. Check `vendor.yaml`, `vendor.lock` and
`lib/src/third_party/` into version control.

## Commands

| Command | Does |
|---------|------|
| `dart run vendor sync` | Makes the vendored folders what `vendor.yaml` asks for. This is the default command. |
| `dart run vendor verify` | Checks that the vendored folders are what `vendor.yaml` asks for, without changing anything. For continuous integration. |
| `dart run vendor status` | Shows what is out of date, edited, or missing a dependency. |

All commands take `--json`.

`sync` refuses to touch a vendored folder with changes that `vendor.lock` does
not describe. Pass `--force` to discard them.

## What vendoring does to a package

A vendored folder is a function of the package, its entry in `vendor.yaml` and
the root package:

 * files matching `include` are copied, `pubspec.yaml` is renamed to
   `vendored-pubspec.yaml`,
 * `analysis_options.yaml` is replaced by a generated one that enables no
   lints, with the original as a comment,
 * URIs in `import`, `export`, `part`, `part of` and `/// @docImport` are
   rewritten: imports of the package itself and those in `import_rewrites`,
 * Dart files get a `// @dart=` marker, depending on `language_version`,
 * Dart files are formatted with `dart format`.

Text files are stored with LF line endings.

In a package from a git repository, a symbolic link to a file of the
repository is vendored as that file, the way `dart pub publish` does. Other
symbolic links and submodules cannot be vendored, `sync` fails when `include`
matches one.

### language_version

 * `inherit` writes no marker: the code has the language version of the root
   package.
 * `X.Y`, for example `3.5`, marks every library and part with `// @dart=3.5`.
 * `upstream` marks every library and part with the language version that the
   vendored package has according to its own `pubspec.yaml`.

The root package must allow no older Dart SDK than the vendored package
requires, `sync` and `verify` fail otherwise.

### vendor.lock

`vendor.lock` holds the configuration that was applied and pins every source:
the sha256 of the archive of a hosted package, the commit of a git repository.
`verify` fetches the same source again when it is not cached under
`.dart_tool/vendor/`, so the result does not depend on the machine.

A git `ref` that names a branch stays at the pinned commit until the entry in
`vendor.yaml` changes. `git fetch` runs with your git configuration, so
credential helpers and SSH keys work for private repositories.

Only the folders named in `vendor.lock` belong to `package:vendor`. Other code
in `lib/src/third_party/` is part of the root package: it is never overwritten,
deleted or reformatted, and `import_rewrites` apply to its Dart files as they
do to the other Dart files of the root package.
