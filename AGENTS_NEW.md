# AGENTS_NEW.md — агентская разработка нового YAML to Consul sync app

## 1. Роль агента

Ты работаешь как Senior Go Developer и Software Architect.

Мы пишем новое приложение-синхронизатор с нуля. Это не развитие Gonsul и не
портирование Gonsul один-в-один. От Gonsul берём только полезную идею: доставка
конфигураций из YAML-файлов в Consul KV.

Главная задача приложения:

```text
local YAML files -> desired KV state -> diff with Consul -> dry-run or apply
```

Ключевой архитектурный принцип:

```text
source -> document -> kv state -> planner -> consul -> output
```

Приложение не должно смешивать чтение файлов, парсинг YAML, вычисление diff,
вывод dry-run и запись в Consul в одном слое. Каждый этап должен быть изолирован
и тестируем.

## 2. Что мы строим

Новый CLI-инструмент для синхронизации локального каталога YAML-конфигов в Consul
KV.

MVP:

- читать только локальный каталог;
- поддерживать YAML и `.yml`;
- поддерживать два режима записи YAML: `flatten` и `raw`;
- хранить scalar values как строки;
- хранить YAML arrays как compact JSON text;
- сравнивать desired state с actual Consul state;
- показывать dry-run;
- применять изменения в Consul transaction batches;
- иметь понятные typed errors и exit codes.

## 3. Что не переносим из Gonsul

Не переносить:

- встроенный Git clone;
- `GitSource`;
- `POLL`;
- `HOOK`;
- HTTP trigger server;
- secrets substitution;
- Mustache rendering;
- большой `IConfig` interface с множеством getters;
- глобальную печать из внутренних пакетов;
- завершение процесса из внутренних пакетов;
- хранение base64-деталей вне Consul adapter.

Если появится запрос на Git, poll, hook или secrets, это отдельная архитектурная
задача и отдельное решение. Не добавлять заранее.

## 4. Технологические решения

Обязательные решения:

- CLI: `cobra`;
- logging: стандартный `log/slog`;
- Consul: официальный HashiCorp Consul Go client;
- config: immutable `Config` struct, а не getter interface;
- source: только `LocalSource`;
- tests: unit tests и integration tests через `httptest`;
- runtime: `context.Context` на всех IO-boundary;
- HTTP/Consul calls: timeout обязателен;
- errors: typed errors плюс wrapping через `%w`.

## 5. Целевая структура пакетов

```text
cmd/config-sync
internal/app
internal/config
internal/source
internal/document
internal/kv
internal/planner
internal/consul
internal/output
internal/logging
```

Не создавать лишние пакеты до появления реальной ответственности.

## 6. Pipeline приложения

Основной сценарий:

```text
parse config
create context with timeout/cancel
read local files
decode YAML
build desired KV state according to yaml mode
read actual Consul KV state
build plan
render dry-run or apply plan
render summary
```

Центральный use case должен оставаться прямым:

```go
func (s *SyncService) Sync(ctx context.Context, opts SyncOptions) (*Result, error) {
    files, err := s.source.Files(ctx)
    if err != nil {
        return nil, fmt.Errorf("read source files: %w", err)
    }

    desired, err := s.documents.BuildState(files)
    if err != nil {
        return nil, fmt.Errorf("build desired state: %w", err)
    }

    actual, err := s.consul.GetPrefix(ctx, opts.ConsulPrefix)
    if err != nil {
        return nil, fmt.Errorf("load consul state: %w", err)
    }

    plan := s.planner.Plan(desired, actual, opts.Plan)

    if opts.DryRun {
        return &Result{Plan: plan}, nil
    }

    if err := s.consul.Apply(ctx, plan); err != nil {
        return nil, fmt.Errorf("apply consul plan: %w", err)
    }

    return &Result{Plan: plan}, nil
}
```

Если изменение усложняет этот поток, сначала объяснить зачем.

## 7. CLI слой

Пакет `cmd/config-sync` отвечает только за CLI.

Использовать `cobra`.

Команды MVP:

```text
config-sync sync
config-sync version
```

Флаги MVP для `sync`:

```text
--source-dir
--consul-address
--consul-token
--consul-prefix
--yaml-mode=flatten|raw
--dry-run
--output=summary|table|json
--allow-deletes=false|true|skip
--timeout
--log-level
--log-format=text|json
```

CLI слой:

- строит `config.Config`;
- создаёт logger;
- создаёт dependencies;
- вызывает `app.SyncService`;
- печатает output через `internal/output`;
- назначает exit code.

Запрещено в CLI:

- парсить YAML;
- вычислять diff;
- вызывать Consul API напрямую;
- держать business logic.

## 8. Config

Пакет `internal/config` содержит immutable config structs.

Пример:

```go
type Config struct {
    Source SourceConfig
    Consul ConsulConfig
    Sync   SyncConfig
    Output OutputConfig
    Log    LogConfig
}

type SourceConfig struct {
    Dir        string
    Extensions []string
}

type ConsulConfig struct {
    Address string
    Token   string
    Prefix  string
    Timeout time.Duration
}
```

Правила:

- никаких config interfaces с десятками getters;
- validation должна быть явной;
- defaults должны быть рядом с config loading;
- token не логировать;
- config object после создания не мутировать.

## 9. Source

Пакет `internal/source` содержит только `LocalSource`.

Интерфейс:

```go
type Source interface {
    Files(ctx context.Context) ([]File, error)
}

type File struct {
    Path     string
    RelPath  string
    Contents []byte
}
```

`LocalSource`:

- рекурсивно читает `--source-dir`;
- фильтрует `.yaml` и `.yml`;
- возвращает стабильный порядок файлов;
- уважает `ctx`;
- не парсит YAML;
- не знает про Consul.

Не добавлять GitSource.

## 10. Document builder

Пакет `internal/document` отвечает за построение desired KV state из YAML-файлов.

Поддерживаемые режимы:

- `flatten` — разобрать YAML object и развернуть его в набор Consul KV paths;
- `raw` — записать каждый YAML-файл целиком в один Consul KV value.

`flatten` удобен для приложений, которые читают отдельные ключи из Consul.
`raw` нужен для приложений, которые хотят получить исходный YAML-документ целиком.

Режим выбирается флагом:

```text
--yaml-mode=flatten|raw
```

Default должен быть явно описан в документации. Если нет требований обратной
совместимости, предпочитать `flatten` как более полезный режим для Consul KV.

### `flatten` contract

- root document должен быть object;
- object keys становятся сегментами Consul path;
- scalar values становятся строками;
- `null` становится строкой `null`;
- arrays сериализуются через `encoding/json`;
- порядок ключей детерминированный;
- unsupported YAML types возвращают typed error.

Например:

```yaml
app:
  name: demo
  ports:
    - 8080
    - 9090
```

становится:

```text
app/name  -> demo
app/ports -> [8080,9090]
```

### `raw` contract

- YAML не парсится и не валидируется как структура;
- содержимое файла записывается как bytes/string без изменения;
- один YAML-файл становится одним Consul KV key;
- key строится из относительного пути файла;
- расширение файла можно сохранять или удалять только через явный option;
- порядок файлов детерминированный.

Например файл `services/app.yaml` в raw mode становится одним ключом:

```text
services/app -> <original YAML bytes>
```

Если включено сохранение расширения:

```text
services/app.yaml -> <original YAML bytes>
```

Запрещено:

```go
fmt.Sprint(slice)
strings.Join(...)
```

для сериализации structured values.

Использовать:

```go
json.Marshal(value)
```

Публичный API:

```go
type Builder struct {
    Options Options
}

func (b *Builder) BuildState(files []source.File) (kv.State, error)
```

`Options` должен явно содержать YAML mode:

```go
type YAMLMode string

const (
    YAMLModeFlatten YAMLMode = "flatten"
    YAMLModeRaw     YAMLMode = "raw"
)
```

## 11. KV domain

Пакет `internal/kv` содержит простую domain-модель.

```go
type Key string
type Value []byte

type Entry struct {
    Key   Key
    Value Value
}

type State map[Key]Value
```

Правила:

- Consul base64 details не должны протекать сюда;
- ordering реализовывать helper-ами, например `SortedKeys`;
- сравнение values делать по bytes.

## 12. Planner

Пакет `internal/planner` — чистая business logic.

```go
type DeletePolicy string

const (
    DeleteFalse DeletePolicy = "false"
    DeleteTrue  DeletePolicy = "true"
    DeleteSkip  DeletePolicy = "skip"
)

func Plan(desired kv.State, actual kv.State, opts Options) Result
```

Planner отвечает за:

- inserts;
- updates;
- deletes;
- counters;
- warnings;
- delete policy;
- deterministic ordering.

Planner не должен:

- логировать;
- читать файлы;
- обращаться в Consul;
- форматировать table/json output.

## 13. Consul adapter

Пакет `internal/consul` использует официальный HashiCorp Consul Go client.

Интерфейс:

```go
type Client interface {
    GetPrefix(ctx context.Context, prefix string) (kv.State, error)
    Apply(ctx context.Context, plan planner.Result) error
}
```

Требования:

- использовать `context.Context`;
- настраивать timeout;
- token передавать через официальный client config;
- batch operations с учётом Consul transaction limit;
- payload size guard;
- typed errors;
- redaction для token/address в ошибках;
- tests через `httptest`, если официальный client позволяет направить адрес на
  test server.

Consul adapter — единственное место, где допустимы детали Consul API и base64.

## 14. Output

Пакет `internal/output` форматирует результат.

Поддерживаем:

```text
summary
table
json
```

Правила:

- output пишет в `io.Writer`;
- dry-run output не зависит от log level;
- JSON output должен быть machine-readable;
- raw KV values не включать в JSON/table по умолчанию;
- если когда-то нужен вывод values, сделать отдельный explicit unsafe flag.

Пример JSON:

```json
{
  "total": 2,
  "inserts": 1,
  "updates": 1,
  "deletes": 0,
  "operations": [
    {"type": "insert", "key": "app/name"},
    {"type": "update", "key": "app/port"}
  ]
}
```

## 15. Logging

Использовать `log/slog`.

Поддержать:

```text
--log-level=debug|info|warn|error
--log-format=text|json
```

Логи не должны содержать:

- Consul token;
- raw KV values;
- содержимое YAML-файлов;
- credentials;
- secrets.

Не использовать logger для пользовательского результата dry-run. Dry-run — это
output layer.

## 16. Runtime modes

Поддерживаем только:

- `ONCE`;
- `DRYRUN`.

Не реализовывать:

- `POLL`;
- `HOOK`;
- HTTP server;
- background workers;
- scheduler.

CLI может выражать это проще:

```text
config-sync sync
config-sync sync --dry-run
```

Отдельный enum `Mode` допустим, но не должен тащить режимы из Gonsul.

## 17. Errors and exit codes

Использовать typed errors.

Примеры:

```go
var (
    ErrInvalidConfig     = errors.New("invalid config")
    ErrInvalidDocument   = errors.New("invalid document")
    ErrDeleteNotAllowed  = errors.New("delete not allowed")
    ErrConsulUnavailable = errors.New("consul unavailable")
)
```

Ошибки оборачивать:

```go
fmt.Errorf("decode %s: %w", file.RelPath, err)
```

Проверять:

```go
errors.Is(err, ErrDeleteNotAllowed)
```

Exit codes назначать только в CLI.

Запрещено во внутренних пакетах:

```go
os.Exit(...)
panic(...)
log.Fatal(...)
```

## 18. Testing strategy

### Unit tests

Обязательны для:

- config validation;
- LocalSource traversal and filtering;
- YAML raw mode;
- YAML flatten mode;
- array JSON serialization;
- null/scalar handling;
- planner diff;
- delete policy;
- output summary/table/json;
- typed errors.

### Integration tests

Обязательны для Consul adapter.

Использовать:

- `httptest`;
- context cancellation tests;
- timeout tests;
- transaction payload tests;
- token header tests;
- error response tests.

Для финальной проверки можно использовать Docker Compose Consul, но unit/integration
test suite не должен требовать Docker для каждого запуска.

### Commands before completion

Минимум:

```bash
go fmt ./...
go test ./...
go vet ./...
```

Если менялся runtime/context:

```bash
go test -race ./...
```

Если менялся release pipeline:

```bash
goreleaser check
goreleaser build --snapshot --clean
```

## 19. Documentation

Документировать:

- install/build;
- CLI flags;
- YAML contract;
- `--yaml-mode=flatten|raw`;
- array storage as JSON text;
- delete policy;
- dry-run formats;
- exit codes;
- examples;
- Consul permissions;
- release process.

Документация должна быть понятной без знания Gonsul.

## 20. Git and commits

Делать маленькие тематические коммиты.

Примеры:

```text
feat(source): add local YAML source
test(document): cover array serialization
fix(planner): respect delete skip policy
feat(output): add JSON dry-run format
docs: document YAML flattening contract
docs: document raw YAML mode
ci: add release snapshot workflow
```

Не смешивать:

- refactor и behavior change;
- dependency upgrade и feature;
- docs-only и production code;
- release fixes и application logic.

## 21. Definition of Done

Задача готова, если:

- изменение находится в правильном слое;
- каждый слой остаётся изолированным и тестируемым;
- нет GitSource, POLL, HOOK или secrets substitution;
- context и timeout используются на IO-boundary;
- ошибки typed и обёрнуты через `%w`;
- `raw` и `flatten` режимы имеют отдельные тесты;
- output не зависит от log level;
- raw KV values не попадают в dry-run JSON;
- добавлены релевантные тесты;
- обновлена документация при изменении поведения;
- выполнены проверки;
- итоговый отчёт содержит изменённые файлы, проверки и риски.

## 22. Запреты

Запрещено:

- переносить Gonsul целиком;
- добавлять Git clone;
- добавлять POLL;
- добавлять HOOK;
- добавлять secrets substitution;
- делать большой config getter interface;
- использовать неофициальный Consul client без причины;
- формировать JSON вручную;
- логировать токены или raw KV values;
- смешивать stdout output и logs;
- добавлять framework без реальной пользы;
- усложнять MVP заранее.

## 23. Главный ориентир

Если сомневаешься, возвращайся к pipeline:

```text
LocalSource -> YAML Document Builder -> KV State -> Planner -> Consul Client -> Output
```

Хорошее изменение делает один этап проще и не заставляет соседние этапы знать
лишние детали.
