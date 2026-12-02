#!/usr/bin/env python3
"""Adds YouMod's translations to the third-party tweaks cloned for the IPA build.

  apply.py <workspace>

Two kinds of additions, both kept next to this script:

  <Bundle>.bundle/<lang>.lproj/Localizable.strings
      Merged into every cloned tweak that ships <Bundle>.bundle under
      layout/Library/Application Support. Our keys replace the tweak's own
      entries for the same keys; the tweak's other keys are kept, and the
      .lproj is created when the tweak has none for that language.

  sources.json  {"<repo dir>": {"<file>": [[english, japanese], ...]}}
      For tweaks without a strings table: each @"english" literal becomes an
      expression that picks the Japanese text when YouTube runs in Japanese.

A tweak that isn't cloned (disabled in the workflow inputs) is skipped. Text
that no longer matches upstream prints a warning instead of failing the build.
"""
import glob
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ENTRY = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;[^\n]*\n?', re.M)
IS_JAPANESE = '[[[[NSBundle mainBundle] preferredLocalizations] firstObject] hasPrefix:@"ja"]'
MARKER = '/* Translations added by YouMod (tools/l10n) */'


def warn(message):
    print(f'::warning::{message}')


def read_strings(path):
    raw = open(path, 'rb').read()
    for encoding in ('utf-8-sig', 'utf-16'):
        try:
            return raw.decode(encoding)
        except UnicodeDecodeError:
            pass
    sys.exit(f'::error::Cannot decode {path}')


def merge_strings(overlay_path, target_path, english_path, label):
    overlay = read_strings(overlay_path)
    keys = [k for k, _ in ENTRY.findall(overlay)]
    if os.path.exists(english_path):
        english = {k for k, _ in ENTRY.findall(read_strings(english_path))}
        for key in keys:
            if key not in english:
                warn(f'{label}: "{key}" is not in the tweak\'s English strings any more')
    existing = read_strings(target_path) if os.path.exists(target_path) else ''
    existing = existing.split(MARKER, 1)[0]     # drop what an earlier run added
    replaced = set(keys)
    kept = ENTRY.sub(lambda m: '' if m.group(1) in replaced else m.group(0), existing).rstrip()
    os.makedirs(os.path.dirname(target_path), exist_ok=True)
    with open(target_path, 'w', encoding='utf-8', newline='') as out:
        if kept:
            out.write(kept + '\n\n')
        out.write(MARKER + '\n')
        out.write(overlay.strip() + '\n')
    print(f'  {label}: {len(keys)} entries')


def apply_overlays(workspace):
    for overlay in sorted(glob.glob(os.path.join(HERE, '*.bundle', '*.lproj', 'Localizable.strings'))):
        lproj_dir = os.path.dirname(overlay)
        bundle = os.path.basename(os.path.dirname(lproj_dir))
        lproj = os.path.basename(lproj_dir)
        pattern = os.path.join(workspace, '*', 'layout', 'Library', 'Application Support', bundle)
        targets = [t for t in glob.glob(pattern) if not os.path.abspath(t).startswith(HERE)]
        if not targets:
            print(f'  {bundle}: not cloned, skipped')
            continue
        for target in targets:
            merge_strings(overlay, os.path.join(target, lproj, 'Localizable.strings'),
                          os.path.join(target, 'en.lproj', 'Localizable.strings'),
                          os.path.relpath(os.path.join(target, lproj), workspace))


def objc_literal(text):
    return '@"' + text.replace('\\', '\\\\').replace('"', '\\"') + '"'


def apply_sources(workspace):
    table = json.load(open(os.path.join(HERE, 'sources.json'), encoding='utf-8'))
    for repo, files in table.items():
        if not os.path.isdir(os.path.join(workspace, repo)):
            print(f'  {repo}: not cloned, skipped')
            continue
        for name, pairs in files.items():
            path = os.path.join(workspace, repo, name)
            if not os.path.exists(path):
                warn(f'{repo}/{name} not found')
                continue
            source = open(path, encoding='utf-8', newline='').read()
            done = 0
            for english, japanese in pairs:
                literal = objc_literal(english)
                if objc_literal(japanese) in source:    # already done by an earlier run
                    done += 1
                    continue
                if literal not in source:
                    warn(f'{repo}/{name}: {literal} not found')
                    continue
                source = source.replace(literal, f'({IS_JAPANESE} ? {objc_literal(japanese)} : {literal})')
                done += 1
            open(path, 'w', encoding='utf-8', newline='').write(source)
            print(f'  {repo}/{name}: {done}/{len(pairs)} strings')


if __name__ == '__main__':
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    apply_overlays(sys.argv[1])
    apply_sources(sys.argv[1])
