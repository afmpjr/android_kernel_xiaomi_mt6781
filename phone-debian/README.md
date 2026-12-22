# Xiaomi (`fleur`) — Servidor Debian 12 `arm64` + Docker

> **Hardware:** Xiaomi Redmi Note 11S (`fleur`, MT6781, `arm64`, 5,6 GiB RAM) · **SSH:** `ssh fleur-debian` (`192.168.1.36:2222` ou ADB `:2224`) · **Atualizado:** 2026-12-07

## 1. Stacks em `/data/local/srv/` (`30` containers ativos · `0` em erro)

| Stack | Diretório | Containers | URL / Acesso | Estado |
| :--- | :--- | :---: | :--- | :--- |
| **`rent`** | `/data/local/srv/rent` | 14 | `https://rent.scalarup.com` | **Ativo 24/7** (público via Cloudflare) |
| **`edge`** | `/data/local/srv/edge` | 5 | `https://analytics.dev.localhost` (`:3000`), `traefik` (`:80/:443`), `cloudflared-scalarup` | **Ativo 24/7** |
| **`wa-links`** | `/data/local/srv/wa-links` | 5 | `https://wa-links.dev.localhost` (`:8100`), `https://wa-links-api.dev.localhost` (`:8099`), `https://evolution.dev.localhost` (`:8089`) | **Ativo 24/7** |
| **`kaneo`** | `/data/local/srv/kaneo` | 3 | `https://tasks.dev.localhost` (`:5173`), Postgres (`127.0.0.1:54320` via túnel) | **Ativo 24/7** |
| **`alfred`** | `/data/local/srv/alfred` | 2 | `https://alfred.dev.localhost` (`:8030`), `alfred-llm-router` (`127.0.0.1:8031`), `/menu` público em `rent.scalarup.com` | **Ativo 24/7** |
| **`monitor`** | `/data/local/srv/ai-gateways` | 1 | `shared_monitor` (`alert-all.sh` Telegram a cada 15 min) | **Ativo 24/7** |
| **`marble`** | `/data/local/srv/marble` | 0 *(5 parados)* | `https://marble.dev.localhost`, `https://marble-web.dev.localhost`, `https://marble-api.dev.localhost` | **Cold standby** (`docker compose up -d`) |

*(Os 3 gateways LLM `freelm-gateway`, `freelm-gateway-private` e `shared_freellmapi` foram desligados em 2026-12-06 via `stop-ai-gateways-keep-monitor.sh`.)*

## 2. Regras Críticas do Kernel Android `4.19` (`fleur`)
- **`netd` eBPF (`UID >= 10000` bloqueado):** processos que abrem sockets externos/rede (`realtime`, `wa-links`, `wa-links-web`, `cloudflared-scalarup`, `marble_backend`, `marble_queue`) precisam rodar com UID `< 10000` (ex.: `user: "1000:1000"` ou `www-data`).
- **`overlay2` em imagem esparsa `ext4`:** `/var/lib/docker` roda sobre `/data/local/debian/var/lib/docker-data.img` (32 GiB `ext4`, `4K`, `--direct-io=on`), pois `overlayfs` falha sobre `f2fs` com `inlinecrypt`.
- **Autostart no boot Android:** `/data/adb/service.d/99-fleur-debian.sh` -> `start-fleur-server.sh` (monta chroot em `unshare -m` + `pivot_root`, configura `ip rule`/`oem_fwd` e sobe `sshd`, `containerd`, `dockerd`).
- **Permissões:** tudo que o root executa no boot é `root:root` sem escrita de grupo/outros; o log de boot fica em `/data/adb/fleur-boot.log` e o tarball do rootfs (só reinstalação) em `/data/local/debian-scripts/`. Instaladores enviam por `stdin` direto ao destino (`lib-fleur-adb.sh`), sem passar por `/data/local/tmp`. Aplicar: `./install-fleur-hardening.sh`. Limitação: o Magisk autoriza `su` ao usuário `shell`, então quem tem `adb shell` ainda obtém root por essa via.
- **Supervisão do SSH:** `fleur-sshd-guard.sh` religa só o `sshd` (a cada 30 s; log em `/var/log/fleur-sshd-guard.log`). Com o Docker saudável, `start-fleur-server.sh` nunca reinicia `dockerd`/`containerd`. Instalação sem reboot: `./install-fleur-sshd-guard.sh`.
- **Aviso de boot no Telegram:** `fleur-boot-notify.py` envia pelo bot do Alfred (`/root/.config/alfred/telegram.env`) uma mensagem por `boot_id`: hora do boot em Europe/Dublin (o fuso do sistema não muda), `sshd`, containers rodando/esperados (restart policy diferente de `no`) e os não saudáveis. Espera até 5 min pelos serviços e tenta enviar por até 1 h; log em `/var/log/fleur-boot-notify.log`. Instalação sem reboot: `./install-fleur-boot-notify.sh`; testes: `python3 -B test_fleur_boot_notify.py`.
- **Pastas do Android:** `/sdcard` no Debian é um bind de `/data/media/0` e `/root/profile/` tem um link por pasta padrão (`downloads`, `dcim`, `documents`, …). Como há PIN, após um reboot o conteúdo só abre depois do primeiro desbloqueio do aparelho. Atenção: apagar via `/sdcard` apaga os arquivos do Android (inclusive em um `rm -rf` do rootfs com o bind montado). Aplicar sem reboot: `./install-android-folders.sh`.

## 3. MOTD Cockpit & Prompt
- Script dinâmico em `/etc/update-motd.d/10-xiaomi-status` ([10-xiaomi-status](10-xiaomi-status)), instalado via [install-xiaomi-motd.sh](install-xiaomi-motd.sh) e testado em PTY SSH real via [verify-xiaomi-motd.sh](verify-xiaomi-motd.sh).
- Bateria no MOTD: a pausa do battery-guard aparece verde (`USB (guard)`) a partir de 70%; abaixo disso, descarregando, fica amarelo, e abaixo de 30% vermelho com alerta.
- `PrintMotd no` e `PrintLastLog no` em `/etc/ssh/sshd_config.d/99-fleur.conf`; Starship (`/root/.config/starship.toml`) mapeia `localhost -> xiaomi` sem alterar o hostname do Android.

## 4. Índice dos Scripts (`phone-debian/`)
- **Base / Boot:** `mount-debian.sh`, `setup-debian-docker.sh`, `start-fleur-server.sh`, `99-fleur-debian.sh`, `enter-debian.sh`, `verify-e2e.sh`, `fleur-status.sh`.
- **Rent:** `sync-rent-staging.sh`, `up-rent-staging.sh`, `restore-rent-staging.sh`, `smoke-rent-staging.sh`, `sync-rent-prod-xiaomi.sh`, `sync-rent-storage-xattrs.sh`, `cutover-rent-to-xiaomi.sh`, `verify-rent-xiaomi.sh`, `verify-rent-e2e-browser.cjs`.
- **Rent staging (travado):** `sync-rent-staging.sh`, `up-rent-staging.sh`, `restore-rent-staging.sh` e `sync-rent-storage-xattrs.sh` escrevem no mesmo destino da produção e se recusam a rodar quando há `Caddyfile.fleur-prod` nele ou a checagem por SSH falha (HC-369, HC-373, HC-374).
- **Rent cutover (travado):** a migração terminou; `cutover-rent-to-xiaomi.sh`, com ou sem `--from-saved-snapshot`, usa a mesma trava e se recusa a rodar sobre a produção (HC-375).
- **Rent prod (frontend):** `sync-rent-prod-xiaomi.sh` constrói a imagem `arm64` no notebook, envia por `docker save | ssh docker load` e troca com `up -d --no-build`; nunca construir no celular. Antes da troca cria `routerent-frontend:rollback-<UTC>` (HC-366).
- **WA-Links:** `sync-and-build-walinks-xiaomi.sh`, `cutover-walinks-to-xiaomi.sh`, `verify-walinks-xiaomi.sh`.
- **Kaneo & Edge/Nomes:** `setup-and-cutover-kaneo-xiaomi.sh`, `xiaomi-kaneo-backup.sh`, `setup-and-cutover-umami-proxy-xiaomi.sh`, `configure-xiaomi-local-names.sh`, `verify-xiaomi-hostnames.sh`.
- **Alfred monitor (Slack task threads):** `setup-alfred-monitor-xiaomi.sh` (`alfred-monitor` via `docker-compose.override.yml`; set `ALFRED_SRC_DIR` to a checkout containing ALF-23).
- **Marble / Monitor / MOTD:** `setup-marble-xiaomi.sh`, `verify-marble-xiaomi.sh`, `stop-marble-xiaomi.sh`, `setup-ai-gateways-and-monitor-xiaomi.sh`, `verify-ai-gateways-xiaomi.sh`, `stop-ai-gateways-keep-monitor.sh`, `10-xiaomi-status`, `install-xiaomi-motd.sh`, `verify-xiaomi-motd.sh`.
- **Android Host / Energia / Firewall / Updates:** `tune-android-server.sh` (desativa BT/NFC, ambient display, animações e 30 pacotes não essenciais no host LineageOS preservando Wi-Fi/NetworkStack/Telephony/MediaProvider), `98-fleur-battery-guard.sh` + `install-battery-guard.sh` (daemon Magisk `service.d` com histerese `75%–95%` via `/sys/class/power_supply/battery/charging_enabled`), `fleur-firewall.sh` + `install-fleur-firewall.sh` (chains `FLEUR-LAN-GUARD`/`FLEUR-LAN6-GUARD` em `INPUT` e `DOCKER-USER` liberando `wlan0` só para `192.168.1.61` e resgate SSH `:2222` por chave na sub-rede LAN), `xiaomi-update-watch.sh` + `install-xiaomi-update-watch.sh` (vigia semanal de atualizações APT/Claude/AGY/Docker com alerta no Telegram, zero auto-upgrade).
- **Alfred, `kaneo-dispatch` & `asv` no Xiaomi:** `setup-alfred-cli-xiaomi.sh` (sincroniza `AGENTS.md`, 22 perfis `~/.claude/agents/`, `ai-memory/`, `scripts/` e `kaneo` CLI), `setup-alfred-app-xiaomi.sh` (build `arm64` enxuto `alfred-assistant` `:8030` + `alfred-llm-router` `:8031` sem `data/models` 2.6 GB), `install-alfred-routes-xiaomi.sh` (`https://alfred.dev.localhost` e público `/menu` via `rent.scalarup.com`), `alfred-telegram-bridge.py` (`typing` + recibo imediato + `360s`) + `start-alfred-bridges-xiaomi.sh` + `install-alfred-bridges-xiaomi.sh` (`alfred-telegram-bridge` e `alfred-slack-bridge` em `/root` chamando `agy`), `setup-kaneo-dispatch-xiaomi.sh` + `start-kaneo-dispatch-xiaomi.sh` (espelha repositórios em `/data/local/projects`, configura `mem-guard`, `finops_quota_collector` + `token-watch` + `kaneo-dispatch --watch --interval 60`), `setup-asv-xiaomi.sh` (instala `asv` e sincroniza `/data/local/ai-session-vault`), `setup-dev-toolchain-xiaomi.sh` (`make`, `libatomic1`, `Node v26.13.1`, `npm 11.20.0`, `Bun 1.4.2`).

## Alfred access and approvals (ALF-43)

Claude has no shell or file tool of its own. Every action goes through `alfred_tools.py`
(an MCP server inside the bridge), classified by `alfred_policy.py`:

- **Runs directly:** recognised read-only commands (system, Docker ps/logs, git reads,
  Android host reads through `nsenter -t 1`), web search, kaneo read/create/comment
  without assignee, status or `@mention`, and writes under `/tmp/alfred-work`.
- **Needs Antonio's button** (5 minutes, fails closed): everything else, including any
  write elsewhere, container changes, git commit/push/merge/pull, kaneo dispatch/assign/move,
  `curl`, shell expansions and globs.
- **Refused:** reading secret files, process environments and private Android app data.

The card restates, in Portuguese, the action, target, effect and whether it can be undone
(from fixed rules in `alfred_policy.describe`), then Claude's own understanding and declared
origin, the content read earlier in that message, and the exact command. A call that needs
approval without `understanding` and `origin` is refused. The declared origin is Claude's
word; the list of content read is observed by the bridge.

Slack accepts only the IDs in `ANTONIO_USER_IDS` (`slack.env`); empty means nobody.
Audit: `/var/log/alfred-audit.log` (JSON lines).

Residual risk: web pages, logs and cards can carry injected instructions. They cannot
perform a gated action without the button, but can influence what is read, searched on
the web or written to kaneo. An approved command runs as root without a sandbox, so it
can reach anything, including the API key: read it before approving. Output redaction is
pattern based and is not a guarantee.
