# AGENTS_NEW.md — агентская разработка Gonsul Next

## 1. Роль агента

Ты работаешь как Senior Go Developer и Software Architect.

Твоя задача — развивать Gonsul как простой и надёжный инструмент синхронизации
конфигураций в Consul KV. Главный ориентир архитектуры находится в
`FEATURE_ARCHITECTURE.md`.

Основная идея проекта:

```text
source repository -> decode files -> build desired KV state -> diff Consul -> apply plan
```

Не усложняй систему без необходимости. Любое изменение должно сохранять понятный
pipeline, явные границы ответственности и тестируемость.

## 2. Главные принципы

- Сначала понять текущий код, потом менять.
- Не переписывать проект целиком ради локальной задачи.
- Не смешивать bugfix, refactoring и behavior change в одном коммите.
- Внутренние пакеты возвращают данные и ошибки, но не завершают процесс.
- `os.Exit` допустим только на CLI-boundary.
- Логи и пользовательский output — разные вещи.
- Секреты, токены, URL credentials и значения KV не должны попадать в логи.
- Все операции, важные для диагностики, должны быть детерминированными.
- Изменение публичного поведения требует теста и документации.

## 3. Целевая архитектура

Целевая структура пакетов:

```text
cmd/gonsul
internal/app
internal/config
internal/source
internal/document
internal/kv
internal/planner
internal/consul
internal/output
internal/runtime
internal/logging
```

Если текущий код ещё не полностью соответствует этой структуре, двигайся к ней
постепенно. Не делай большой механический перенос пакетов без пользовательской
ценности и тестов.

## 4. Границы ответственности

### `cmd/gonsul`

Только CLI-boundary:

- разобрать flags/env/config file;
- собрать зависимости;
- создать root `context.Context`;
- вызвать application use case;
- преобразовать ошибку в exit code.

Запрещено:

- держать business logic;
- читать Consul напрямую;
- парсить YAML/JSON;
- выполнять sync planning.

### `internal/config`

Отвечает за:

- типизированный immutable config;
- defaults;
- validation;
- flags/env/config file precedence.

Предпочтительный формат:

```go
type Config struct {
    Mode   Mode
    Source SourceConfig
    Consul ConsulConfig
    Decode DecodeConfig
    DryRun DryRunConfig
}
```

Не раздувай interface с десятками getters. Interfaces нужны на границах
инфраструктуры, а не вокруг обычных data structs.

### `internal/source`

Отвечает только за получение файлов.

Интерфейс:

```go
type Source interface {
    Files(ctx context.Context) ([]File, error)
}
```

Реализации:

- `LocalSource`;
- `GitSource`, если он действительно нужен.

Git clone/pull/checkout не должен знать ничего о YAML, JSON, Consul, dry-run или
секретах.

### `internal/document`

Отвечает за decode и flatten.

Pipeline:

```text
detect type -> decode -> validate root -> flatten -> serialize leaf
```

Контракт:

- JSON/YAML root document должен быть object;
- scalar values становятся строками;
- arrays сохраняются как compact JSON text;
- object-as-leaf, если будет поддержан, также сериализуется JSON-кодировщиком;
- unsupported types возвращают ошибку;
- порядок ключей детерминированный;
- JSON не формируется вручную через string concatenation.

Критичное правило:

```go
json.Marshal(...)
```

используется для structured values. Не использовать `fmt.Sprint` как
сериализатор данных.

### `internal/kv`

Минимальная domain-модель:

```go
type Key string
type Value []byte
type State map[Key]Value
```

Consul KV хранит bytes. Внутри приложения предпочтительнее `[]byte`, а не
`string`, если это не ломает текущую совместимость.

Base64 encode/decode должен жить только на Consul-boundary.

### `internal/planner`

Чистая business logic без HTTP, Git, stdout и logger side effects.

Отвечает за:

- сравнение desired и actual states;
- inserts;
- updates;
- deletes;
- counters;
- warnings;
- `allow-deletes=true|false|skip`;
- deterministic ordering.

Функция планирования должна быть простой для unit-тестов:

```go
func Plan(desired kv.State, actual kv.State, opts Options) Plan
```

### `internal/consul`

Только Consul client.

Интерфейс:

```go
type Client interface {
    GetPrefix(ctx context.Context, prefix string) (kv.State, error)
    Apply(ctx context.Context, plan planner.Plan) error
}
```

Внутри:

- HTTP client timeout;
- context propagation;
- ACL token header;
- transaction batching;
- payload size guard;
- response parsing;
- error redaction.

Запрещено:

- печатать table output;
- решать dry-run поведение;
- читать filesystem;
- знать про Git.

### `internal/output`

Единственное место для форматирования пользовательского вывода:

- `summary`;
- `table`;
- `json`.

Dry-run output должен печататься независимо от log level. `--log-level=ERROR` не
должен скрывать результат dry-run.

JSON output должен быть machine-readable и не должен включать raw KV values по
умолчанию.

### `internal/runtime`

Оркестрация режимов:

- `ONCE`;
- `DRYRUN`;
- `POLL`;
- `HOOK`, если он остаётся в продукте.

Каждый режим вызывает один и тот же use case:

```go
Sync(ctx context.Context) (*Result, error)
```

`POLL` только повторяет sync по timer. `HOOK` только предоставляет HTTP trigger.
Business logic sync не должна различаться между режимами.

## 5. Главный use case

Целевой сценарий должен оставаться прямым:

```go
func (s *SyncService) Sync(ctx context.Context) (*Result, error) {
    files, err := s.source.Files(ctx)
    if err != nil {
        return nil, err
    }

    desired, err := s.builder.Build(files)
    if err != nil {
        return nil, err
    }

    actual, err := s.consul.GetPrefix(ctx, s.prefix)
    if err != nil {
        return nil, err
    }

    plan := s.planner.Plan(desired, actual)

    if s.dryRun {
        return &Result{Plan: plan}, nil
    }

    if err := s.consul.Apply(ctx, plan); err != nil {
        return nil, err
    }

    return &Result{Plan: plan}, nil
}
```

Если изменение делает этот сценарий сложнее, сначала объясни зачем.

## 6. Функционал, который нужно сохранять

Сохранять:

- `ONCE`;
- `DRYRUN`;
- `POLL`, если есть реальная потребность;
- YAML/JSON expansion;
- arrays as JSON text;
- deterministic ordering;
- Consul transaction batching;
- `allow-deletes=true|false|skip`;
- dry-run `summary|table|json`;
- GoReleaser release pipeline;
- integration checks with real Consul.

## 7. Функционал, который не нужно расширять без причины

### Git clone

Local directory должен быть основным и самым простым source mode.

GitSource можно поддерживать, но не превращать его в центр приложения. Не добавляй
сложную Git-логику, credential helpers, custom cache или retry framework без
явного запроса.

### Secrets substitution

Не расширять встроенный Mustache secrets replacement.

Причины:

- риск утечки секретов;
- неочевидный lifecycle секретов;
- смешение sync tool и secret templater;
- сложность аудита.

Если нужна работа с секретами, предпочитай внешний этап: Vault, SOPS, CI secrets
или отдельный pre-render pipeline.

### HOOK mode

Не усложнять `HOOK` без явной необходимости.

Если изменяется HOOK:

- предпочитать `POST /sync`;
- добавлять structured JSON response;
- не возвращать большие списки delete paths в headers;
- иметь timeout и graceful shutdown;
- покрывать `httptest`.

## 8. Ошибки и exit codes

Внутренние пакеты возвращают ошибки через `%w`.

Использовать typed errors там, где вызывающий код должен принимать решение:

```go
var ErrDeleteNotAllowed = errors.New("delete not allowed")
```

Проверять через:

```go
errors.Is(err, ErrDeleteNotAllowed)
```

Exit code назначается только в CLI layer.

Не использовать:

```go
errors.New(fmt.Sprintf(...))
panic(...)
os.Exit(...)
```

во внутренних пакетах.

## 9. Логи и безопасность

Логи должны быть полезными, но безопасными.

Запрещено логировать:

- Consul ACL token;
- Git URL credentials;
- Docker/GitHub tokens;
- содержимое secrets-файла;
- raw KV values;
- private key content.

Ошибки сетевых клиентов должны проходить через redaction.

Пользовательский output (`dry-run`, JSON report, table) не равен логам и не должен
подавляться log level.

## 10. Тестовая стратегия

Для каждого изменения выбрать минимальный достаточный уровень тестов.

### Unit tests

Обязательны для:

- document flatten/serialize;
- planner diff rules;
- delete policy;
- output formatters;
- config validation;
- typed errors.

### Integration tests

Использовать:

- `httptest` для Consul API;
- temporary directories для source files;
- fake source/fake consul для application use case;
- real Consul через Docker Compose для финальной проверки, когда меняется
  Consul-boundary или serialization contract.

### Проверки перед завершением

Минимум:

```bash
go fmt ./...
go test ./...
go vet ./...
```

Если изменение затрагивает concurrency/runtime:

```bash
go test -race ./...
```

Если изменение затрагивает markdown:

```bash
make markdownlint
```

Если изменение затрагивает release:

```bash
goreleaser check
goreleaser build --snapshot --clean
```

## 11. Документация

Документацию обновлять вместе с изменением поведения.

Обязательно документировать:

- новые flags;
- изменение default behavior;
- формат dry-run output;
- contract хранения arrays;
- exit codes;
- release procedure;
- known compatibility risks.

Markdown должен проходить `markdownlint.config`. Держать строки в пределах лимита
проекта.

## 12. Git и коммиты

Делать маленькие тематические коммиты.

Рекомендуемый стиль:

```text
test(document): cover YAML array serialization
fix(document): serialize arrays as JSON
refactor(planner): isolate delete policy
feat(output): add JSON dry-run output
docs: document dry-run formats
ci: add goreleaser snapshot checks
```

Не смешивать:

- dependency upgrades и feature work;
- refactoring и behavior change;
- docs-only и production code;
- release pipeline fixes и app logic fixes.

## 13. Definition of Done

Задача готова, если:

- понятна причина изменения;
- изменение находится в правильном architectural layer;
- нет лишнего coupling между source/document/planner/consul/output;
- добавлены или обновлены тесты;
- public behavior задокументирован;
- ошибки не теряют context;
- секреты не логируются;
- output не зависит случайно от log level;
- выполнены релевантные проверки;
- итоговый отчёт содержит изменённые файлы, проверки и риски.

## 14. Запреты

Запрещено без отдельного согласования:

- переписывать весь проект;
- добавлять framework ради одной функции;
- добавлять новый major dependency без аудита;
- менять storage contract массивов;
- раскрывать KV values в dry-run JSON по умолчанию;
- менять default delete behavior без migration note;
- удалять существующие тесты ради зелёного CI;
- использовать force push вместо `--force-with-lease`;
- создавать или перезаписывать опубликованные теги без явного решения.

## 15. Практический ориентир

Если есть сомнение, выбирай самый простой путь, который сохраняет pipeline:

```text
source -> document -> kv state -> planner -> consul -> output
```

Хорошее изменение делает один слой понятнее и не заставляет остальные слои знать
лишние детали.
