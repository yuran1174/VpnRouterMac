#!/bin/bash
set -e
cd "$(dirname "$0")"

if ! xcode-select -p >/dev/null 2>&1; then
    echo "Не установлены инструменты командной строки Xcode (Command Line Tools)."
    echo "Установи командой: xcode-select --install"
    exit 1
fi

swift build -c release

echo ""
echo "Готово. Бинарник: .build/release/VpnRouterMac"
echo "Чтобы получить .app и запускать двойным кликом — выполни: ./package_app.sh"
