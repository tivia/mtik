# MTik 5 — cliente da API do MikroTik RouterOS para Ruby

Reescrita da gem `mtik` (fork tivia, branch `mikweb`) para Ruby 3.3+ / 4.x, pensada para o
mikweb-api, mikweb-realtime, mikweb-message e os demais serviços que falam com milhares de
roteadores.

* **Sem dependências em runtime.** Funciona igual em Puma/Sidekiq (threads) e em
  Async/Falcon (fibers).
* **Não bloqueia sob Fiber Scheduler.** Todo o I/O (DNS, connect, TLS, leitura, escrita)
  usa primitivas não-bloqueantes interceptadas pelo `Fiber::Scheduler`. Dentro de um reator
  Async, enquanto uma fiber espera o roteador, as outras rodam: uma única thread conversa
  com centenas de roteadores ao mesmo tempo.
* **Conexão multiplexada.** Várias fibers/threads podem usar a mesma conexão ao mesmo tempo;
  as respostas são roteadas pela `.tag` de cada comando.
* **Prazos em tudo.** Timeout de conexão, timeout de inatividade e prazo por chamada que
  cancela só aquele comando no roteador (`/cancel`) e mantém a conexão viva.
* **Modelo de falha previsível.** Erro de rede, timeout de inatividade ou violação de
  protocolo fecham a conexão e falham *todos* os comandos pendentes com a mesma exceção.
  Nada é repetido automaticamente porque comandos do RouterOS não são idempotentes.
* **Pool + circuit breaker.** Reaproveita conexões autenticadas e para de martelar roteador
  offline.
* **Segurança.** Senha fora de `inspect` e de logs; palavras vazias são bloqueadas (evita
  injeção de um segundo comando); API `call` valida os nomes de parâmetros; TLS com
  verificação opcional de certificado e TLS 1.2+ por padrão.

## Instalação

```ruby
# Gemfile
gem 'mtik', git: 'https://github.com/tivia/mtik.git', branch: 'claude/optimistic-faraday-w78mqd'
```

## Uso

### API moderna

```ruby
MTik::Connection.open(host: ip, port: 8728, user: 'api', pass: senha,
                      unencrypted_plaintext: true, conn_timeout: 5, cmd_timeout: 30) do |conn|
  # Lista: devolve Array de Hash (só os dados dos '!re'), levanta MTik::TrapError em '!trap'
  conn.call('/ppp/secret/print', query: { name: login }, proplist: %w[.id name profile])

  # Altera
  conn.call('/ppp/secret/set', { '.id' => id, 'disabled' => 'yes' })

  # Comandos que devolvem =ret= (add, count-only)
  novo_id = conn.call_ret('/ip/firewall/address-list/add', { 'list' => 'bloqueados', 'address' => ip_cliente })
  total   = conn.call_ret('/ppp/active/print', { 'count-only' => '' })

  # Prazo só para esta chamada (cancela o comando no roteador, a conexão continua válida)
  conn.call('/tool/ping', { 'address' => '8.8.8.8', 'count' => '3' }, timeout: 10)

  # Streaming (monitor-traffic, listen, interval=...). Retorne :stop para cancelar.
  conn.stream('/interface/monitor-traffic', { 'interface' => 'ether1' }) do |row|
    puts row['rx-bits-per-second']
    :stop if parar?
  end
end
```

Os valores dos parâmetros são enviados como palavras com tamanho prefixado, então um valor
vindo do usuário (ex.: `"x\n?name=y"` ou `"a=b"`) não consegue virar outro parâmetro,
filtro ou comando. Os **nomes** de parâmetro são validados (`[A-Za-z0-9._-]`).

### API clássica (compatível com a 4.x)

Continua funcionando sem mudanças: `get_reply`, `get_reply_each`, `request`,
`request_each`, `send_request`, `wait_for_request`, `wait_for_reply`, `wait_all`,
`fetch`, `update_values`, `os_version`, `close`, `connected?`, `MTik.command`,
`MTik::Reply#find_sentence`, `MTik::Request#cancel`... Traps continuam vindo dentro do
reply. Use `get_reply!` se quiser exceção em trap.

```ruby
conn = MTik::Connection.new(host: ip, port: porta, user: usuario, pass: senha,
                            unecrypted_plaintext: true, cmd_timeout: 30, conn_timeout: 3)
conn.get_reply('/ppp/active/getall', '?service=pppoe', '=.proplist=name,address')
```

### Várias fibers, uma conexão

```ruby
Sync do
  barrier = Async::Barrier.new
  logins.each do |login|
    barrier.async { conn.call('/ppp/active/print', query: { name: login }) }
  end
  barrier.wait
end
```

Os callbacks de um comando sempre rodam na fiber que espera por ele (nunca dentro de outra
fiber que esteja lendo o socket), então um callback pode emitir novos comandos na mesma
conexão.

### Muitos roteadores em paralelo (Async / Falcon)

```ruby
Sync do
  barrier = Async::Barrier.new
  servidores.each do |srv|
    barrier.async do
      MTik::Connection.open(host: srv.ip, user: srv.usuario, pass: srv.senha,
                            unencrypted_plaintext: true, conn_timeout: 5) do |c|
        c.call('/system/resource/print').first
      end
    rescue MTik::Error, SystemCallError, SocketError => e
      { erro: e.message }
    end
  end
  barrier.wait
end
```

### Pool por roteador

```ruby
POOLS = Hash.new do |h, srv|
  h[srv] = MTik::Pool.new(host: srv.ip, port: srv.porta, user: srv.usuario, pass: srv.senha,
                          unencrypted_plaintext: true, size: 3, checkout_timeout: 10,
                          idle_timeout: 120, max_lifetime: 3600,
                          circuit_breaker: { threshold: 3, cooldown: 30 })
end

POOLS[srv].with { |conn| conn.call('/ppp/active/print', proplist: %w[name address]) }
POOLS[srv].stats # => #<data Stats size=3, created=1, idle=1, in_use=0, waiting=0, circuit=:closed>
```

* Conexões quebradas são descartadas e repostas no próximo checkout.
* `MTik::TrapError` / `MTik::LoginError` não descartam a conexão (o roteador respondeu).
* Após `threshold` falhas seguidas de conexão o circuito abre e `with` levanta
  `MTik::CircuitOpenError` imediatamente durante `cooldown` segundos; depois deixa passar
  uma tentativa (half-open).
* Uma conexão já é multiplexada: dimensione o pool para comandos longos em paralelo, não
  para o número de fibers.

Circuit breaker sem pool:

```ruby
BREAKERS = MTik::CircuitBreaker::Registry.new(threshold: 3, cooldown: 30)
BREAKERS.for(srv.ip).call { MTik::Connection.new(host: srv.ip, ...) }
```

## Opções de conexão

| opção | padrão | descrição |
|---|---|---|
| `host` | — | obrigatório |
| `port` | 8728 / 8729 (ssl) | |
| `user` / `pass` | `admin` / `''` | |
| `unencrypted_plaintext` | `false` | login pós-6.43 (senha em texto puro) sem SSL. `unecrypted_plaintext` (grafia antiga) também é aceita |
| `ssl` | `false` | API-SSL |
| `ssl_verify` | `false` | verifica o certificado do roteador (`ssl_ca_file`, `ssl_ca_path`, `ssl_hostname`) |
| `ssl_anonymous` | `false` | api-ssl **sem certificado** no RouterOS (ADH: cifra, mas não autentica) |
| `ssl_min_version` | TLS 1.2 | |
| `conn_timeout` | 60 | segundos para DNS + TCP + TLS |
| `cmd_timeout` | 60 | segundos sem receber nenhum byte enquanto há resposta pendente |
| `encoding` | `'ISO-8859-1'` | charset do roteador; valores são convertidos de/para UTF-8. `'UTF-8'` para RouterOS 7 com nomes UTF-8; `:binary` para bytes crus |
| `max_word_size` | 16 MiB | protege a memória contra respostas malformadas |
| `connect_retries` | 0 | novas tentativas (com backoff + jitter) em erros transitórios de conexão |
| `fetch_version` | `true` | lê `/system/resource` no login; `false` carrega `os_version` sob demanda (um round-trip a menos) |
| `keepalive` | `true` | TCP keepalive agressivo (~2 min) para detectar roteador morto/NAT expirado |
| `logger` | `MTik.logger` | `Logger` opcional; senhas nunca são logadas |

## Exceções

```
MTik::Error (RuntimeError)
├── MTik::LoginError            "Login failed: ..."
├── MTik::TrapError             só nas APIs "bang" (call, call_ret, stream, get_reply!)
└── MTik::ConnectionError       conexão fechada, não reutilize
    ├── MTik::TimeoutError      inatividade (fecha) ou prazo da chamada (não fecha)
    │   └── MTik::PoolTimeoutError
    ├── MTik::ProtocolError
    ├── MTik::FatalError        '!fatal' do roteador
    └── MTik::CircuitOpenError
```

Erros ao **abrir** a conexão continuam sendo `Errno::ECONNREFUSED`, `Errno::ETIMEDOUT`,
`Errno::EHOSTUNREACH`, `Errno::ENETUNREACH`, `SocketError` (DNS), como na 4.x — os
`rescue` existentes (ex.: `MikRotik::Connection.to_connect`) continuam valendo.

## Migração a partir da 4.x

* Requer Ruby >= 3.3 (alvo: Ruby 4.x junto com o Rails 8).
* `MTik::TimeoutError` agora herda de `MTik::ConnectionError` (que herda de `MTik::Error`):
  quem resgata `MTik::Error` continua pegando.
* Queda de conexão durante a leitura vira `MTik::ConnectionError` (mensagem contém
  "reset"/"closed") em vez de `Errno::ECONNRESET` cru.
* Valores são decodificados de ISO-8859-1 para UTF-8 por padrão (igual à branch `mikweb`).
  Quem usava a branch `ruby3` (sem decodificação, ex.: mikweb-message, que faz
  `force_encoding('iso-8859-1').encode('utf-8')` por conta própria) deve remover essa
  conversão **ou** passar `encoding: :binary`.
* Caracteres que não existem no charset do roteador são trocados por `?` em vez de levantar
  `Encoding::UndefinedConversionError`.
* Argumentos vazios (`''`/`nil`) são ignorados em vez de corromperem a sentença.
* `update_values` foi corrigido (antes referenciava variáveis inexistentes).
* A branch `ruby3` dependia de `async`/`async-io`; esta não depende de nada e funciona
  dentro do Async via Fiber Scheduler. Não é preciso mudar nada no mikweb-realtime além de
  subir o Ruby (>= 3.3) e o `async` (2.x recente).

## Testes

```bash
bundle install
bundle exec rake test
```

A suíte sobe um RouterOS falso (`test/support/fake_router.rb`) que fala o protocolo real e
cobre: codificação de tamanho em todas as faixas, login moderno e MD5, traps, charset,
multiplexação de 100 fibers numa conexão, I/O não-bloqueante sob Async, timeouts de
inatividade e por chamada, `!fatal`, queda no meio da resposta, reconexão, pool com threads
e fibers, circuit breaker e vazamento de senha em logs.
