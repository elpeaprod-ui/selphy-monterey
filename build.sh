#!/bin/bash
# Compile SELPHY Monterey sur un Mac de GitHub.
set -euo pipefail

if [ "${1:-}" != build ]; then
  if bash "$0" build 2>&1 | tee journal.txt; then exit 0; fi
  # En cas d'échec, le journal est déposé sur la branche "journal".
  git switch -q --orphan journal
  git add -f journal.txt
  git -c user.name=build -c user.email=build@localhost commit -qm journal
  git push -qf origin journal
  exit 1
fi

git clone -q https://github.com/mik12358/selphyC1500print up
git -C up checkout -q 90b7a4abb6268f034575daf21292d1620010ce3d
git clone -q https://github.com/nothings/stb stb
git -C stb checkout -q 21866938dc8288aec83f31bb02e655a0d3847cd7

R=up/Sources
APP="out/SELPHY Monterey.app"
mkdir -p obj "$APP/Contents/MacOS" "$APP/Contents/Resources"

for arch in x86_64 arm64; do
  clang -arch $arch -mmacosx-version-min=12.0 -O2 -DHasTHREADS=1 -DHAVE_GMTIME_R=1 \
    -I$R/CLittleCMS/include -I$R/CLittleCMS/src -I$R/SELPHYColorCore/include -Istb \
    selphy_raster.c $R/SELPHYColorCore/selphy_color_core.c $R/CLittleCMS/src/*.c -o obj/raster-$arch
  xcrun swiftc -swift-version 5 -parse-as-library -O -target $arch-apple-macos12.0 App.swift -o obj/app-$arch
done

lipo -create obj/app-x86_64 obj/app-arm64 -output "$APP/Contents/MacOS/SELPHYMonterey"
lipo -create obj/raster-x86_64 obj/raster-arm64 -output "$APP/Contents/Resources/selphy-raster"
cp Info.plist "$APP/Contents/Info.plist"
cp up/Packaging/AppIcon.icns "$APP/Contents/Resources/"
cp up/LICENSE "$APP/Contents/Resources/LICENSE-selphyC1500print.txt"
cp $R/CLittleCMS/LICENSE "$APP/Contents/Resources/LICENSE-LittleCMS.txt"
codesign --force --deep --sign - "$APP"
ditto -c -k --keepParent "$APP" SELPHY-Monterey.zip
gh release create "v$GITHUB_RUN_NUMBER" SELPHY-Monterey.zip --title "SELPHY Monterey" --notes "Application pour macOS 12."
