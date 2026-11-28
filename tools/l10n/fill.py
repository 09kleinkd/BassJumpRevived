#!/usr/bin/env python3
"""Fill build/loc/<lang>.xcloc XLIFFs with translations.py."""
import os, sys
import xml.etree.ElementTree as ET
sys.path.insert(0, os.path.dirname(__file__))
from translations import T, LANGS
NS = 'urn:oasis:names:tc:xliff:document:1.2'
ET.register_namespace('', NS)
root = os.path.join(os.path.dirname(__file__), '..', '..', 'build', 'loc')
for i, lang in enumerate(LANGS):
    path = os.path.join(root, f'{lang}.xcloc', 'Localized Contents', f'{lang}.xliff')
    tree = ET.parse(path); filled = 0; missing = []
    for u in tree.getroot().iter(f'{{{NS}}}trans-unit'):
        src = u.find(f'{{{NS}}}source')
        if src is None or not (src.text or '').strip(): continue
        if src.text not in T: missing.append(src.text); continue
        tgt = u.find(f'{{{NS}}}target')
        if tgt is None:
            tgt = ET.Element(f'{{{NS}}}target'); u.insert(list(u).index(src) + 1, tgt)
        tgt.text = T[src.text][i]; tgt.set('state', 'translated'); filled += 1
    tree.write(path, encoding='UTF-8', xml_declaration=True)
    print(f'{lang}: {filled} filled, {len(set(missing))} left in English')
