# Translations

The app's strings live in String Catalogs (`Resources/*.xcstrings`,
`Extensions/BassJumpControls/*.xcstrings`). To add or update languages:

1. `xcodebuild -exportLocalizations -project BassJump.xcodeproj -localizationPath build/loc -exportLanguage es -exportLanguage fr -exportLanguage de -exportLanguage ja`
2. Add any new English strings to `translations.py` (source → es, fr, de, ja; keep every `%@`, `%lld`, `${…}`).
3. Fill the exported XLIFFs: `python3 tools/l10n/fill.py`
4. `xcodebuild -importLocalizations -project BassJump.xcodeproj -localizationPath build/loc/<lang>.xcloc` for each language.
