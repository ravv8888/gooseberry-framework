<img width="600" height="216" alt="gooseberry-logo-panel" src="https://github.com/user-attachments/assets/cef00f65-b346-4bbe-87ee-8c7da0f5282f" />

## gooseberry

Minimalny framework REST, WebSocket i gRPC (HTTP/1.1, HTTP/2, HTTP/3) z prostym ORM (PostgreSQL, MySQL, MariaDB) dla języka [Goose](https://github.com/aardappel/goose):
plik w `routes/` to ścieżka, funkcja w pliku to metoda HTTP.

```goose
// routes/notes/_id.goose  ->  /notes/:id
namespace note;

import gooseberry;
import store;

fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    let i = store::index(req.param_int("id"));        // nie liczba: 400
    if i < 0 { gooseberry::fail(404, "no such note"); }     // kończy żądanie z dowolnej głębokości
    res.json(store::notes[i]);                        // struct -> JSON, bez adnotacji
}
```

## Start

Potrzebne: Goose 2026.6 lub nowszy (`goose` w PATH) i kompilator C. Na Windows sprawdzony jest GCC z
[w64devkit](https://github.com/skeeto/w64devkit/releases): rozpakuj go i dodaj jego `bin` do PATH.
Goose znajdzie też Visual Studio z C++; `goose toolchain` pokazuje, czego użyje.

```bash
goose gooseberry/routegen.goose -- example     # routes/ -> routes.goose
goose example/app.goose                  # uruchom bez budowania
curl -d '{"title":"kup chleb"}' localhost:8080/notes
curl localhost:8080/notes
```

Czat na WebSocketach: otwórz `http://localhost:8080/chat?name=Ala` w dwóch oknach.

Wersja do wdrożenia: `goose build example/app.goose && PORT=80 HOST=0.0.0.0 example/app`.

Goose kompiluje cały program naraz i nie ładuje kodu dynamicznie, więc trasy
odkrywa mały generator. Uruchom go po dodaniu, usunięciu lub przeniesieniu pliku
i po dodaniu metody albo funkcji `message`, `open`, `close`. Sama zmiana treści handlera tego nie wymaga.

## Trasy

| Plik | Ścieżka |
|---|---|
| `routes/index.goose` | `/` |
| `routes/notes/index.goose` | `/notes` |
| `routes/notes/_id.goose` | `/notes/:id` |
| `routes/users/_user/posts.goose` | `/users/:user/posts` |
| `routes/files/__path.goose` | `/files/*path` (cała reszta ścieżki) |
| `routes/middleware.goose` | `fn before(req, res)` przed każdą trasą w katalogu i niżej |

- Każdy plik deklaruje własny, unikalny `namespace` i funkcje `get`, `post`,
  `put`, `patch`, `delete`, każda od początku wiersza.
- Segment stały wygrywa z parametrem, a parametr z `__reszta`.
- `HEAD`, `OPTIONS`, 404 i 405 z nagłówkiem `Allow` działają same.
- Nazwy muszą być identyfikatorami Goose (importy nie przyjmują innych), stąd
  `_id` zamiast `[id]` i brak myślników w ścieżkach.

## API

| Żądanie | |
|---|---|
| `req.param("id")`, `req.param_int("id")` | parametr ścieżki |
| `req.query("q", "domyślna")`, `req.query_int("limit", 20)` | parametr zapytania |
| `req.header("authorization")` | nagłówek, `""` gdy brak |
| `req.body_json<T>()` | ciało jako struct `T` |
| `req.method`, `req.path`, `req.body` | surowe dane |

| Odpowiedź | |
|---|---|
| `res.json(wartość)`, `res.json(wartość, 201)` | JSON |
| `res.text("...")`, `res.no_content()` | tekst, 204 |
| `res.header("Location", "/notes/1")` | dodatkowy nagłówek |
| `gooseberry::fail(422, "...")` | zakończ z `{"error": "..."}` |
| `gooseberry::halt()` | zakończ z tym, co już jest w `res` |

`body_json<T>` czyta liczby, `bool`, `const u8[:]` i zagnieżdżone structy. Pole
bez wartości domyślnej jest wymagane. Błędne dane dają 400 z opisem. Tablice
czyta się przez `json::reader(req.body)` ze standardowej biblioteki, przykład w
`tests/app/routes/sum.goose`. Teksty z żądania żyją tylko tyle co żądanie: kopiuj
to, co zachowujesz, i sprawdź długość przed wpisaniem do `u8[..N]`.

## WebSockety

Plik z funkcją `message` jest też WebSocketem pod swoją ścieżką. `open` i `close`
są opcjonalne, a `get` w tym samym pliku nadal obsługuje zwykłe żądania.

```goose
// routes/rooms/_room.goose  ->  ws://localhost:8080/rooms/:room
namespace room;

import gooseberry;

fn open(req: gooseberry::Req&, ws: gooseberry::Ws&) {
    if req.query("name") == "" { gooseberry::fail(401, "who are you?"); }  // odmowa przed połączeniem
    ws.set_data(req.param("room"));
    ws.subscribe(req.param("room"));
}

fn message(ws: gooseberry::Ws&, msg: const u8[:]) { gooseberry::publish(ws.data(), msg); }

fn close(ws: gooseberry::Ws&) { gooseberry::publish(ws.data(), "ktoś wyszedł"); }
```

| | |
|---|---|
| `ws.send("...")`, `ws.send_binary(bajty)`, `ws.json(wartość)` | wyślij do tego klienta |
| `ws.binary` | czy odebrana wiadomość jest binarna |
| `ws.subscribe("temat")`, `ws.unsubscribe("temat")` | zapisz lub wypisz klienta |
| `gooseberry::publish("temat", "...")`, `gooseberry::publish_json("temat", wartość)` | wyślij do zapisanych, także z handlera HTTP |
| `gooseberry::parse_json<T>(msg, buf)` | wiadomość jako struct, jak `body_json` |
| `ws.set_data("...")`, `ws.data()` | własny tekst pamiętany przy połączeniu |
| `ws.disconnect(1000, "powód")` | zakończ połączenie |

- `ws` jest ważne tylko w trakcie wywołania. Żeby napisać do klienta później
  lub skądinąd, zapisz go na temat, np. `"user:7"`, i publikuj tam.
- `publish` trafia do klientów wszystkich wątków jednego procesu. Kilka procesów
  lub maszyn wymaga zewnętrznego brokera.
- Middleware działa przed `open`, więc uwierzytelnianie jest wspólne z REST.
- `gooseberry::fail` w `message` wysyła `{"error": "..."}` i nie zrywa połączenia.
- Przeglądarka pozwala każdej stronie otworzyć WebSocket do Twojego serwera,
  razem z ciasteczkami. Dlatego obce źródła dostają 403. Inne domeny dodasz w
  `Config.origins`, np. `"https://app.example"`, a `"*"` wpuszcza wszystkich.
- Ping co 25 s ciszy. Klient, który nie odpowiada przez 60 s albo ma ponad 8 MB
  nieodebranych publikacji, jest rozłączany.

Za nginx potrzebne jest przekazanie nagłówków (Caddy robi to sam):

```nginx
proxy_http_version 1.1;
proxy_set_header Host $http_host;
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection "upgrade";
```

## gRPC

Usługi opisuje plik `.proto` w `grpc/`, a implementuje je plik `.goose` o tej samej
nazwie: funkcja na metodę, `GetNote` to `fn get_note`.

```proto
// grpc/notes.proto
syntax = "proto3";
package notes.v1;

service Notes {
  rpc Get(GetNote) returns (Note);
  rpc Watch(ListNotes) returns (stream Note);
}
message GetNote { int64 id = 1; }
...
```

```goose
// grpc/notes.goose
namespace notes;

import gooseberry;
import grpc.notes_pb;      // structy wiadomości, z generatora

fn get(call: gooseberry::Call&, m: notes_pb::GetNote&) -> notes_pb::Note {
    if m.id != 1 { gooseberry::fail(404, "no such note"); }       // NOT_FOUND
    return notes_pb::Note { id: 1, title: "kup chleb", .. };
}
fn watch(call: gooseberry::Call&, m: notes_pb::ListNotes&) { gooseberry::subscribe(call, "notes"); }
```

```bash
goose gooseberry/routegen.goose -- example_grpc     # po każdej zmianie .proto; `protoc` niepotrzebny
goose example_grpc/app.goose
grpcurl -plaintext -proto example_grpc/grpc/notes.proto \
    -d '{"title":"kup chleb"}' localhost:8080 notes.v1.Notes/Create
```

Działa na tym samym porcie co REST: na localhost bez TLS i bez OpenSSL, a z
`gooseberry_tls` po TLS. Klientem może być dowolna biblioteka gRPC z tym samym plikiem `.proto`.

| Metoda | Funkcje |
|---|---|
| `rpc F(A) returns (B)` | `fn f(call, m) -> B` |
| `rpc F(A) returns (stream B)` | `fn f(call, m)`, wysyła przez `gooseberry::send(call, b)` |
| `rpc F(stream A) returns (B)` | `fn f(call, m)` na każdą wiadomość i `fn f_end(call) -> B` |
| `rpc F(stream A) returns (stream B)` | `fn f(call, m)` na każdą wiadomość; opcjonalnie `fn f_end(call)`, gdy klient skończy |

Pełne typy są w przykładzie, a gdy brakuje funkcji, generator podaje jej nagłówek.

| | |
|---|---|
| `gooseberry::send(call, m)` | wyślij wiadomość; `m` musi być zmienną |
| `gooseberry::finish(call)` | zakończ połączenie z sukcesem |
| `gooseberry::subscribe(call, topic)`, `unsubscribe` | odbieraj wiadomości z tematu; `returns (stream ...)` trwa wtedy do odejścia klienta |
| `gooseberry::publish_message(topic, m)` | wyślij do wszystkich na temacie, we wszystkich wątkach; także z REST |
| `gooseberry::data(call)`, `set_data(call, s)` | własny tekst, który zostaje przy połączeniu między wiadomościami |
| `gooseberry::header(call, "authorization")` | metadane od klienta |
| `gooseberry::set_header`, `set_trailer` | metadane dla klienta |
| `gooseberry::fail(404, "...")` | kod HTTP zamieniony na status gRPC: 400 `INVALID_ARGUMENT`, 401 `UNAUTHENTICATED`, 403 `PERMISSION_DENIED`, 404 `NOT_FOUND`, 409 `ALREADY_EXISTS`, 503 `UNAVAILABLE`, ... |
| `gooseberry::fail_rpc(9, "...")` | dowolny status gRPC |
| `gooseberry::to_timestamp(t)`, `from_timestamp(t)` | między `gooseberry::Time` a `google.protobuf.Timestamp` |

`grpc/middleware.goose` z `fn before(call: gooseberry::Call&)` działa na początku każdego
wywołania, np. do sprawdzenia tokenu. `middleware.goose` z `routes/` gRPC nie obejmuje.

W structach `string` i `bytes` to `u8[]`, `repeated` to tablica, `map` to tablica par
`key` i `value`, enum to `i32` ze stałymi (`notes_pb::PRIORITY_HIGH`). Pola `optional`, `oneof` i
zagnieżdżone wiadomości mają obok siebie `has_...`, które mówi, czy są obecne: ustaw je
przy wysyłaniu.

Czego nie ma: klienta gRPC, refleksji (stąd `-proto` w grpcurl), kompresji, gRPC-Web (więc przeglądarka
nie połączy się wprost), gRPC po HTTP/3, proto2 i wiadomości, które zawierają same siebie.
Handler nie dowiaduje się, że klient odszedł. Deadline klienta kończy wywołanie, ale nie
przerywa działającej funkcji.

## Baza danych

Struct jest tabelą, pole kolumną o tej samej nazwie.

```goose
import gooseberry;
import gooseberry.db;

struct Note { id: i64 = 0, title: u8[..120] = "", done: bool = false }
let notes = db::table<Note>("notes");

fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    let note = notes.insert(Note { title: "kup chleb", .. });   // zwraca zapisany wiersz, z id
    res.json(note, 201);
}
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    res.json(notes.where("done", "=", false).order("id", true).limit(20).all());
}
```

Połączenie ustawiasz raz, w `main`:

```goose
import gooseberry_pg from "../gooseberry_pg";          // PostgreSQL
import gooseberry_mysql from "../gooseberry_mysql";    // MySQL i MariaDB

db::connect(gooseberry_pg::driver(), "postgres://user:haslo@localhost/app");
// albo: db::connect(gooseberry_mysql::driver(), "mysql://user:haslo@localhost/app");  // lub mariadb://
db::setup() { notes.create(); };           // wywołania poza żądaniem idą w db::setup
routes::serve(cfg);
```

Importuj tylko ten sterownik, którego używasz. Wymagania na Debianie i Ubuntu:

| Pakiet | Do kompilacji |
|---|---|
| `gooseberry_pg` | `apt install libpq-dev` |
| `gooseberry_mysql` | `apt install libssl-dev` (OpenSSL) |

Cały przykład jest w `example_db/`:

```bash
goose gooseberry/routegen.goose -- example_db
DATABASE_URL=postgres://user:haslo@localhost/notes goose example_db/app.goose
```

### Tabele i zapytania

| | |
|---|---|
| `t.insert(v)` | dodaj; zwraca wiersz z `id` i wartościami domyślnymi |
| `let v, ok = t.try_insert(v)` | `false` zamiast 409, gdy klucz unikalny jest zajęty |
| `let v, ok = t.find(id)` / `t.get(id)` | po kluczu; `get` kończy żądanie z 404 |
| `t.update(v)` / `t.delete(id)` | po kluczu; `false`, gdy nie ma wiersza |
| `t.where("kol", op, wartość)` | `=` `!=` `<` `<=` `>` `>=` `like`; kolejne łączy AND |
| `.where_null("kol")`, `.where_null("kol", false)` | NULL, nie NULL |
| `.where_sql("a = ? or b = ?", db::args(1, 2))` | dowolny warunek |
| `.order("kol", true)` `.limit(n)` `.offset(n)` | `true`: malejąco |
| `.all()` `.first()` `.count()` `.exists()` | wynik |
| `.set("kol", wartość)` / `.delete()` | zmień lub usuń wszystkie pasujące; zwraca liczbę |
| `db::query<T>("select ...", db::args(...))` | własny SQL, np. z JOIN, do dowolnego structa |
| `db::exec("...", db::args(...))` | inna instrukcja; zwraca liczbę wierszy |
| `db::transaction() { ... };` | wszystko albo nic |

- Zapytanie budowane warunkowo przypisuj z powrotem: `q = q.where(...)`.
- Wartości nigdy nie trafiają do tekstu SQL, a nazwy kolumn są sprawdzane ze
  structem. We własnym SQL też używaj `?`, również w PostgreSQL.
- `gooseberry::fail` w środku transakcji ją wycofuje. Tak samo `halt`, `return from` i
  awaria handlera.
- Błędy kończą żądanie same: 409 (zajęty klucz lub powiązane dane), 422 (baza
  odrzuca wartość), 503 (brak połączenia lub zakleszczenie), 500 (błąd w
  programie). Szczegóły 500 i 503 trafiają na stderr, nie do klienta.

### Typy pól

| Goose | PostgreSQL | MySQL, MariaDB |
|---|---|---|
| `i8` ... `i64`, `u8` ... `u32` | smallint, integer, bigint | to samo |
| `f32`, `f64` | real, double precision | float, double |
| `bool` | boolean | boolean |
| `u8[..N]` | varchar(N) | varchar(N) |
| `u8[]` (dowolna długość) | text | longtext |
| `gooseberry::Time` (`"2026-12-31T23:59:59Z"`, UTC) | timestamptz | datetime(6) |
| `gooseberry::Maybe<T>` | T z NULL | T z NULL |

- Każde pole musi mieć wartość domyślną. Klucz to zawsze `id: i64`.
- `gooseberry::Maybe` tworzy się przez `gooseberry::some(5)`, a czyta przez `.set` i `.value`.
  W JSON to wartość albo `null`.
- `N` w `u8[..N]` to bajty, a w bazie znaki. Długość danych od klienta sprawdzaj
  sam: zbyt długi tekst to błąd programu, jak indeks poza tablicą.
- Kolumnę innego typu (`numeric`, `uuid`, `json`) można czytać jako tekst.
  Danych binarnych (`bytea`) nie ma.

### Zmiany schematu

`t.create()` tworzy tabelę, jeśli jej nie ma, i nigdy nie zmienia istniejącej. Do
zmian, indeksów i kluczy służą pliki SQL, wykonywane raz, w kolejności nazw:

```goose
db::setup() { db::migrate("migrations"); };   // 001_notes.sql, 002_index.sql, ...
```

W PostgreSQL plik działa w całości albo wcale. MySQL i MariaDB nie cofają zmian
tabel, więc po błędzie w środku pliku trzeba posprzątać ręcznie. Procedur i
wyzwalaczy z `BEGIN ... END` tam nie wykonasz tą drogą.

### Połączenia

Każdy wątek ma jedno połączenie, a zapytanie wstrzymuje swój wątek. Z bazą użyj
więc `routes_workers::serve` i ustaw `cfg.workers` na tyle, ile zapytań ma iść
naraz. Dane są w bazie, więc osobna pamięć wątków nie przeszkadza. Zerwane
połączenie wraca samo, najwyżej jedno żądanie na wątek dostaje 503. Zapytanie
może trwać do 30 s.

Szyfrowanie do bazy na innym serwerze: PostgreSQL `?sslmode=verify-full`, MySQL i
MariaDB `?tls=verify` (opcjonalnie `&ca=/ścieżka/ca.pem`). Domyślnie TLS jest
używany, gdy serwer go oferuje, ale bez sprawdzania certyfikatu.

## HTTPS, HTTP/2 i HTTP/3

Dodaj pakiet `gooseberry_tls` i jedną linię przed `serve`. Trasy i handlery się nie
zmieniają.

```goose
import gooseberry from "../gooseberry";
import gooseberry_tls from "../gooseberry_tls";
import routes;

fn main() {
    gooseberry::secure(gooseberry_tls::load("cert.pem", "key.pem"));
    routes::serve(gooseberry::Config { port: 8443, .. });
}
```

Ten sam port obsługuje wtedy HTTP/1.1 (z `wss://`) i HTTP/2 po TCP oraz HTTP/3 po
UDP. Wersję wybiera klient. Handler widzi ją w `req.version`. Działa z
`routes::serve` i `routes_workers::serve`.

Potrzebny jest OpenSSL 3.0 lub nowszy z nagłówkami (Debian i Ubuntu:
`apt install libssl-dev`; na macOS `brew install openssl` i ścieżki do niego w
`CPATH` oraz `LIBRARY_PATH`). Pierwsza kompilacja
trwa kilkadziesiąt sekund. Próba na własnym certyfikacie:

```bash
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 \
    -keyout key.pem -out cert.pem -subj /CN=localhost \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
goose example/app_tls.goose
curl --cacert cert.pem https://localhost:8443/
```

- Na serwerze podaj pełny łańcuch, np. `fullchain.pem` i `privkey.pem` z Let's
  Encrypt, i otwórz w zaporze port także dla **UDP**.
- Przeglądarka zaczyna od HTTP/2 i przechodzi na HTTP/3 po nagłówku `Alt-Svc`,
  który gooseberry wysyła sam. Dla HTTP/3 wymaga certyfikatu z zaufanego urzędu.
- Bez HTTP/3 i portu UDP: `gooseberry_tls::load("cert.pem", "key.pem", false)`.
- Nowy certyfikat wczytuje dopiero restart programu.
- Port z TLS nie przyjmuje zwykłego HTTP. Przekierowania z portu 80 nie ma.
- WebSockety idą przez HTTP/1.1, także gdy strona używa HTTP/2 lub 3.
  Przeglądarki robią to same.
- Bez TLS działa też HTTP/2, jeśli klient zacznie od niego od razu (gRPC, `curl
  --http2-prior-knowledge`). Przejścia z HTTP/1.1 (`Upgrade: h2c`), push i 0-RTT nie ma.

## Wiele żądań jednocześnie

Połączenia są zawsze asynchroniczne: jedna nieblokująca pętla (epoll na Linuksie) obsługuje
tysiące otwartych połączeń, także z jednym wątkiem. Handler jest zwykłą funkcją i zajmuje
swój wątek, dopóki się nie skończy. Ile handlerów działa naraz, zależy więc od wariantu:

| | `routes::serve(cfg)` | `routes_workers::serve(cfg)` |
|---|---|---|
| Handlery naraz | jeden | `cfg.workers`; domyślnie 4 na rdzeń, co najmniej 8 |
| Zmienne globalne | wspólne dla wszystkich żądań | **każdy wątek ma własną kopię** |
| Błąd w handlerze, np. indeks poza tablicą | kończy program | klient dostaje 500 (WebSocket kod 1011, gRPC `INTERNAL`), reszta działa dalej |
| Uruchamianie | także `goose app.goose` | tylko `goose build` |

Na serwerze użyj drugiego:

```goose
import gooseberry from "../gooseberry";
import routes_workers;

fn main() { routes_workers::serve(gooseberry::Config { port: 8080, host: "0.0.0.0", .. }); }
```

- Każde żądanie bierze pierwszy wolny wątek, więc wolny handler nie wstrzymuje innych
  połączeń. Dotyczy to też wielu żądań w jednym połączeniu HTTP/2 lub 3 i wywołań gRPC.
- Gdy wszystkie wątki są zajęte, nowe żądania czekają w kolejce. Jeśli handlery długo
  czekają na bazę lub inny serwis, ustaw większe `workers`, np. 64. Każdy wątek, który używa bazy,
  ma własne połączenie z nią.
- Wiadomości jednego WebSocketu i jednego wywołania gRPC są obsługiwane po kolei, ale
  kolejne mogą trafić do różnych wątków. Stan trzymaj w `set_data` albo w bazie, nie w
  zmiennych globalnych: wątki w Goose nie dzielą pamięci. Dlatego przykłady z notatkami
  w zmiennej działają poprawnie tylko z `routes::serve`.

## Ograniczenia

- Bez kompresji odpowiedzi i, w HTTP/1.1, bez `Transfer-Encoding: chunked`
  (odpowiada 501).
- Odpowiedź i ciało żądania są w całości w pamięci: brak strumieniowania.
- ORM nie ma relacji ani leniwego ładowania: łącz tabele przez `db::query`.
- `gooseberry_tls`, `gooseberry_pg` i `gooseberry_mysql` są dla Linuksa i macOS. Na Windows
  zostaje HTTP/1.1, HTTP/2 bez TLS i gRPC (sprawdzone pod Wine z GCC, bez Visual Studio).
- Tylko IPv4. Połączeń może być tyle, na ile pozwala twardy limit plików (`ulimit -Hn`), do 100 000. Ciało żądania i
  wiadomość WebSocket do 1 MB (`Config.max_body`).
- WebSockety bez kompresji (`permessage-deflate`) i podprotokołów.
- Handler jest synchroniczny, bez `async`: długa operacja zajmuje jeden wątek z `workers`.
- Funkcja wołająca `gooseberry::fail`, której nic nie używa, nie skompiluje się:
  Goose sprawdza ją wtedy poza żądaniem.

## Budowa

| Plik | |
|---|---|
| `gooseberry/gooseberry.goose` | żądanie, odpowiedź, dopasowanie tras, obsługa żądań |
| `gooseberry/http.goose` | parser HTTP/1.1 |
| `gooseberry/ws.goose` | WebSockety: uzgadnianie połączenia i ramki |
| `gooseberry/bind.goose` | JSON do i ze structów, generowany w czasie kompilacji |
| `gooseberry/fields.goose` | żądania i odpowiedzi HTTP/2 i 3 |
| `gooseberry/rpc.goose` | gRPC: wywołania, statusy, metadane |
| `gooseberry/pb.goose` | format Protocol Buffers |
| `gooseberry/protogen.goose` | z `.proto` robi structy Goose |
| `gooseberry/net.c` | gniazda, pętla zdarzeń i podział pracy między wątki, w C |
| `gooseberry/h2.c` | HTTP/2 (nghttp2) i strumienie gRPC |
| `gooseberry/streams.h` | wspólna obsługa strumieni HTTP/2 i 3 |
| `gooseberry/routegen.goose` | generator `routes.goose` |
| `gooseberry/db.goose` | ORM: tabele, zapytania, transakcje, migracje |
| `gooseberry/db.c` | połączenia, po jednym na wątek |
| `gooseberry_pg/` | sterownik PostgreSQL (libpq) |
| `gooseberry_mysql/` | sterownik MySQL i MariaDB (trilogy) |
| `gooseberry_tls/tls.c` | TLS (OpenSSL) |
| `gooseberry_tls/quic.c` | QUIC i HTTP/3 (ngtcp2, nghttp3, picotls) |
| `gooseberry/vendor/`, `gooseberry_tls/vendor/` | dołączone źródła bibliotek |

Samo `gooseberry` niczego nie wymaga w systemie: nghttp2 i sfparse (MIT) są dołączone. Biblioteki w
`gooseberry_tls/vendor` są na licencjach MIT i ISC. Teksty licencji są w `vendor/LICENSES`. OpenSSL jest na Apache 2.0.
Klient MySQL w `gooseberry_mysql/vendor` to trilogy od GitHuba (MIT). libpq ma
licencję PostgreSQL, zbliżoną do MIT.

Testy: `python3 tests/test.py`, a dla TLS, HTTP/2 i HTTP/3 `python3
tests/test_tls.py` (po `pip install h2 aioquic`), a gRPC `python3 tests/test_grpc.py` (po `pip install grpcio grpcio-tools`). Bazy: `DB_URLS="postgres://... mysql://..."
python3 tests/test_db.py`, na pustych bazach. Licencja: Apache 2.0.
