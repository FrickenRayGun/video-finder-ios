# Video Finder iOS — Project Context for Gemini CLI

## Repository & Sync
- **iOS Repo (this folder):** `C:\Users\nblum\AppData\Local\Temp\video-finder-ios` (`https://github.com/FrickenRayGun/video-finder-ios`, branch `main`)
  - Main source: `Sources\App.swift`
  - CI IPA build: `.github\workflows\build-ipa.yml`
- **Web + Python Sibling Repo:** `C:\Users\nblum\AppData\Local\WinMediaRuntime` (`https://github.com/FrickenRayGun/video-finder`, branch `main`)

## Rules & Verification
- Keep loaders (`mainFullBleedVariants` = 13 Main Animations), `startMuted`, `vf_boot_pref_raw` / `vf_boot_favs_csv`, `VFThrottledAnimationTimeline(fps: 30.0)`, and `URLCache.shared` (`64 MB` / `256 MB`) in sync with `Video Finder.html`.
- Verify Swift delimiter balance before committing:
  `& 'C:\Users\nblum\AppData\Local\WinMediaRuntime\VideoScan\.venv-x64\Scripts\python.exe' -c "s=open(r'Sources\App.swift',encoding='utf-8').read(); print('braces:',s.count('{')-s.count('}'),'parens:',s.count('(')-s.count(')'),'brackets:',s.count('[')-s.count(']'))"`
