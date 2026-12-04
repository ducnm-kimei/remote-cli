#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
app_dir="$(cd -- "$tool_dir/.." && pwd)"
repo_dir="$(cd -- "$app_dir/.." && pwd)"
source_png="$repo_dir/docs/design/logo/app-icon-1024.png"

if [[ ! -f "$source_png" ]]; then
  printf 'Icon source not found: %s\n' "$source_png" >&2
  exit 1
fi

resize_icon() {
  local target="$1"
  local pixels="$2"

  sips -z "$pixels" "$pixels" "$source_png" --out "$target" >/dev/null
}

ios_icon_dir="$app_dir/ios/Runner/Assets.xcassets/AppIcon.appiconset"
ios_icons=(
  'Icon-App-20x20@2x.png:40'
  'Icon-App-20x20@3x.png:60'
  'Icon-App-29x29@1x.png:29'
  'Icon-App-29x29@2x.png:58'
  'Icon-App-29x29@3x.png:87'
  'Icon-App-40x40@2x.png:80'
  'Icon-App-40x40@3x.png:120'
  'Icon-App-60x60@2x.png:120'
  'Icon-App-60x60@3x.png:180'
  'Icon-App-20x20@1x.png:20'
  'Icon-App-40x40@1x.png:40'
  'Icon-App-76x76@1x.png:76'
  'Icon-App-76x76@2x.png:152'
  'Icon-App-83.5x83.5@2x.png:167'
  'Icon-App-1024x1024@1x.png:1024'
)

for icon in "${ios_icons[@]}"; do
  IFS=: read -r filename pixels <<<"$icon"
  resize_icon "$ios_icon_dir/$filename" "$pixels"
done

launch_image_dir="$app_dir/ios/Runner/Assets.xcassets/LaunchImage.imageset"
resize_icon "$launch_image_dir/LaunchImage.png" 168
resize_icon "$launch_image_dir/LaunchImage@2x.png" 336
resize_icon "$launch_image_dir/LaunchImage@3x.png" 504

android_res_dir="$app_dir/android/app/src/main/res"
if [[ -d "$android_res_dir" ]]; then
  android_icons=(
    'mipmap-mdpi:48'
    'mipmap-hdpi:72'
    'mipmap-xhdpi:96'
    'mipmap-xxhdpi:144'
    'mipmap-xxxhdpi:192'
  )
  for icon in "${android_icons[@]}"; do
    IFS=: read -r density pixels <<<"$icon"
    target="$android_res_dir/$density/ic_launcher.png"
    if [[ -f "$target" ]]; then
      resize_icon "$target" "$pixels"
    fi
  done
fi

printf 'Icons generated from %s\n' "$source_png"
