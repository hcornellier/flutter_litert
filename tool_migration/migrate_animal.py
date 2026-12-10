#!/usr/bin/env python3
"""Migrates a checkout of animal_detection (branch feat/model-loading-v3) to
the model loading core in flutter_litert. This is the migration proof.

    python3 -B migrate_animal.py <animal_detection checkout> <flutter_litert checkout>

What it does, and nothing else:
  1. Regenerates the wrapper with `gen_wrapper.py --core flutter_litert
     --with-core-tests`, which also deletes lib/src/model_loading/core/.
  2. Changes the one hand-written import of the copied core
     (test/model_usage_map_test.dart) to flutter_litert's library.
  3. pubspec.yaml: `flutter_litert: ^4.4.0`, and a path override to the
     flutter_litert checkout in the package, its example and its web harness
     (4.4.0 is not published).

It then fails if any Dart file still mentions the copied core, or if a file
outside the expected set changed.
"""
import os
from pathlib import Path
import re
import subprocess
import sys

animal = Path(sys.argv[1]).resolve()
litert = Path(sys.argv[2]).resolve()
here = Path(__file__).resolve().parent


def git(*args):
    return subprocess.run(['git', '-C', str(animal), *args], check=True,
                          capture_output=True, text=True).stdout


if git('status', '--porcelain').strip():
    sys.exit('migrate_animal: the animal_detection checkout is not clean')

subprocess.run(
    [sys.executable, '-B', str(here / 'migration-tool/core/gen_wrapper.py'),
     '--package', 'animal_detection', '--prefix', 'Animal',
     '--out', str(animal), '--core', 'flutter_litert', '--with-core-tests'],
    check=True)

usage_test = animal / 'test/model_usage_map_test.dart'
text = usage_test.read_text(encoding='utf-8')
old = ("import 'package:animal_detection/src/model_loading/core/"
       "model_usage_scanner.dart';\n")
assert text.count(old) == 1
text = text.replace(old, '')
anchor = "import 'package:animal_detection/src/types.dart';\n"
assert text.count(anchor) == 1
text = text.replace(
    anchor,
    anchor + "import 'package:flutter_litert/model_loading_manifest.dart';\n")
usage_test.write_text(text, encoding='utf-8')

for relative in ('pubspec.yaml', 'example/pubspec.yaml',
                 'test_harness/model_loading_web/pubspec.yaml'):
    path = animal / relative
    text = path.read_text(encoding='utf-8')
    text, bumped = re.subn(r'^  flutter_litert: \^4\.1\.1$',
                           '  flutter_litert: ^4.4.0', text, flags=re.M)
    if relative != 'test_harness/model_loading_web/pubspec.yaml':
        assert bumped == 1, relative
    override = os.path.relpath(litert, path.parent).replace(os.sep, '/')
    entry = f'  flutter_litert:\n    path: {override}\n'
    if re.search(r'^dependency_overrides:$', text, flags=re.M):
        text = re.sub(r'^dependency_overrides:\n', 'dependency_overrides:\n'
                      + entry, text, count=1, flags=re.M)
    else:
        text = text.rstrip('\n') + '\n\ndependency_overrides:\n' + entry
    path.write_text(text, encoding='utf-8')

left = subprocess.run(
    ['git', '-C', str(animal), 'grep', '-n', '-E',
     r"model_loading/core|'core/model_", '--', '*.dart'],
    capture_output=True, text=True).stdout
if left.strip():
    sys.exit('migrate_animal: the copied core is still referenced:\n' + left)

changed = sorted(line[3:] for line in git('status', '--porcelain',
                                          '--untracked-files=all').splitlines())
expected_prefixes = (
    'bin/download_models.dart',
    'lib/src/model_loading/',
    'test/animal_detection_models_test.dart',
    'test/model_loading/',
    'test/model_usage_map_test.dart',
    'pubspec.yaml',
    'example/pubspec.yaml',
    'test_harness/model_loading_web/pubspec.yaml',
)
unexpected = [p for p in changed if not p.startswith(expected_prefixes)]
if unexpected:
    sys.exit(f'migrate_animal: unexpected changes: {unexpected}')
public = [p for p in changed if p.startswith('lib/')
          and not p.startswith('lib/src/model_loading/')]
assert not public
print('migrated animal_detection: files changed or removed:')
print(git('status', '--short'))
