# Safari+

Набор расширений для Safari на macOS: блокировка рекламы и трекеров, юзерскрипты и юзерстили, улучшения видео и музыки, исключения для сайтов и другие инструменты.

Safari+ — форк [wBlock](https://github.com/0xCUB3/wBlock) Александра Скулы, переработанный только под macOS. Распространяется под той же лицензией [GPL-3.0](LICENSE).

## Требования

- macOS 26 или новее, Mac на Apple Silicon.
- Safari 26 или новее.

## Установка

Скачайте `SafariPlus-X.Y.Z.dmg` из [последнего релиза](https://github.com/rtmo0/safari-plus/releases/latest), откройте его и перетащите `SafariPlus.app` на папку Applications.

Сборки подписаны сертификатом разработчика, но не нотаризованы, поэтому после загрузки macOS их блокирует. Снимите карантин командой в Терминале:

```sh
xattr -dr com.apple.quarantine /Applications/SafariPlus.app
```

То же делает «Снять карантин.command» в образе диска (если macOS не откроет и его, нажмите на нём правой кнопкой → «Открыть»). Там же лежит «Прочитай меня.txt» с этими шагами. Можно и без Терминала: «Системные настройки → Конфиденциальность и безопасность» → «Всё равно открыть».

Затем включите расширения Safari+ в Safari → Настройки → Расширения.

Дальше приложение обновляется само (Sparkle, раз в сутки или через «Safari+ → Проверить обновления…»).

## Что внутри

- **Блокировка**: пять блокировщиков контента («Safari+ Blocker 1–5», до 150 000 правил каждый) и правила Declarative Net Request. Движок фильтров на Rust (`Packages/filter-engine`) понимает синтаксис uBlock Origin, AdGuard и ABP.
- **Расширение Safari+**: скриплеты, косметическая фильтрация, юзерскрипты (GM API), UserCSS ([docs/USERSTYLES.md](docs/USERSTYLES.md)), Element Zapper, блокировка автовоспроизведения, regex-переадресации.
- **Видео**: Tube Cleaner и Player Cleaner включают нативный плеер Safari: картинка в картинке, фоновое воспроизведение, SponsorBlock.
- **Исключения для сайтов**: кнопка Safari+ в панели Safari и раздел «Исключения сайтов» в настройках.
- **Фоновое обновление фильтров**: агент launchd работает и при закрытом приложении.

Данные не собираются. Настройки можно сохранить в файл («Настройки → Резервная копия»).

## Сборка

Нужны Xcode 26+, [rustup](https://rustup.rs) и Node.js (для тестов и минификации скриптов расширения).

```sh
Packages/filter-engine/scripts/build-xcframework.sh   # движок фильтров (arm64)
open SafariPlus.xcodeproj                              # схема SafariPlus
```

Структура:

| Папка | Что это |
| --- | --- |
| `SafariPlus/` | Приложение (SwiftUI) |
| `SafariPlusCore/` | Общий фреймворк: хранение, загрузка фильтров, юзерскрипты, DNR |
| `SafariPlus Extension/` | Веб-расширение Safari. Ресурсы JS собираются из `extension-src/` скриптом `scripts/minify-extension-js.sh` |
| `Blocker */` | Пять блокировщиков контента |
| `FilterUpdate*/` | Фоновое обновление фильтров (агент, XPC, login item) |
| `Packages/filter-engine/` | Движок фильтров на Rust |

Тесты:

```sh
scripts/run-ci-tests.sh --javascript
SAFARIPLUS_UNSIGNED=1 SAFARIPLUS_DERIVED_DATA=<DerivedData> scripts/run-ci-tests.sh --native
```

## Релиз

```sh
scripts/release.sh 1.0.1             # собрать, подписать, опубликовать релиз на GitHub
scripts/release.sh 1.0.1 --dry-run   # только собрать и подписать
```

Скрипт подписывает приложение сертификатом Apple Development (команда `9RPGMR27AY`), подписывает архив ключом Sparkle EdDSA из связки ключей (`safari-plus`), создаёт `appcast.xml`, собирает образ диска `SafariPlus-X.Y.Z.dmg` для ручной установки (`scripts/make-dmg.sh`) и выкладывает всё в релиз. Установленные копии берут обновления из `releases/latest/download/appcast.xml`.

Резервная копия ключа Sparkle: `build/sparkle/bin/generate_keys --account safari-plus -x safari-plus-sparkle.key`. Храните её вне репозитория: без ключа выпустить обновление для уже установленных копий будет нельзя.

## Благодарности

Safari+ основан на [wBlock](https://github.com/0xCUB3/wBlock) (GPL-3.0) и его участниках. Списки фильтров и скриплеты взяты из [uBlock Origin](https://github.com/gorhill/uBlock), [EasyList](https://easylist.to/) и [AdGuard](https://github.com/AdguardTeam). Данные SponsorBlock и DeArrow предоставляет [Ajay Ramachandran](https://sponsor.ajay.app/) по лицензии CC BY-NC-SA 4.0.
