#!/bin/zsh
# Build K7 Battery and install it to ~/Applications.
# --no-install only builds build/K7Battery.app (used for release zips).
set -e
cd "$(dirname "$0")"
APP=build/K7Battery.app
rm -rf build
mkdir -p $APP/Contents/MacOS
xcrun swiftc -O -o $APP/Contents/MacOS/K7Battery Sources/main.swift \
  -framework AppKit -framework IOKit -framework IOBluetooth -framework ServiceManagement -framework UserNotifications
cp Info.plist $APP/Contents/
codesign --force -s - $APP
[[ $1 == --no-install ]] && { echo "Built $APP"; exit 0; }
mkdir -p ~/Applications
pkill -x K7Battery || true
rm -rf ~/Applications/K7Battery.app
cp -R $APP ~/Applications/
echo "Installed ~/Applications/K7Battery.app"
