#!/usr/bin/env bash
# Windows ve Android klasörlerini üretir ve Pusula Köprü ayarlarını uygular.
# Kullanım (proje kökünde): bash scripts/platform_hazirla.sh windows,android
set -euo pipefail

PLATFORMS="${1:-windows,android}"

flutter create --platforms="$PLATFORMS" --org dev.oalabs --project-name pusula_kopru .
rm -f test/widget_test.dart

MAIN=windows/runner/main.cpp
if [[ -f "$MAIN" ]]; then
  # Pencere başlığı ve açılış boyutu
  sed -i 's/window.Create(L"pusula_kopru"/window.Create(L"Pusula K\\u00F6pr\\u00FC"/' "$MAIN"
  sed -i 's/Win32Window::Size size(1280, 720);/Win32Window::Size size(1240, 820);/' "$MAIN"
  grep -q 'u00F6pr' "$MAIN" || { echo "::error::main.cpp pencere başlığı değiştirilemedi"; exit 1; }
fi

if [[ -f windows/runner/Runner.rc ]]; then
  sed -i 's/VALUE "CompanyName", "dev.oalabs"/VALUE "CompanyName", "OA Labs"/' windows/runner/Runner.rc
  sed -i 's/VALUE "FileDescription", "pusula_kopru"/VALUE "FileDescription", "Pusula Köprü"/' windows/runner/Runner.rc
  sed -i 's/VALUE "ProductName", "pusula_kopru"/VALUE "ProductName", "Pusula Köprü"/' windows/runner/Runner.rc
fi

# Linux: pencere başlığı
if [[ -f linux/runner/my_application.cc ]]; then
  sed -i 's/gtk_header_bar_set_title(header_bar, "pusula_kopru")/gtk_header_bar_set_title(header_bar, "Pusula Köprü")/' linux/runner/my_application.cc
  sed -i 's/gtk_window_set_title(window, "pusula_kopru")/gtk_window_set_title(window, "Pusula Köprü")/' linux/runner/my_application.cc
  sed -i 's/gtk_window_set_default_size(window, 1280, 720)/gtk_window_set_default_size(window, 1240, 820)/' linux/runner/my_application.cc
fi

# macOS: uygulama adı; App Store dışı dağıtım: kum havuzu kapalı (İndirilenler'e yazma, oturum açılışı),
# ağ sunucusu/istemcisi açık
if [[ -d macos/Runner ]]; then
  # Dosya adı ASCII (imzalama Türkçe karakterli adda düşüyor); görünen ad Info.plist'te
  sed -i.bak 's/^PRODUCT_NAME = .*/PRODUCT_NAME = Pusula Kopru/' macos/Runner/Configs/AppInfo.xcconfig
  plutil -replace CFBundleDisplayName -string "Pusula Köprü" macos/Runner/Info.plist 2>/dev/null \
    || plutil -insert CFBundleDisplayName -string "Pusula Köprü" macos/Runner/Info.plist
  sed -i.bak 's/^PRODUCT_BUNDLE_IDENTIFIER = .*/PRODUCT_BUNDLE_IDENTIFIER = dev.oalabs.pusulaKopru/' macos/Runner/Configs/AppInfo.xcconfig
  for f in macos/Runner/DebugProfile.entitlements macos/Runner/Release.entitlements; do
    cat > "$f" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<false/>
	<key>com.apple.security.network.client</key>
	<true/>
	<key>com.apple.security.network.server</key>
	<true/>
</dict>
</plist>
PLIST
  done
  rm -f macos/Runner/Configs/AppInfo.xcconfig.bak
fi

if [[ -f android/app/src/main/AndroidManifest.xml ]]; then
  python3 scripts/android_ayarla.py
fi

echo "Platform ayarları uygulandı: $PLATFORMS"
