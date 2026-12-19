#!/bin/bash
# Build the checked-out project with local signing and update a single connected iPhone.
set -euo pipefail
cd "$(dirname "$0")"
project=Luma.xcodeproj

fallback() {
    echo "$1" >&2
    echo "Выберите в Xcode свою Team и iPhone, затем нажмите ⌘R. Сохраните прежний Bundle Identifier." >&2
    open "$project"
    exit 1
}

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
# Read local settings only. Do not edit the existing checkout or expose signing data.
read_setting() {
    tr ';' '\n' < "$1" | sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"?([A-Za-z0-9._-]+)\"?[[:space:]]*$/\\1/p" | sed -n '1p'
}
team=""
bundle=""
for path in "$PWD" "$HOME/Desktop/Luma-02" "$HOME/Desktop/podsvetochka" "$HOME/Downloads/Luma" "$HOME/Desktop/Luma"; do
    file="$path/$project/project.pbxproj"
    [[ -f "$file" ]] || continue
    team=$(read_setting "$file" DEVELOPMENT_TEAM)
    bundle=$(read_setting "$file" PRODUCT_BUNDLE_IDENTIFIER)
    if [[ -n "$team" && -n "$bundle" ]]; then break; fi
done
[[ -n "$team" && -n "$bundle" ]] || fallback "Не нашёл прежние настройки подписи Luma."

echo "Ищу подключённый iPhone…"
device=$(xcrun xcdevice list --timeout 5 | xcrun swift -e '
import Foundation
struct Device: Decodable {
    let simulator: Bool
    let available: Bool
    let identifier: String
    let modelCode: String?
}
let input = FileHandle.standardInput.readDataToEndOfFile()
let list = try JSONDecoder().decode([Device].self, from: input)
let phones = list.filter { !$0.simulator && $0.available && ($0.modelCode?.hasPrefix("iPhone") == true) }
if phones.count == 1 { print(phones[0].identifier) }
') || fallback "Не удалось получить список устройств."
[[ -n "$device" ]] || fallback "Подключите один разблокированный iPhone к Mac."

echo "Собираю Luma…"
build="$PWD/build/Phone"
xcrun xcodebuild -quiet -project "$project" -scheme Luma -configuration Debug \
    -destination "platform=iOS,id=$device" -derivedDataPath "$build" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" PRODUCT_BUNDLE_IDENTIFIER="$bundle" build \
    || fallback "Xcode не смог собрать или подписать приложение."
app="$build/Build/Products/Debug-iphoneos/Luma.app"
icon=$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw "$app/Info.plist") \
    || fallback "Не удалось проверить иконку приложения."
[[ "$icon" == AppIcon && -s "$app/Assets.car" ]] || fallback "В сборке не найден каталог AppIcon."
echo "Иконка AppIcon найдена. Устанавливаю Luma…"
xcrun devicectl device install app --device "$device" "$app" \
    || fallback "Установка через devicectl не удалась. Для iOS 16 используйте Xcode."
xcrun devicectl device process launch --device "$device" --terminate-existing "$bundle" \
    || echo "Приложение установлено. Откройте Luma на iPhone."
