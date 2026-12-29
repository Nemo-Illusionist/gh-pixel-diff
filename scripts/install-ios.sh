#!/usr/bin/env bash
# Собирает, подписывает и ставит расширение на подключённый iPhone или iPad.
#
# Отдельный скрипт нужен по тем же причинам, что и на маке, плюс одна своя:
# бесплатная учётная запись подписывает на семь дней, и переставлять
# приходится часто — команды собирать заново каждый раз не хочется.
#
# Без имени ставит на все спаренные устройства сразу; с именем — только на
# то, чьё имя названо: scripts/install-ios.sh iPhone
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$ROOT/build/safari/GitHub Pixel Diff/GitHub Pixel Diff.xcodeproj"
DERIVED="$ROOT/build/ios-device"
WANTED="${1:-}"
BUNDLE="io.github.nemoillusionist.ghpixeldiff"
# Сколько суток должно оставаться профилю, чтобы собирать с ним, а не с новым.
RENEW_DAYS="${GHPD_RENEW_DAYS:-3}"

# Поле профиля. Читаем через openssl, а не «security cms»: тому нужна связка
# ключей, а из launchd она открыта не всегда.
profile_field() {
  openssl smime -inform der -verify -noverify -in "$1" 2>/dev/null |
    plutil -extract "$2" raw - 2>/dev/null
}

# Когда истекает профиль, в секундах; не прочёлся — ноль, то есть «уже истёк».
expires_at() {
  local when
  when=$(profile_field "$1" ExpirationDate) &&
    date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$when" +%s 2>/dev/null || echo 0
}

IDENTITY="${CODE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
  echo "Нужен сертификат для подписи: добавьте Apple ID в Xcode → Settings → Accounts" >&2
  exit 1
fi
TEAM="${DEVELOPMENT_TEAM:-$(security find-certificate -c "$IDENTITY" -p |
  openssl x509 -noout -subject | sed -n 's/.*OU=\([^,]*\).*/\1/p')}"

# Список устройств читает отдельный скрипт: его же читает ежедневное задание.
DEVICES=$("$ROOT/scripts/ios-devices.sh" "$WANTED")

if [ -z "$DEVICES" ]; then
  echo "Не вижу подключённых устройств${WANTED:+ по имени «$WANTED»}." >&2
  echo "Устройство должно быть разблокировано и спарено; по кабелю надёжнее, чем по Wi-Fi." >&2
  exit 1
fi

"$ROOT/scripts/build-safari.sh" >/dev/null

echo "Подпись: $IDENTITY (команда $TEAM)"
build() {
  xcodebuild -project "$PROJECT" \
    -scheme "GitHub Pixel Diff (iOS)" \
    -configuration Release \
    -destination generic/platform=iOS \
    -derivedDataPath "$DERIVED" \
    DEVELOPMENT_TEAM="$TEAM" \
    -allowProvisioningUpdates \
    build >/dev/null
}

# Семь дней идут с выпуска профиля, а не с установки, и Xcode берёт прежний
# профиль, пока тот не истёк: поставленное сегодня может умереть через три
# часа. Поэтому доживающий профиль убираем из-под руки — тогда Xcode выпустит
# новый. Именно убираем, а не удаляем: не выйдет выпустить — вернём.
ASIDE=$(mktemp -d)
trap 'rm -rf "$ASIDE"' EXIT
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
RENEW_BEFORE=$(( $(date +%s) + RENEW_DAYS * 86400 ))
for profile in "$PROFILES"/*.mobileprovision; do
  [ -f "$profile" ] || continue
  APP_ID=$(profile_field "$profile" Entitlements.application-identifier) || continue
  case "$APP_ID" in
    "$TEAM.$BUNDLE" | "$TEAM.$BUNDLE.Extension") ;;
    *) continue ;;
  esac
  [ "$(expires_at "$profile")" -gt "$RENEW_BEFORE" ] || mv "$profile" "$ASIDE/"
done

if [ -z "$(ls -A "$ASIDE")" ]; then
  build
else
  echo "Профиль истекает или истёк — выпускаем новый."
  if ! build; then
    echo "Новый профиль выпустить не вышло — пробуем с прежним." >&2
    mv "$ASIDE"/*.mobileprovision "$PROFILES/"
    build
  fi
fi

APP="$DERIVED/Build/Products/Release-iphoneos/GitHub Pixel Diff.app"
# Из чего собрано. Не из репозитория — ставим и так, просто без отметки.
COMMIT=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo -)

# До какого времени сборка будет запускаться: у приложения и у расширения
# профили свои, считаем по тому, что истечёт раньше.
EXPIRES=""
for profile in "$APP/embedded.mobileprovision" "$APP"/PlugIns/*.appex/embedded.mobileprovision; do
  WHEN=$(expires_at "$profile")
  if [ -z "$EXPIRES" ] || [ "$WHEN" -lt "$EXPIRES" ]; then EXPIRES=$WHEN; fi
done
echo "Подписи хватит до $(date -r "$EXPIRES" '+%Y-%m-%d %H:%M')"

# Одно устройство не должно утаскивать за собой остальные: заперт телефон —
# это повод не ставить на телефон, а не повод бросить планшет.
FAILED=0
while IFS=$'\t' read -r id name; do
  echo
  echo "→ $name"
  if ERROR=$(xcrun devicectl device install app --device "$id" "$APP" 2>&1 >/dev/null); then
    echo "  поставлено"
    # Кто, до какого времени и что получил — чтобы ежедневное задание не пересобирало то,
    # что и так свежее некуда, но и не ждало неделю с новой версией в руках.
    # Пишем, только если нас об этом попросили.
    [ -z "${GHPD_STATE:-}" ] ||
      printf '%s\t%s\t%s\n' "$id" "$EXPIRES" "$COMMIT" >> "$GHPD_STATE"
  else
    FAILED=1
    # Из простыни Apple вытаскиваем ту строку, по которой понятно, что делать.
    # Незнакомая ошибка — grep пуст, и без «|| true» скрипт обрывался бы здесь,
    # не назвав причины и не дойдя до остальных устройств.
    WHY=$(printf '%s\n' "$ERROR" | grep -oE "The device is currently locked|was still locked|not paired|unavailable" | head -1 || true)
    case "$WHY" in
      *locked*) echo "  не вышло: устройство заперто — разблокируйте и повторите" ;;
      *paired*) echo "  не вышло: устройство не спарено с этим маком" ;;
      *) echo "  не вышло:"; printf '%s\n' "$ERROR" | sed -n '1,3p' | sed 's/^/    /' ;;
    esac
  fi
done <<< "$DEVICES"

echo
echo "Осталось вручную на каждом: Настройки → Приложения → Safari → Расширения → включить."
[ "$FAILED" = 0 ] || echo "Часть устройств осталась без обновления — см. выше."
exit "$FAILED"
