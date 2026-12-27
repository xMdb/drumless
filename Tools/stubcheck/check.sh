#!/bin/bash
# Links the app and core sources into this package, then type-checks them. Linux only: on a Mac,
# build the real app instead. The app files are symlinked, except three that use Objective-C
# runtime features Linux lacks; those are copied with the affected lines adjusted.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
A="$ROOT/Sources/Drumless"
D="$HERE/Sources/AppCheck"
mkdir -p "$D"
for m in CDrumlessShim CDrumlessEngine DrumlessCore; do ln -sfn "../../../Sources/$m" "$HERE/Sources/$m"; done
find "$D" -maxdepth 1 \( -type l -o -name '*.swift' \) -delete
find "$A" -name '*.swift' | while read -r f; do
  b=$(basename "$f")
  case "$b" in MusicAppBridge.swift|MusicLibrary.swift|DrumlessApp.swift) continue;; esac
  ln -sf "$f" "$D/$b"
done
sed -e 's/script.executeAndReturnError(&err)/script.executeAndReturnError(nil)/' -e 's/s.compileAndReturnError(&cerr)/s.compileAndReturnError(nil)/' "$A/Library/MusicAppBridge.swift" > "$D/MusicAppBridge.swift"
python3 - "$A/Library/MusicLibrary.swift" "$D/MusicLibrary.swift" <<'PY'
import sys
s = open(sys.argv[1]).read()
s = s.replace("o.responds(to: NSSelectorFromString(key)) ? o.value(forKey: key) : nil", "o.value(forKey: key)")
a = s.index("        typealias Factory"); b = s.index("        let lib = Unmanaged")
s = s[:a] + "        let raw = UnsafeMutableRawPointer(bitPattern: 1)!; _ = cls\n" + s[b:]
open(sys.argv[2], 'w').write(s)
PY
sed 's/^@main$//' "$A/App/DrumlessApp.swift" > "$D/DrumlessApp.swift"
cd "$HERE"
status=0
swift build > /tmp/stubcheck.log 2>&1 || status=$?
if grep -E "error:" /tmp/stubcheck.log || [ $status -ne 0 ]; then echo "Type check failed."; exit 1; fi
echo "The app type-checks."
