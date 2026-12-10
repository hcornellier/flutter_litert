#!/usr/bin/env python3
"""Generate a package's model loading (v3) from the shared core.

Writes, under the package root given by --out:

  lib/src/model_loading/core/*.dart                  (copied, byte-identical)
  lib/src/model_loading/<package>_model_manifest.dart (generated, pure Dart)
  lib/src/model_loading/<package>_models.dart         (generated: <P>Models,
                                                       <P>ModelException)
  lib/src/model_loading/<package>_model_loading.dart  (generated: the public
                                                       exports)
  bin/download_models.dart                            (generated CLI entry)
  test/<package>_models_test.dart                     (generated, VM + Chrome)
  test/model_loading/*.dart                           (shared core tests)

and removes the v2 files it replaces.

Inputs (in the folder above this script, unless given):

  releases/<package>.json     {"<file>": {"sha256", "size", "in_git", ...}}
                              every asset of the models-v1 release; only
                              files matching --include (default *.tflite)
                              become model files.
  hosts/<package>.json        the package's hosts, in order:
                              {"hosts": [{"id": "github" | "huggingface",
                                "label", "native": <base>, "web": <base>,
                                "files": "*" | [names],
                                "web_files": "*" | "in_git" | [names]}]}
                              A file only gets the hosts that carry it.
  core/descriptions/<package>.json  {"<file>": "<one line>"}
  usage/<package>.json        the usage map for `download_models --auto`
                              (see INTEGRATE.md), plus an optional
                              "include": {"<other package>": [names] | "*"}
                              that embeds another package's files with that
                              package's hosts (cat/dog use animal's files).

With `--core flutter_litert` the package uses the core that ships in
flutter_litert (4.4.0 or later) instead of its own copy: nothing is copied,
the generated files import `package:flutter_litert/model_loading.dart`,
`model_loading_cli.dart` and `model_loading_manifest.dart`, and
`lib/src/model_loading/core/` is removed. The shared core tests then live in
flutter_litert; only the test helpers the package's own test needs are
written, unless --with-core-tests asks for all of them. This mode also
accepts `enabled_values` in the usage map (an option gated on an enum value)
and makes the wrapper assert the core version it was generated for.

Standard library only. Runs `dart format` on the generated Dart files (the
copied core files are kept format-clean at the source) unless --no-format.
"""

import argparse
import fnmatch
import json
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
CORE_LIB = os.path.join(HERE, 'lib', 'src', 'model_loading', 'core')
TEMPLATES = os.path.join(HERE, 'templates')
ROOT = os.path.dirname(HERE)
RELEASES = os.path.join(ROOT, 'releases')
HOSTS = os.path.join(ROOT, 'hosts')
USAGE = os.path.join(ROOT, 'usage')
DESCRIPTIONS = os.path.join(HERE, 'descriptions')

# Copied byte-identical into every package; never edited there.
CORE_FILES = [
    'model_cache.dart',
    'model_cache_io.dart',
    'model_cache_stub.dart',
    'model_cache_web.dart',
    'model_cli.dart',
    'model_errors.dart',
    'model_fetch.dart',
    'model_loading_core.dart',
    'model_manifest.dart',
    'model_progress.dart',
    'model_provider.dart',
    'model_usage_scanner.dart',
]
# Shared tests; only the package name is substituted in their imports.
CORE_TEST_FILES = [
    'model_cache_io_test.dart',
    'model_cache_web_test.dart',
    'model_cli_test.dart',
    'model_errors_test.dart',
    'model_provider_test.dart',
    'model_usage_scanner_test.dart',
    'test_cache_directory_io.dart',
    'test_cache_directory_web.dart',
    'test_manifest.dart',
]
# v2 files removed when found.
V2_FILES = [
    'model_asset_loader_core.dart',
    'model_cache.dart',
    'model_cache_io.dart',
    'model_cache_stub.dart',
    'model_cache_web.dart',
    'model_downloader_core.dart',
    'model_fetch.dart',
    'model_fetch_cli.dart',
    'model_release.dart',
]
V2_TEST_FILES = [
    'model_asset_loader_core_test.dart',
    'model_downloader_core_test.dart',
    'model_fetch_cli_test.dart',
]

SHA_RE = re.compile(r'^[0-9a-fA-F]{64}$')
NAME_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]*$')
DART_ID_RE = re.compile(r'^[a-z][a-z0-9_]*$')
IDENT_RE = re.compile(r'^[A-Za-z_$][A-Za-z0-9_$]*$')
TOKEN_RE = re.compile(
    r'^[A-Za-z_$][A-Za-z0-9_$]*(\.[A-Za-z_$][A-Za-z0-9_$]*)?$')
PREFIX_RE = re.compile(r'^[A-Z][A-Za-z0-9]*$')
TAG_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]*$')
HOST_IDS = ('github', 'huggingface')
# The model-loading core version the flutter_litert mode generates for: the
# first one in flutter_litert (4.4.0), which added the version check and
# `enabledValues`.
FLUTTER_LITERT_CORE = (3, 1)
FLUTTER_LITERT_MIN = '4.4.0'
# The helpers the generated package test imports.
CORE_TEST_HELPERS = [
    'test_cache_directory_io.dart',
    'test_cache_directory_web.dart',
    'test_manifest.dart',
]


def fail(message):
    sys.exit('gen_wrapper: error: ' + message)


def read(path):
    with open(path, encoding='utf-8') as f:
        return f.read()


def load_json(path):
    try:
        return json.loads(read(path))
    except FileNotFoundError:
        fail(f'{path}: not found')
    except json.JSONDecodeError as e:
        fail(f'{path}: {e}')


def camel(package):
    parts = package.split('_')
    return parts[0] + ''.join(p[:1].upper() + p[1:] for p in parts[1:])


def load_table(path, include):
    raw = load_json(path)
    if not isinstance(raw, dict) or not raw:
        fail(f'{path}: expected a non-empty JSON object')
    table = {}
    for name, entry in raw.items():
        if not any(fnmatch.fnmatchcase(name, p) for p in include):
            continue
        if not NAME_RE.match(name) or '..' in name:
            fail(f'{path}: {name!r} is not a bare file name')
        if not isinstance(entry, dict):
            fail(f'{path}: {name}: expected an object')
        sha, size, in_git = (entry.get('sha256'), entry.get('size'),
                             entry.get('in_git'))
        if not isinstance(sha, str) or not SHA_RE.match(sha):
            fail(f'{path}: {name}: sha256 must be 64 hex digits')
        if not isinstance(size, int) or isinstance(size, bool) or size <= 0:
            fail(f'{path}: {name}: size must be a positive integer')
        if not isinstance(in_git, bool):
            fail(f'{path}: {name}: in_git must be true or false')
        table[name] = {'sha256': sha.lower(), 'size': size, 'in_git': in_git}
    if not table:
        fail(f'{path}: no file matches --include {include}')
    return table


def load_descriptions(path, table):
    raw = load_json(path)
    if not isinstance(raw, dict):
        fail(f'{path}: expected a JSON object of file name to description')
    result = {}
    for name in table:
        value = raw.get(name)
        if isinstance(value, dict):
            value = value.get('description')
        if not isinstance(value, str) or not value.strip() or '\n' in value:
            fail(f'{path}: {name}: needs a one-line description')
        if '—' in value:
            fail(f'{path}: {name}: no em dashes in descriptions')
        result[name] = value.strip()
    return result


def load_hosts(path, package, table):
    raw = load_json(path)
    hosts = raw.get('hosts') if isinstance(raw, dict) else None
    if not isinstance(hosts, list) or not hosts:
        fail(f'{path}: expected {{"hosts": [...]}}')
    result = []
    for i, host in enumerate(hosts):
        where = f'{path}: hosts[{i}]'
        if not isinstance(host, dict):
            fail(f'{where}: expected an object')
        if host.get('id') not in HOST_IDS:
            fail(f'{where}: id must be one of {HOST_IDS}')
        for key in ('label', 'native', 'web'):
            value = host.get(key)
            if not isinstance(value, str) or not value.strip():
                fail(f'{where}: {key} must be a non-empty string')
            if key != 'label' and (not value.startswith('https://')
                                   or value.endswith('/')):
                fail(f'{where}: {key} must be an https URL without a '
                     'trailing slash')

        def files_of(key):
            value = host.get(key, '*')
            if value == '*':
                return set(table)
            if value == 'in_git':
                return {n for n, e in table.items() if e['in_git']}
            if not isinstance(value, list):
                fail(f'{where}: {key} must be "*", "in_git" or a list')
            unknown = [n for n in value if n not in table]
            if unknown:
                fail(f'{where}: {key}: not model files of {package}: '
                     f'{unknown}')
            return set(value)

        native_files = files_of('files')
        result.append({
            'id': host['id'], 'label': host['label'].strip(),
            'native': host['native'], 'web': host['web'],
            'native_files': native_files,
            'web_files': files_of('web_files') & native_files,
        })
    ids = [h['id'] for h in result]
    if len(set(ids)) != len(ids):
        fail(f'{path}: each host id may appear once')
    for name in table:
        if not any(name in h['native_files'] for h in result):
            fail(f'{path}: no native host carries {name}')
        if not any(name in h['web_files'] for h in result):
            fail(f'{path}: no web host carries {name}')
    hf = [h for h in result if h['id'] == 'huggingface']
    for name in raw.get('not_on_huggingface', []):
        if hf and name in hf[0]['native_files']:
            fail(f'{path}: {name} is listed in not_on_huggingface but the '
                 'huggingface host carries it')
    return result


def load_package(package, include, release_tag):
    table = load_table(os.path.join(RELEASES, f'{package}.json'), include)
    return {
        'package': package, 'version': release_tag, 'table': table,
        'descriptions': load_descriptions(
            os.path.join(DESCRIPTIONS, f'{package}.json'), table),
        'hosts': load_hosts(os.path.join(HOSTS, f'{package}.json'), package,
                            table),
    }


def load_usage(path, raw, names, core_has_enabled_values=False):
    def check_files(value, where):
        if not isinstance(value, list) or any(
                not isinstance(n, str) for n in value):
            fail(f'{path}: {where}: expected a list of file names')
        unknown = [n for n in value if n not in names]
        if unknown:
            fail(f'{path}: {where}: unknown model files {unknown}')
        return value

    triggers = raw.get('triggers')
    if (not isinstance(triggers, list) or not triggers
            or any(not isinstance(t, str) or not IDENT_RE.match(t)
                   for t in triggers)):
        fail(f'{path}: triggers must be a non-empty list of identifiers')
    base = check_files(raw.get('base_files', []), 'base_files')
    options = []
    seen = set()
    for i, option in enumerate(raw.get('options', [])):
        where = f'options[{i}]'
        parameter = option.get('parameter')
        if not isinstance(parameter, str) or not IDENT_RE.match(parameter):
            fail(f'{path}: {where}: parameter must be an identifier')
        if parameter in seen:
            fail(f'{path}: {where}: {parameter} appears twice')
        seen.add(parameter)
        enum = option.get('enum')
        if enum is not None and not IDENT_RE.match(enum):
            fail(f'{path}: {where}: enum must be an identifier')
        values = option.get('values')
        if not isinstance(values, dict) or not values:
            fail(f'{path}: {where}: values must be a non-empty object')
        for value, files in values.items():
            if enum is None and value not in ('true', 'false'):
                fail(f'{path}: {where}: a bool option has the values true '
                     'and false')
            if enum is not None and not IDENT_RE.match(value):
                fail(f'{path}: {where}: {value!r} is not an enum value')
            check_files(files, f'{where}.values.{value}')
        if option.get('default') not in values:
            fail(f'{path}: {where}: default must be one of the values')
        options.append({
            'parameter': parameter, 'enum': enum,
            'default': option['default'], 'values': values,
            'enabled_by': option.get('enabled_by'),
            'enabled_values': option.get('enabled_values'),
        })
    by_name = {o['parameter']: o for o in options}
    for o in options:
        gate, enabling = o['enabled_by'], o['enabled_values']
        where = f'{path}: {o["parameter"]}'
        if gate is None:
            if enabling is not None:
                fail(f'{where}: enabled_values needs enabled_by')
            continue
        if gate not in by_name or gate == o['parameter']:
            fail(f'{where}: enabled_by must name another option')
        gate_option = by_name[gate]
        if enabling is None:
            if gate_option['enum'] is not None:
                fail(f'{where}: enabled_by names the enum option {gate}, so '
                     'enabled_values must list the values that enable it')
            continue
        if not core_has_enabled_values:
            fail(f'{where}: enabled_values needs --core flutter_litert')
        if (not isinstance(enabling, list) or not enabling
                or any(v not in gate_option['values'] for v in enabling)):
            fail(f'{where}: enabled_values must be a non-empty list of '
                 f'values of {gate}: {sorted(gate_option["values"])}')
    tokens = raw.get('tokens', {})
    if not isinstance(tokens, dict):
        fail(f'{path}: tokens must be an object')
    for token, files in tokens.items():
        if not TOKEN_RE.match(token):
            fail(f'{path}: tokens: {token!r} must be `name` or `Type.name`')
        check_files(files, f'tokens.{token}')
    return {'triggers': triggers, 'base': base, 'options': options,
            'tokens': tokens}


def default_files(usage, names):
    """The files the scanner picks for a bare `Trigger()` call."""
    needed = set(usage['base'])
    values = {o['parameter']: o['default'] for o in usage['options']}
    for o in usage['options']:
        gate = o['enabled_by']
        if gate is not None and values.get(gate) not in (
                o['enabled_values'] or ['true']):
            continue
        needed.update(o['values'][o['default']])
    return [n for n in names if n in needed]


def dart_string(value):
    return ("'" + value.replace('\\', '\\\\').replace("'", "\\'")
            .replace('$', '\\$') + "'")


def dart_list(values):
    return '[' + ', '.join(dart_string(v) for v in values) + ']'


def host_const(package, host, web):
    role = host['id'][0].upper() + host['id'][1:]
    return f'_{camel(package)}{role}{"Web" if web else ""}'


def manifest_source(package, prefix, var, entries, usage, sources_note,
                    core_import):
    host_defs = []
    seen = set()
    for owner in entries:
        for host in owner['hosts']:
            for web in (False, True):
                name = host_const(owner['package'], host, web)
                if name in seen:
                    continue
                seen.add(name)
                host_defs.append(
                    f'const {name} = ModelHost(\n'
                    f'  id: {dart_string(host["id"])},\n'
                    f'  label: {dart_string(host["label"])},\n'
                    f'  base: {dart_string(host["web" if web else "native"])}'
                    ',\n);')
    files = []
    for owner in entries:
        for name in owner['names']:
            entry = owner['table'][name]
            native = [host_const(owner['package'], h, False)
                      for h in owner['hosts'] if name in h['native_files']]
            web = [host_const(owner['package'], h, True)
                   for h in owner['hosts'] if name in h['web_files']]
            files.append(
                '    ModelFile(\n'
                f'      name: {dart_string(name)},\n'
                f'      sizeBytes: {entry["size"]},\n'
                f'      sha256: {dart_string(entry["sha256"])},\n'
                f'      description: '
                f'{dart_string(owner["descriptions"][name])},\n'
                f'      package: {dart_string(owner["package"])},\n'
                f'      version: {dart_string(owner["version"])},\n'
                f'      nativeHosts: [{", ".join(native)}],\n'
                f'      webHosts: [{", ".join(web)}],\n'
                '    ),')
    options = []
    for o in usage['options']:
        values = ', '.join(f'{dart_string(k)}: {dart_list(v)}'
                           for k, v in o['values'].items())
        options.append(
            '      ModelOption(\n'
            f'        parameter: {dart_string(o["parameter"])},\n'
            + (f'        enumType: {dart_string(o["enum"])},\n'
               if o['enum'] else '')
            + f'        defaultValue: {dart_string(o["default"])},\n'
            f'        values: {{{values}}},\n'
            + (f'        enabledBy: {dart_string(o["enabled_by"])},\n'
               if o['enabled_by'] else '')
            + (f'        enabledValues: {dart_list(o["enabled_values"])},\n'
               if o['enabled_values'] else '')
            + '      ),')
    tokens = ''.join(f'      {dart_string(k)}: {dart_list(v)},\n'
                     for k, v in usage['tokens'].items())
    nl = '\n'
    return f'''// GENERATED by gen_wrapper.py from {sources_note}.
// Do not edit by hand: regenerate it instead.

/// The model files of {package}: checksums, sizes, hosts and the usage map
/// that `dart run {package}:download_models` (`--auto`) scans for.
///
/// Pure Dart (no Flutter), so the command can import it.
library;

import '{core_import}';

{nl.join(host_defs)}

/// Every model file {package} can load, where it is hosted and which API
/// uses need it.
const ModelManifest {var} = ModelManifest(
  package: {dart_string(package)},
  modelsClass: '{prefix}Models',
  bundledDirectory: 'assets/{package}/models',
  files: [
{nl.join(files)}
  ],
  usage: ModelUsage(
    triggers: {dart_list(usage['triggers'])},
    baseFiles: {dart_list(usage['base'])},
    options: [
{nl.join(options)}
    ],
    tokens: {{
{tokens}    }},
  ),
);
'''


def render(text, subs):
    for key, value in subs.items():
        text = text.replace(key, value)
    leftover = re.findall(r'__[A-Z_]+__', text)
    if leftover:
        fail('unreplaced placeholders: ' + ', '.join(sorted(set(leftover))))
    return text


CORE_DIRECTIVE_RE = re.compile(
    r"^(import|export) '(?:package:[a-z0-9_]+/src/model_loading/)?core/"
    r"(model_[a-z_]+)\.dart'(.*)$")


def use_flutter_litert(text):
    """Rewrites a rendered template to import the core from flutter_litert.

    A file that uses the command imports `model_loading_cli.dart` (pure
    Dart), one that only scans usage imports `model_loading_manifest.dart`,
    any other imports `model_loading.dart`. Exports keep their `show` lists,
    merged into one directive.
    """
    lines = text.split('\n')
    libraries = {m.group(2) for m in map(CORE_DIRECTIVE_RE.match, lines) if m}
    if not libraries:
        return text
    if 'model_cli' in libraries:
        target = 'model_loading_cli.dart'
    elif libraries <= {'model_usage_scanner', 'model_manifest'}:
        target = 'model_loading_manifest.dart'
    else:
        target = 'model_loading.dart'
    uri = f"'package:flutter_litert/{target}'"
    out, shown, done = [], [], set()
    i = 0
    while i < len(lines):
        match = CORE_DIRECTIVE_RE.match(lines[i])
        if not match:
            out.append(lines[i])
            i += 1
            continue
        kind, rest = match.group(1), match.group(3)
        if kind == 'export':
            if rest.strip() == '' and i + 1 < len(lines):
                i += 1
                rest = ' ' + lines[i].strip()
            show = re.match(r'^ show ([A-Za-z0-9_, ]+);$', rest)
            if not show:
                fail('cannot rewrite the export: ' + match.group(0))
            shown += [n.strip() for n in show.group(1).split(',')]
            if 'export' not in done:
                done.add('export')
                out.append('__EXPORT__')
        elif kind not in done:
            if rest != ';':
                fail('cannot rewrite the import: ' + match.group(0))
            done.add(kind)
            out.append(f'import {uri};')
        i += 1
    text = '\n'.join(out)
    if shown:
        text = text.replace(
            '__EXPORT__', f'export {uri}\n    show {", ".join(sorted(shown))};')
    return sort_package_imports(text)


def sort_package_imports(text):
    """Sorts each run of single-line `import 'package:...';` directives."""
    lines = text.split('\n')
    simple = re.compile(r"^import 'package:[^']+'( as [a-z_]+)?;$")
    i = 0
    while i < len(lines):
        j = i
        while j < len(lines) and simple.match(lines[j]):
            j += 1
        if j - i > 1:
            lines[i:j] = sorted(lines[i:j], key=lambda l: l.split("'")[1])
        i = max(j, i + 1)
    return '\n'.join(lines)


def add_core_check(text, prefix):
    """Makes every constructor of <P>Models assert the core version."""
    major, minor = FLUTTER_LITERT_CORE
    declaration = f"""
/// The model loading core this file was generated for.
const String _generatedForCore = '{major}.{minor}';

bool _coreIsCompatible() => isModelLoadingCoreCompatible(
  major: {major},
  minor: {minor},
);

const String _coreMismatch =
    'This package was generated for model loading core $_generatedForCore, '
    'but the resolved flutter_litert has core $modelLoadingCoreVersion. '
    'Upgrade flutter_litert.';
"""
    marker = f'/// A model file of '
    if text.count(marker) != 1:
        fail('models template: cannot place the core version check')
    text = text.replace(marker, declaration.lstrip('\n') + '\n' + marker)
    text, count = re.subn(
        r': super\.(bundled|download|bundledThenDownload|custom)\(',
        lambda m: ': assert(_coreIsCompatible(), _coreMismatch), '
                  f'super.{m.group(1)}(',
        text)
    if count != 4:
        fail(f'models template: expected 4 constructors, found {count}')
    return text


def add_core_test(text):
    """Adds the core version test to the generated package test."""
    major, minor = FLUTTER_LITERT_CORE
    marker = "  test('files and defaultHosts', () {"
    if text.count(marker) != 1:
        fail('models test template: cannot place the core version test')
    test = f"""  test('generated for a compatible model loading core', () {{
    expect(
      isModelLoadingCoreCompatible(major: {major}, minor: {minor}),
      isTrue,
      reason: 'this flutter_litert has core $modelLoadingCoreVersion',
    );
  }});

"""
    return text.replace(marker, test + marker)


def write(path, content, written):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w', encoding='utf-8', newline='\n') as f:
        f.write(content)
    written.append(path)


def copy(src, dst, written):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copyfile(src, dst)
    written.append(dst)


def sdk_lower_bound(pubspec):
    """Returns "X.Y" from the pubspec's `sdk: ">=X.Y..."`, or None."""
    match = re.search(r'^\s+sdk:\s*["\']?(?:>=|\^)\s*(\d+)\.(\d+)',
                      read(pubspec), re.MULTILINE)
    return f'{match.group(1)}.{match.group(2)}' if match else None


def main():
    parser = argparse.ArgumentParser(
        description=__doc__.split('\n\n')[0],
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__.split('\n\n', 1)[1],
    )
    parser.add_argument('--package', required=True, help='Dart package name')
    parser.add_argument('--prefix', required=True,
                        help='class prefix, e.g. Face')
    parser.add_argument('--out', required=True, help='package root directory')
    parser.add_argument('--release-tag', default='models-v1')
    parser.add_argument(
        '--include', action='append', metavar='GLOB',
        help='model file pattern, repeatable (default: *.tflite)')
    parser.add_argument('--usage',
                        help='usage map (default: usage/<package>.json)')
    parser.add_argument('--no-format', action='store_true')
    parser.add_argument(
        '--core', choices=('copy', 'flutter_litert'), default='copy',
        help='copy: copy the core into the package (default). '
             'flutter_litert: import it from flutter_litert '
             f'{FLUTTER_LITERT_MIN} or later and remove the copy')
    parser.add_argument(
        '--with-core-tests', action='store_true',
        help='with --core flutter_litert, also write the shared core tests '
             '(they run against flutter_litert\'s core)')
    args = parser.parse_args()

    if not DART_ID_RE.match(args.package):
        fail(f'--package {args.package!r} is not a Dart package name')
    if not PREFIX_RE.match(args.prefix):
        fail(f'--prefix {args.prefix!r} must be UpperCamelCase')
    if not TAG_RE.match(args.release_tag):
        fail(f'--release-tag {args.release_tag!r} is not a tag name')
    if not os.path.isfile(os.path.join(args.out, 'pubspec.yaml')):
        fail(f'--out {args.out!r} is not a package root (no pubspec.yaml)')

    include = args.include or ['*.tflite']
    own = load_package(args.package, include, args.release_tag)
    own['names'] = sorted(own['table'])
    usage_path = args.usage or os.path.join(USAGE, f'{args.package}.json')
    usage_raw = load_json(usage_path)
    if not isinstance(usage_raw, dict):
        fail(f'{usage_path}: expected a JSON object')
    entries = [own]
    for other, wanted in (usage_raw.get('include') or {}).items():
        if not DART_ID_RE.match(other) or other == args.package:
            fail(f'{usage_path}: include: {other!r} is not another package')
        owner = load_package(other, include, args.release_tag)
        if wanted == '*':
            wanted = sorted(owner['table'])
        if not isinstance(wanted, list):
            fail(f'{usage_path}: include.{other}: a list of files or "*"')
        unknown = [n for n in wanted if n not in owner['table']]
        if unknown:
            fail(f'{usage_path}: include.{other}: unknown files {unknown}')
        clash = [n for n in wanted if n in own['table']]
        if clash:
            fail(f'{usage_path}: include.{other}: {clash} clash with '
                 f'{args.package} files')
        owner['names'] = sorted(set(wanted))
        entries.append(owner)
    names = [n for e in entries for n in e['names']]
    from_litert = args.core == 'flutter_litert'
    if args.with_core_tests and not from_litert:
        fail('--with-core-tests needs --core flutter_litert')
    usage = load_usage(usage_path, usage_raw, set(names),
                       core_has_enabled_values=from_litert)
    defaults = default_files(usage, names)

    var = f'{camel(args.package)}ModelManifest'
    sources_note = ', '.join(
        [f'releases/{e["package"]}.json, hosts/{e["package"]}.json, '
         f'descriptions/{e["package"]}.json' for e in entries]
        + [f'usage/{args.package}.json'])
    smallest = min(names, key=lambda n: next(
        e['table'][n]['size'] for e in entries if n in e['table']))
    subs = {
        '__PACKAGE__': args.package,
        '__PREFIX__': args.prefix,
        '__MANIFEST__': var,
        '__DEFAULT_DIRECTORY__': f'assets/{args.package}/models',
        '__TRIGGER__': usage['triggers'][0],
        '__DEFAULT_FILES__': dart_list(defaults),
        '__SMALL_FILE__': smallest,
    }

    out = os.path.abspath(args.out)
    lib_dir = os.path.join(out, 'lib', 'src', 'model_loading')
    copied, generated, removed = [], [], []

    stale = [os.path.join(lib_dir, n) for n in V2_FILES + [
        f'{args.package}_model_release.dart',
        f'{args.package}_model_downloader.dart']]
    stale += [os.path.join(out, 'test', 'model_loading', n)
              for n in V2_TEST_FILES]
    stale.append(os.path.join(out, 'test', 'model_downloader_test.dart'))
    for path in stale:
        if os.path.isfile(path):
            os.remove(path)
            removed.append(path)

    core_dir = os.path.join(lib_dir, 'core')
    if from_litert:
        for name in CORE_FILES + ['model_loading_core.dart']:
            path = os.path.join(core_dir, name)
            if os.path.isfile(path):
                os.remove(path)
                removed.append(path)
        if os.path.isdir(core_dir):
            if os.listdir(core_dir):
                fail(f'{core_dir} has files that are not core files: '
                     f'{sorted(os.listdir(core_dir))}')
            os.rmdir(core_dir)
        if not args.with_core_tests:
            for name in CORE_TEST_FILES:
                path = os.path.join(out, 'test', 'model_loading', name)
                if name not in CORE_TEST_HELPERS and os.path.isfile(path):
                    os.remove(path)
                    removed.append(path)
    else:
        for name in CORE_FILES:
            copy(os.path.join(CORE_LIB, name),
                 os.path.join(core_dir, name), copied)
    write(os.path.join(lib_dir, f'{args.package}_model_manifest.dart'),
          manifest_source(
              args.package, args.prefix, var, entries, usage, sources_note,
              'package:flutter_litert/model_loading_manifest.dart'
              if from_litert else 'core/model_manifest.dart'), generated)
    for template, target in [
        ('models.dart.tmpl',
         os.path.join(lib_dir, f'{args.package}_models.dart')),
        ('model_loading.dart.tmpl',
         os.path.join(lib_dir, f'{args.package}_model_loading.dart')),
        (os.path.join('bin', 'download_models.dart.tmpl'),
         os.path.join(out, 'bin', 'download_models.dart')),
        (os.path.join('test', 'models_test.dart.tmpl'),
         os.path.join(out, 'test', f'{args.package}_models_test.dart')),
    ]:
        content = render(read(os.path.join(TEMPLATES, template)), subs)
        if from_litert:
            if template == 'models.dart.tmpl':
                content = add_core_check(content, args.prefix)
            if template.endswith('models_test.dart.tmpl'):
                content = add_core_test(content)
            content = use_flutter_litert(content)
        write(target, content, generated)
    test_files = CORE_TEST_FILES
    if from_litert and not args.with_core_tests:
        test_files = CORE_TEST_HELPERS
    for name in test_files:
        content = render(read(os.path.join(TEMPLATES, 'test', 'model_loading',
                                           name)),
                         {'__PACKAGE__': args.package})
        if from_litert:
            content = use_flutter_litert(content)
        write(os.path.join(out, 'test', 'model_loading', name), content,
              generated)

    if not args.no_format:
        # The full path: on Windows `dart` is dart.bat, which subprocess
        # only finds when it is named with its extension.
        dart = shutil.which('dart')
        if not dart:
            fail('dart is not on PATH; install it or pass --no-format')
        version = sdk_lower_bound(os.path.join(out, 'pubspec.yaml'))
        language = [f'--language-version={version}'] if version else []
        result = subprocess.run([dart, 'format', *language, *generated],
                                cwd=out, capture_output=True, text=True)
        if result.returncode != 0:
            fail('dart format failed:\n' + result.stdout + result.stderr)

    for path in removed:
        print('removed', os.path.relpath(path, out))
    if from_litert:
        print('core: flutter_litert (model loading core '
              f'{FLUTTER_LITERT_CORE[0]}.{FLUTTER_LITERT_CORE[1]}). In '
              f'pubspec.yaml: flutter_litert: ^{FLUTTER_LITERT_MIN} or later; '
              'crypto, path_provider and web are no longer needed by model '
              'loading (keep them if other code imports them); the generated '
              'tests need http and crypto (dev_dependencies are enough).')
    for path in copied + generated:
        print(os.path.relpath(path, out))
    print(f'model files: {len(names)} ({len(own["names"])} own'
          + ''.join(f', {len(e["names"])} from {e["package"]}'
                    for e in entries[1:])
          + f'); a bare {usage["triggers"][0]}() needs: {", ".join(defaults)}')


if __name__ == '__main__':
    main()
