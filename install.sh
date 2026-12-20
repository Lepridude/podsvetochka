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
for path in "$PWD" "$HOME/Desktop/Luma-032" "$HOME/Desktop/Luma-031" "$HOME/Desktop/Luma-030" "$HOME/Desktop/podsvetochka" "$HOME/Desktop/Luma-02" "$HOME/Downloads/Luma" "$HOME/Desktop/Luma"; do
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
    let simulator, available: Bool?
    let identifier, modelCode, modelName: String?
}
let input = FileHandle.standardInput.readDataToEndOfFile()
let list = try JSONDecoder().decode([Device].self, from: input)
let phones = Set(list.compactMap { device -> String? in
    guard device.simulator == false, device.available == true,
          (device.modelCode ?? device.modelName ?? "").hasPrefix("iPhone") else { return nil }
    return device.identifier
})
if phones.count == 1, let id = phones.first { print(id) }
') || fallback "Не удалось получить список устройств."
[[ -n "$device" ]] || fallback "Подключите один разблокированный iPhone к Mac."

echo "Собираю Luma 0.3.3…"
build="$PWD/build/Phone-033"
xcrun xcodebuild -quiet -project "$project" -scheme Luma -configuration Debug \
    -destination "platform=iOS,id=$device" -derivedDataPath "$build" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" PRODUCT_BUNDLE_IDENTIFIER="$bundle" build \
    || fallback "Xcode не смог собрать или подписать приложение."
app="$build/Build/Products/Debug-iphoneos/Luma.app"
plist() { plutil -extract "$1" raw "$app/Info.plist"; }
version=$(plist CFBundleShortVersionString) || fallback "Не удалось прочитать версию сборки."
[[ "$version" == 0.3.3 && "$(plist CFBundleVersion)" == 7 && "$(plist CFBundleIdentifier)" == "$bundle" ]] \
    || fallback "Не совпала версия или идентификатор приложения."
[[ "$(plist CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName)" == AppIcon && -s "$app/Assets.car" ]] \
    || fallback "В сборке не найден каталог AppIcon."
[[ "$(plist UILaunchStoryboardName)" == LaunchScreen && -d "$app/LaunchScreen.storyboardc" ]] \
    || fallback "В сборке нет экрана запуска с лампочкой."
echo "Проверены версия $version, иконка и экран запуска. Устанавливаю на iPhone…"
xcrun devicectl device install app --device "$device" "$app" \
    || fallback "Установка через devicectl не удалась. Для iOS 16 используйте Xcode."

# Read back the installed app, without retaining an inventory of other applications.
report="$build/installed-$$.json"
trap 'unlink "$report" 2>/dev/null || true' EXIT
if xcrun devicectl device info apps --device "$device" --bundle-id "$bundle" --json-output "$report" >/dev/null 2>&1 &&
   installed=$(BUNDLE="$bundle" xcrun swift -e '
import Foundation
struct Report: Decodable {
    struct Result: Decodable {
        struct App: Decodable { let bundleIdentifier: String; let version: String? }
        let apps: [App]
    }
    let result: Result
}
let data = FileHandle.standardInput.readDataToEndOfFile()
let report = try JSONDecoder().decode(Report.self, from: data)
let id = ProcessInfo.processInfo.environment["BUNDLE"]
if let match = report.result.apps.first(where: { $0.bundleIdentifier == id }), let version = match.version {
    print(version)
}
' < "$report" 2>/dev/null) && [[ -n "$installed" ]]; then
    [[ "$installed" == "$version" ]] || fallback "iPhone сообщает о другой версии: $installed."
    echo "iPhone подтвердил установку Luma $version."
else
    echo "Установка завершена. Проверьте версию $version в разделе «Журнал Bluetooth»."
fi
xcrun devicectl device process launch --device "$device" --terminate-existing "$bundle" \
    || echo "Откройте Luma на iPhone."
