# Воспроизводимость зависимостей iOS

Основные точки входа: `AxrTube.xcworkspace` (схема `iPocketTube`) для приложения и `AxrTube/Package.swift` для `swift test`. Для каждой точки входа есть свой `Package.resolved`. CI проверяет, что наборы закреплённых пакетов совпадают. Не выполняйте `swift package update` для устранения сетевой ошибки.

| Пакет | Проверенная версия | Ревизия |
| --- | --- | --- |
| [FluidAudio](https://github.com/FluidInference/FluidAudio) | 0.15.5 | `19600a485baa4998812e4654b70d2bab8f2c9949` |
| [Microsoft ONNX Runtime SwiftPM](https://github.com/microsoft/onnxruntime-swift-package-manager) | 1.24.2 | `b7fb7f7dea8a2469e6335d95a61b8f36d0dc83b2` |

По проверке 20 декабря 2026 года официальный репозиторий Swift-обвязки Microsoft недоступен по Git (Repository not found) и по публичному GitHub API (404), хотя основной [репозиторий ONNX Runtime, релиз v1.24.2](https://github.com/microsoft/onnxruntime/releases/tag/v1.24.2) и FluidAudio доступны. В основном репозитории у этого тега нет корневого `Package.swift` или релизного архива Apple XCFramework. Подменять им URL Swift-обвязки нельзя. Оба URL `download.onnxruntime.ai` в закреплённом манифесте также не прошли проверку имени TLS-сертификата на тестовой машине. Версии не обновлялись, распознавание и синтез речи не отключались. Сборка на новом Mac без ранее загруженных зависимостей **не подтверждена**.

Контрольный `swift package resolve` в отдельном мини-пакете, содержащем только официальный ONNX 1.24.2, с пустыми собственными каталогами кэша и без глобального кэша Git-репозиториев, завершился с кодом 1: `Failed to clone repository … Repository not found`. Это проверка разрешения зависимости, не сборка приложения. Рабочие кэши при этом не очищались и не использовались.

Контрольные суммы архивов **из манифеста Microsoft на указанной ревизии**:

| Архив | SHA-256 |
| --- | --- |
| `pod-archive-onnxruntime-c-1.24.2.zip` | `f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54` |
| `pod-archive-onnxruntime-extensions-c-0.13.0.zip` | `346522d1171d4c99cb0908fa8e4e9330a4a6aad39cd83ce36eb654437b33e6b5` |

SwiftPM проверяет архивы при первичной загрузке. `swift package compute-checksum <официальный-архив.zip>` позволяет проверить уже имеющийся оригинальный ZIP. Запись суммы в `workspace-state.json` и успешная компиляция из распакованного кэша не заменяют повторной проверки ZIP. Не перепаковывайте каталоги `xcframework` для такой проверки, не отключайте TLS и не скачивайте архивы со случайных зеркал.

Проверены и другие официальные источники. Дерево `objectivec` в кэшированном Swift-пакете совпало с [деревом исходников основного релиза Microsoft v1.24.2](https://github.com/microsoft/onnxruntime/tree/v1.24.2/objectivec) по всем 25 записям верхнего уровня, включая Git-идентификаторы вложенных деревьев. В [NuGet Microsoft.ML.OnnxRuntime 1.24.2](https://www.nuget.org/packages/Microsoft.ML.OnnxRuntime/1.24.2) и [Extensions 0.13.0](https://www.nuget.org/packages/Microsoft.ML.OnnxRuntime.Extensions/0.13.0) действительно есть iOS-архивы. Однако сравнение самих двоичных файлов для iPhone и симулятора выявило отличия от закреплённого Swift-пакета. Эти архивы не подставляются в сборку.

Если официальная раздача снова доступна, из корня чистого клона с соответствующей Xcode:

```sh
swift package --package-path AxrTube --force-resolved-versions resolve
xcodebuild -resolvePackageDependencies -workspace AxrTube.xcworkspace \
  -scheme iPocketTube -onlyUsePackageVersionsFromResolvedFile
```

Если проверяете уже рабочий локальный кэш, **не очищайте его**. У `swift test` можно явно указать `--scratch-path <проверенный-каталог-SwiftPM>`; у `xcodebuild` есть `-clonedSourcePackagesDirPath <проверенный-каталог-SourcePackages>` и `-skipPackageUpdates`. Для обеих команд сохраняйте ограничение по `Package.resolved`. Проверку холодной сборки проводите отдельно от него: нужен чистый независимый кэш и доступность обоих официальных архивов. `-skipPackageUpdates` не создаёт недостающие источники и бинарники.
