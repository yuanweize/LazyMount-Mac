#!/usr/bin/env python3
"""Verify the candidate catalog and require complete locales for public releases."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import subprocess


ROOT = Path(__file__).resolve().parents[1]
CATALOG = ROOT / 'Resources/Localizable.xcstrings'
TARGETS = ('zh-Hans', 'zh-Hant', 'cs', 'de', 'fr', 'es', 'ja', 'ko')
LANGUAGES = ('en', *TARGETS)
SLOTS = re.compile(r'%(?:([1-9]\d*)\$)?(?:[-+#0 ]*\d*(?:\.\d+)?)?(hh|ll|[hlLztj])?([@diouxXfFeEgGcsap%])')
SWIFT_LITERAL = re.compile(
    r'\b(?:Text|Button|Label|Toggle|Picker|TextField|SecureField|Section|LabeledContent|ProgressView|'
    r'accessibilityLabel|help)\(\s*"([^"\\\n]+)"'
)
PLURALS = {
    'en': {'one', 'other'}, 'cs': {'one', 'few', 'many', 'other'}, 'de': {'one', 'other'},
    'fr': {'one', 'many', 'other'}, 'es': {'one', 'many', 'other'},
}


def slots(text):
    seen = []
    for position, width, kind in SLOTS.findall(text):
        if kind != '%':
            seen.append((int(position) if position else len(seen) + 1, width + kind))
    return Counter(seen)


def values(row, locale):
    if 'stringUnit' in row:
        yield row['stringUnit']
    for dimension, variants in row.get('variations', {}).items():
        if dimension == 'plural' and not PLURALS.get(locale, {'other'}) <= set(variants):
            raise ValueError(f'{locale}: plural variants are incomplete')
        for entry in variants.values():
            yield from values(entry, locale)
    if 'substitutions' in row:
        raise ValueError('Named string substitutions require an explicit checker for their argument positions.')


def no_duplicate_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'Duplicate localization key: {key}')
        result[key] = value
    return result


def compiler_keys(directories):
    keys = set()
    files = [file for directory in directories for file in directory.glob('*.stringsdata')]
    if not files:
        raise ValueError('No Swift compiler .stringsdata files were found.')
    for file in files:
        raw = json.loads(file.read_text())
        keys.update(unit['key'] for unit in raw['tables'].get('Localizable', []))
    if not keys:
        raise ValueError('Compiler extraction has no Localizable keys.')
    return keys


def bundle_table(path):
    result = subprocess.run(['/usr/bin/plutil', '-convert', 'json', '-o', '-', str(path)],
                            capture_output=True, check=True, text=True)
    return json.loads(result.stdout)


def verify_bundle(bundle, requested, entries):
    resources = bundle / 'Contents/Resources'
    info = bundle_table(bundle / 'Contents/Info.plist')
    if set(info.get('CFBundleLocalizations', [])) != set(requested):
        raise ValueError('Bundle metadata does not declare the expected languages.')
    actual = {resource.stem for resource in resources.glob('*.lproj')}
    if actual != set(requested):
        raise ValueError(f'Packaged languages differ: {sorted(actual)}')
    for locale in requested:
        folder = resources / (locale + '.lproj')
        strings = bundle_table(folder / 'Localizable.strings')
        stringsdict = folder / 'Localizable.stringsdict'
        plurals = bundle_table(stringsdict) if stringsdict.exists() else {}
        for key, entry in entries.items():
            if entry.get('shouldTranslate') is False:
                continue
            translated = entry.get('localizations', {}).get(locale)
            if translated is None and locale == 'en':
                if strings.get(key) != key:
                    raise ValueError(f'{locale}: bundle is missing the source value for {key}')
            elif translated is not None and 'stringUnit' in translated:
                if strings.get(key) != translated['stringUnit']['value']:
                    raise ValueError(f'{locale}: bundle value differs from catalog for {key}')
            elif translated is not None and key not in plurals:
                raise ValueError(f'{locale}: bundle has no variations for {key}')


def verify(args):
    catalog = json.loads(CATALOG.read_text(), object_pairs_hook=no_duplicate_keys)
    if catalog['sourceLanguage'] != 'en':
        raise ValueError('The LazyMount catalog must use English as its source language.')
    entries = catalog['strings']
    coverage = {locale: set() for locale in TARGETS}
    invariant = {key for key, entry in entries.items() if entry.get('shouldTranslate') is False}
    for key, entry in entries.items():
        localizations = entry.get('localizations', {})
        if key in invariant and localizations:
            raise ValueError(f'Invariant key also contains translations: {key}')
        for locale, translated in localizations.items():
            units = list(values(translated, locale))
            for unit in units:
                if slots(key) != slots(unit['value']):
                    raise ValueError(f'{locale}: placeholder mismatch for {key}')
            if locale in coverage and units and all(unit['state'] == 'translated' and unit['value'].strip() for unit in units):
                coverage[locale].add(key)
    requested = LANGUAGES
    if args.compiler_strings:
        source_keys = compiler_keys(args.compiler_strings)
    else:
        source_keys = {match.group(1) for path in (ROOT / 'Sources/LazyMountMenu').glob('*.swift')
                       for match in SWIFT_LITERAL.finditer(path.read_text())}
    missing = source_keys - entries.keys()
    unused = entries.keys() - source_keys if args.compiler_strings else set()
    required = entries.keys() - invariant
    untranslated = {locale: required - coverage[locale] for locale in requested[1:]}
    print(json.dumps({'catalogEntries': len(entries), 'invariantEntries': len(invariant),
                      'translatedEntries': {locale: len(keys) for locale, keys in coverage.items()},
                      'sourceAudit': 'swiftCompiler' if args.compiler_strings else 'directLiterals',
                      'unreferencedCatalogEntries': len(unused),
                      'untrackedStaticSwiftUILiterals': len(missing)}, sort_keys=True))
    if missing:
        raise ValueError('Missing source keys: ' + ', '.join(sorted(missing)))
    incomplete = {locale: len(keys) for locale, keys in untranslated.items() if keys}
    if incomplete:
        raise ValueError('Incomplete requested locales: ' + json.dumps(incomplete, sort_keys=True))
    if args.release and unused:
        raise ValueError('Catalog keys without a compiler reference: ' + ', '.join(sorted(unused)))
    if args.bundle:
        verify_bundle(args.bundle, requested, entries)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', type=Path)
    parser.add_argument('--compiler-strings', type=Path, action='append',
                        help='Directory emitted by swiftc -emit-localized-strings; repeat for separate targets.')
    parser.add_argument('--release', action='store_true')
    args = parser.parse_args()
    if args.release and not args.compiler_strings:
        parser.error('Public releases require exact Swift compiler string extraction.')
    try:
        verify(args)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        parser.error(str(error))


if __name__ == '__main__':
    main()
