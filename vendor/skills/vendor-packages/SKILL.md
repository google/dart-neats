---
name: vendor-packages
description: Use when vendoring a Dart package into lib/src/third_party/ with package:vendor, patching vendored code, working on a patch in the middle of a patch stack, upgrading a vendored package and resolving patch conflicts, or un-vendoring; covers vendor.yaml, vendor.lock, the patch files and the `dart run vendor` commands.
---

# Vendoring and patching packages with package:vendor

`package:vendor` copies a pure Dart package into
`lib/src/third_party/<name>/` of the root package, rewrites imports to the
copy, and keeps your changes to it as a stack of patch files. Run every command
from the folder with `pubspec.yaml`, after `dart pub get`. `git` 2.32 or newer
must be installed.

Not for packages with build hooks or native assets, Flutter plugins, or code
that looks up its own `package:` URI at runtime.

## Files

| File | Owner | Purpose |
|------|-------|---------|
| `vendor.yaml` | you and the commands | What to vendor: source, `import_rewrites`, `patches` in order. |
| `vendor.lock` | the commands only | What is vendored: applied config, pinned source, applied patches. Never edit. |
| `lib/src/third_party/<name>/` | the commands, and you while writing a patch | The vendored package with its patches applied. |
| `lib/src/third_party/patch/<name>-<slug>.patch` | the commands | One patch: `git diff` output, optional description on top. |
| `.dart_tool/vendor/` | the commands | Scratch data, not checked in. |

Check in `vendor.yaml`, `vendor.lock`, the vendored folders and the patch
files. Other folders in `lib/src/third_party/` are part of the root package:
the commands never overwrite, delete or reformat them, and the root
`import_rewrites` apply to their Dart files as to any other file of the root
package.

## Rules

- Never edit `vendor.lock`, and never edit a patch file to change code: edit
  the vendored folder and capture the change.
- Every change in a vendored folder must end up in a patch. `sync`, `upgrade`,
  `patch pop` and `patch push` refuse to run while there are changes that are
  not in a patch. Do not pass `--force` unless the changes are disposable.
- `dart run vendor sync` never edits `pubspec.yaml`. Use `vendor add` and
  `vendor remove`, which do.
- An import of the package from pub that is written after vendoring is left
  alone on purpose: using both copies is supported. Import
  `package:<root>/src/third_party/<name>/lib/...` to use the vendored copy.
- Add `--json` to any command for machine-readable output. Exit code 1 from
  `sync`, `upgrade`, `patch push`, `continue` or `remove` with a `conflict` in
  the output means a patch needs resolving, see below.
- Finish with `dart run vendor verify` and `dart analyze`.

## Vendor a package

```console
$ dart run vendor add pem            # version the root package resolves to, else latest
$ dart run vendor add pem:2.0.6      # a given version
$ dart run vendor add pem --git-url https://github.com/org/repo.git --git-ref main --git-path pkgs/pem
$ dart run vendor add pem --name pem2 --no-rewrite   # second copy, keep package:pem from pub
```

`add` writes the entry to `vendor.yaml`, raises the SDK constraint in
`pubspec.yaml` if the package needs it, adds the dependencies of the package to
`pubspec.yaml`, rewrites the imports of the root package and removes the
package from `pubspec.yaml`, then syncs.

If it fails because a dependency of the package conflicts with the root
package, vendor that dependency first and retry:

```console
$ dart run vendor add petitparser --no-rewrite
$ dart run vendor add pem
```

The second `add` then rewrites the imports of `petitparser` inside `pem` to the
vendored copy.

In the other order, `add petitparser` after `pem` is vendored, `pem` keeps
using `package:petitparser` from pub and `add` says so. To make `pem` use the
vendored copy, add the rewrite to its entry in `vendor.yaml` and sync:

```yaml
vendored_dependencies:
  pem:
    package: pem
    version: 2.0.6
    import_rewrites:
      petitparser: petitparser
```

## Write a patch

1. Edit files under `lib/src/third_party/<name>/`. Run `dart analyze` and the
   tests of the root package until the change works.
2. Capture it:

   ```console
   $ dart run vendor patch new pem fix-lowercase -m 'Accepts lowercase labels.'
   ```

   The slug uses `a-z`, `0-9`, `-` and `_`. The patch is added to `patches` in
   `vendor.yaml` after the last applied patch.
3. To add to the last applied patch instead: edit, then
   `dart run vendor patch fixup pem`.

Keep one concern per patch, and describe with `-m` why the patch exists and
when it can be dropped.

## Work on a patch in the middle of the stack

`dart run vendor patch list pem` lists the patches in order: `+` applied,
`-` not applied, `*` has conflicts.

```console
$ dart run vendor patch pop pem      # repeat until the patch to change is the last applied one
# edit lib/src/third_party/pem/...
$ dart run vendor patch fixup pem
$ dart run vendor patch push pem     # repeat until patch list shows no `-`
```

`push` merges each later patch onto the changed one and may stop on a conflict.
`dart run vendor sync` pushes all remaining patches at once.

To drop a patch, remove its slug from `patches` in `vendor.yaml`, run
`dart run vendor sync` and delete the patch file. To reorder patches, reorder
the list and sync.

## Upgrade and resolve conflicts

```console
$ dart run vendor upgrade pem          # latest version, or the newest commit of a git ref
$ dart run vendor upgrade pem 2.1.0    # a given version, or a git ref
```

Every patch is merged into the new version and its file is rewritten. On a
conflict the command exits with 1 and names the patch and the files:

1. Open the listed files under `lib/src/third_party/<name>/` and resolve the
   `<<<<<<<`, `=======`, `>>>>>>>` markers. The part above `=======` is the new
   version of the package with the earlier patches, the part below is what the
   patch wants. Keep the intent of the patch on top of the new code.
2. Run `dart analyze`, then `dart run vendor continue`. The folder as it is
   becomes the result of that patch. `continue` may stop again on a later
   patch.
3. To give up instead: `dart run vendor abort` restores the folder. After
   aborting an upgrade, `vendor.yaml` still names the new version: revert it or
   run the upgrade again.

While a conflict is unresolved, only `status`, `verify`, `patch list`,
`continue` and `abort` run.

A warning that a patch "changes nothing" after an upgrade means the new version
contains the change: remove the slug from `vendor.yaml`, sync, and delete the
patch file.

If `sync` or `verify` fails after a Dart SDK upgrade because the vendored code
is formatted differently, run `dart run vendor sync`. If it then says that a
patch does not apply to what `vendor.lock` describes, the scratch data is
missing: make sure every change is in a patch, then run
`dart run vendor sync --force`.

If `sync` says the package requires a newer Dart SDK than the root package
allows, raise the SDK constraint in `pubspec.yaml` as the message says.

## Un-vendor

When the fix has landed in the package:

```console
$ dart run vendor remove pem
```

This removes the entry and the rewrites to it from `vendor.yaml`, deletes the
folder and its patch files, rewrites imports back to `package:pem/...`
(relative imports of the vendored libraries too), and adds `pem` back to
`pubspec.yaml`, unless it is a dependency or dev dependency there already.
Then run `dart pub upgrade pem` if a newer version is needed.

## vendor.yaml

```yaml
import_rewrites:            # root package: applied when added, reversed when removed
  pem: pem                  # package name: name of the vendored folder
vendored_dependencies:
  pem:                      # folder name in lib/src/third_party/
    package: pem
    version: 2.0.6          # or git: {url: ..., ref: ..., path: ...}
    language_version: inherit   # inherit (default), upstream, or X.Y
    import_rewrites:        # applied inside the vendored folder
      petitparser: petitparser
    patches:                # applied in this order
      - fix-lowercase
```

`language_version` decides the `// @dart=` marker of the vendored Dart files:
`inherit` writes none, `upstream` uses the language version of the vendored
package, `X.Y` uses that version. Use `upstream` when old code does not analyze
at the language version of the root package; `vendor add` sets it by itself.

After editing `vendor.yaml` by hand, run `dart run vendor sync`.

## Continuous integration

```console
$ dart run vendor verify
```

Exits with 1 and says what differs when the vendored folders are not what
`vendor.yaml`, `vendor.lock` and the patch files describe. It changes nothing
in the package and fetches sources that are not cached.
