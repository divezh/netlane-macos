# Сторонние компоненты Netlane

Netlane распространяется по лицензии MIT (`LICENSE`). В клиент входит сторонний компонент; его лицензия указана ниже.

## TrustTunnel Client

Движок `Netlane.app/Contents/Resources/engine/trusttunnel_client` — TrustTunnel Client 1.3.0, Copyright AdGuard Software Limited, лицензия Apache License 2.0. Собран из исходников (коммит 232f151ea9864849a422666f1ce73ddc1bb4de3a) с изменениями Netlane: патчи и сценарий сборки — в каталоге `engine` этого репозитория.

- https://github.com/TrustTunnel/TrustTunnelClient
- Полный текст лицензии: `Contents/Resources/engine/LICENSE.txt` в собранном приложении.
- iPhone: тот же движок в `VpnClientFramework.framework`, патчи — `ios/engine` и `engine/upstream` (0001, 0003, 0008); текст лицензии — в приложении, «Настройки» → «Лицензии».
