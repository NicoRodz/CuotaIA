# Gestor de puertos en CuotaIA: diseño

Diseño para que Nico lo revise (19-oct-2026). La implementación va por slices (sección 10).

## 1. Empaquetado

**Decisión:** un segundo `NSStatusItem` en el mismo proceso, con el código aislado en `Sources/Port*.swift` y un controlador propio (`PortsMenuController`). Comparte build.sh, la firma, el LaunchAgent y `Notifier`. No comparte el timer ni el panel.

Alternativas descartadas:
- **App aparte:** duplica build, firma y LaunchAgent solo para aislar fallos.
- **Sección en PanelUI:** mezcla cuotas con procesos en un archivo que ya tiene 624 líneas y obliga a abrir el panel para lo que es un menú de acciones.

Consecuencia: lo que lance CuotaIA no debe morir cuando launchd reinicie el agente. Todo lanzamiento usa `POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT`, y el plist de LoginItem.swift agrega `AbandonProcessGroup=true`.

## 2. Detección

**Decisión:** libproc dentro del proceso. lsof queda solo como oráculo de verificación. lsof cuesta un fork+exec (~100–400 ms) y además necesita `ps` para argv y cwd. libproc no hace fork (estimo 5–30 ms; se mide en el slice 1) y entrega pid, pgid, uid, inicio, cwd y argv en una sola pasada.

Receta:
1. Llama a `proc_listallpids`. Por cada pid, `proc_pidinfo(PROC_PIDLISTFDS)`. Por cada fd `PROX_FDTYPE_SOCKET`, `proc_pidfdinfo(PROC_PIDFDSOCKETINFO)`. Quédate con los `SOCKINFO_TCP` que tengan `tcpsi_state == TSI_S_LISTEN`. `insi_lport` viene en network byte order.
2. Solo para los pids con listener: `PROC_PIDTBSDINFO` (ppid, pgid, uid, `pbi_start_tvsec/usec`), `PROC_PIDVNODEPATHINFO` (cwd), `proc_pidpath` y `sysctl KERN_PROCARGS2` (argv y env).
3. Si alguna macro no se importa a Swift, defínela con el valor de `sys/proc_info.h`.

Los pids de otro usuario dan EPERM, igual que lsof sin root. Si un puerto esperado no tiene dueño visible, un `connect` a loopback dice si está "ocupado por un proceso no visible" o "libre".

**Refresco:** escaneo en una cola utility cada 15 s y otro en `menuWillOpen`, que pinta el último snapshot y actualiza cuando llega el nuevo. El timer va en `RunLoop.main` con modo `.common`, porque el modo default se pausa mientras el menú está abierto. Solo TCP.

**Normalización:** dedup IPv4/IPv6 por (pid, puerto). `exposure = .lan` si algún bind es `0.0.0.0`, `::` o una IP que no es loopback. Si varios pids comparten un puerto (workers), se muestran en una fila "×N". La identidad es `ProcIdentity(pid, startMicros)`, nunca el pid solo.

## 3. Proyecto y categoría

- **Launcher:** sube por ppid hasta que el padre sea un shell, `tmux`/`screen`, una terminal o editor (Terminal, iTerm2, Ghostty, Code Helper) o launchd. El hijo de ese padre es el launcher (`npm run dev`, `bench start`).
- **Proyecto:** desde el cwd del launcher, sube hasta `$HOME` buscando `.git, package.json, pyproject.toml, Cargo.toml, go.mod, Gemfile, compose.yaml, Procfile`. El marcador más cercano da la raíz y el nombre.

| Categoría | Regla | Acciones |
|---|---|---|
| Dev | tiene proyecto, o es un runtime (node, bun, python, ruby, go…) bajo `$HOME` | todas |
| Servicio | brew services (binario en Cellar, ppid 1, plist `homebrew.mxcl.*`), Docker, DB por nombre | detener o reiniciar con su gestor |
| App | ruta dentro de un `.app` | abrir, copiar URL, salir (`NSRunningApplication.terminate`) |
| Sistema | `/System`, `/usr/libexec`, ControlCenter, rapportd | solo ver, en un submenú colapsado |

## 4. Registro de proyectos

Vive en `~/Library/Application Support/CuotaIA/proyectos.json`, con escritura atómica (tmp + rename), permisos 0600 y `schemaVersion: 1`.

```swift
struct ProjectRecord: Codable {
  var id: UUID; var name: String; var cwd: String
  var commandLine: String       // quoting POSIX, editable
  var shellMode: ShellMode      // .login (-l) | .interactive (-il)
  var env: [String: String]     // filtrado
  var expectedPorts: [UInt16]
  var openURL: String?          // override: Frappe elige el sitio por Host
  var source: Source            // .inferred | .pinned | .wrapper
  var pinned: Bool; var lastSeen: Date; var lastLaunch: Date?
  var managed: ProcIdentity?    // solo si lo lanzó CuotaIA
}
```

**El comando se captura por las dos vías:**
- **Inferida:** cada escaneo registra o actualiza el launcher Dev. El merge es por cwd + `commandLine` y los puertos nuevos se suman. Un registro no fijado expira tras 30 días sin verse.
- **Explícita:** "Fijar", "Editar comando…" y el wrapper `CuotaIA --ports-run -- <cmd>` (alias `prun`). El wrapper registra el comando y hace `execvp` en la misma terminal: captura exacta sin cambiar hábitos.

El normalizador convierte `node …/npm run dev` en `npm run dev` (igual con pnpm, yarn, npx y bun). Para el env hay una lista blanca ampliable (`PORT, HOST, NODE_ENV, RAILS_ENV, DJANGO_SETTINGS_MODULE, VIRTUAL_ENV`) y una lista negra que siempre gana (`/TOKEN|SECRET|KEY|PASS|AUTH|COOKIE/i`).

## 5. Lanzar, matar y reiniciar

**Lanzar:** `posix_spawn` de `<shell de getpwuid> -l -c 'cd <cwd> && exec <commandLine>'`, o `-il` si `shellMode` es interactivo. stdin a `/dev/null` y la salida en append a `~/Library/Logs/CuotaIA/puertos/<slug>.log`, que rota a los 5 MB. Env del agente + `record.env`. Cuenta como éxito si en 20 s algún proceso con `pgid == pid lanzado` escucha en un `expectedPort`. Si no, notificación con "Ver log".

**Relanzar en Terminal:** escribe `<slug>.command`, le da `chmod +x` y lo abre con `open`. No usa AppleScript porque su permiso de Automatización se pierde en cada build ad-hoc.

**Matar:**
1. Objetivo: el grupo del launcher si es seguro (`pgid > 1`, distinto de `getpgrp()`, líder vivo que no sea shell, terminal ni tmux, mismo uid). Si no es seguro, el subárbol del listener.
2. Guarda las identidades de todos los miembros.
3. Manda SIGTERM y reverifica la hora de inicio antes de cada señal.
4. Cada 200 ms, hasta 3 s, revisa si el puerto quedó libre y los miembros terminaron.
5. Vuelve a verificar y manda SIGKILL a los que sigan vivos.

**Reiniciar** es matar + lanzar desde el registro. Si el proceso venía de una terminal, queda en segundo plano con log, y el ítem del menú lo avisa. **Servicios:** `brew services stop|restart` con ruta absoluta. Docker: `POST /containers/{id}/stop|restart`.

## 6. Sonda "qué contiene"

Solo a loopback (así no salta el permiso de Red local), máximo 4 en paralelo, con cache por identidad + puerto.
1. Las DB identificadas por nombre de proceso (postgres, mysqld, redis-server, mongod) no se sondean: Redis trata un request HTTP como ataque.
2. Socket crudo, no URLSession, para evitar ATS, proxies y redirecciones. Connect con 300 ms y 150 ms de espera por un banner (SSH, MySQL).
3. Sin banner: `GET / HTTP/1.0` con `Host: localhost:<port>`, leyendo hasta 64 KB o 500 ms. Si la respuesta empieza con `0x15 0x03` es TLS y la URL pasa a `https`.
4. `ProbeParser.parse(Data) -> ProbeResult` es una función pura. Extrae status, `<title>`, `Server`, `X-Powered-By` y el framework por firma: Vite `/@vite/client`, Next.js `/_next/`, Frappe `/assets/frappe/`, Django por la cookie `csrftoken`, Flask `Werkzeug`, FastAPI `uvicorn`, Express por `X-Powered-By`, Rails `Puma`, Jupyter `TornadoServer`.

**Docker:** si el dueño es `com.docker.backend` o `vpnkit`, consulta `GET /containers/json` por el socket Unix (`~/.docker/run/docker.sock`, `/var/run/docker.sock` u `~/.orbstack/run/docker.sock`), con cache de 10 s. De ahí salen el contenedor, la imagen y las labels `com.docker.compose.project` y `…working_dir`; esta última es el cwd para `docker compose up -d <service>`. No usa el CLI porque el PATH del LaunchAgent no lo encuentra.

## 7. UI

NSMenu nativo: navegación con teclado incluida y menos código que un panel. El ícono es el SF Symbol `network` con la cantidad de puertos Dev, más un punto si hay un Dev expuesto en LAN o un proyecto fijado caído.

```
Proyectos
  ● 5173  cuotaia-web · Vite · "CuotaIA" · LOCAL  ▸
  ● 8000  zecore · Frappe · LAN                    ▸
  ○ api-demo · :3000 detenido                      ▸
Servicios
  ● 5432  postgresql@16 (brew)                     ▸
  ● 6379  redis · docker zecore-redis-1            ▸
Apps ▸   Sistema ▸   Refrescar   Carpeta de logs
```

Cada fila abre un submenú con datos deshabilitados (título, Server, pid ×N, uptime, comando, cwd) y las acciones Abrir, Copiar URL, Reiniciar, Matar, Relanzar en Terminal, Ver log, Mostrar en Finder, Fijar, Editar comando… y Editar URL…. Una fila detenida muestra Lanzar. `NSAlert` pide confirmación para Servicio, App y LAN; para Dev no, porque queda relanzable.

## 8. Verificación sin tests

La lógica es pura sobre `PortSnapshot` (listeners + procesos), que entrega `LivePortSource` (libproc) o `FixturePortSource` (JSON).

| Modo | Qué prueba |
|---|---|
| `--ports-scan [--json] [--timing]` | scanner y costo |
| `--ports-lsof-diff` | pares (pid, puerto) contra `lsof -nP -iTCP -sTCP:LISTEN -F pn`; exit 1 si difieren |
| `--ports-selftest` | `fixtures/ports/`: parser (`*.http` → `*.expected.json`), normalizador, clasificador, merge y filtro de env |
| `--ports-probe <port>` | sonda en vivo |
| `--ports-render <snapshot.json>` | el menú como texto |
| `--ports-kill <port> --dry-run` | a quién llegaría cada señal |
| `scripts/ports-e2e.sh` | levanta `python3 -m http.server 8765 --bind 127.0.0.1` y hace escaneo, título, matar, relanzar y reinicio del LaunchAgent; el relanzado debe seguir vivo |

Fixtures obligatorios: PID reusado (no se mata), duplicado v4/v6, ControlCenter en 5000/7000, worker hijo de `npm`, Docker y un grupo con líder zsh (que debe caer al subárbol). Sabotea cada arreglo a mano hasta ver el selftest en rojo, y commitea antes de sabotear.

## 9. Riesgos y datos faltantes

| Riesgo | Mitigación |
|---|---|
| Matar la terminal o tmux por pgid | guardas del paso 1 de la sección 5 + `--dry-run` |
| PID reusado | `ProcIdentity` antes de cada señal |
| Los relanzados mueren al reiniciar el agente | SETSID + AbandonProcessGroup; lo prueba el e2e |
| Relanzado sin nvm/pyenv | `shellMode`, log y Relanzar en Terminal |
| La sonda tiene efectos laterales | solo `GET /`, sin DB, desactivable por registro |

Datos faltantes:
- Entitlements: asumo que no hay sandbox. Con sandbox, libproc falla.
- Modo del Timer en StatusBarController.swift:39: si es default, las cuotas también se congelan con un menú abierto.
- Si `Notifier` admite acciones.

## 10. Slices para Sonnet

Cada slice compila con build.sh, agrega como máximo 2 archivos y cierra con su modo CLI en verde y la salida pegada.
1. `PortScanner.swift` + `--ports-scan` y `--ports-lsof-diff`. Listo cuando el diff da 0 con tres servidores arriba y el tiempo está medido.
2. `PortModel.swift`: enriquecimiento, launcher, proyecto, categoría, dedup, snapshot, fixtures y `--ports-selftest`.
3. `PortsMenuController.swift`: menú de solo lectura (Abrir, Copiar URL, Finder) + `--ports-render`.
4. `PortProbe.swift`: socket, banner, parser y firmas.
5. `PortRegistry.swift`: `proyectos.json`, captura, Fijar, Editar, expiración y filtro de env.
6. `PortActions.swift`: matar, lanzar, reiniciar, logs, `--dry-run`, e2e y `AbandonProcessGroup`.
7. `DockerPorts.swift` + brew services.
8. `--ports-run`, Relanzar en Terminal y aviso de proyectos fijados caídos.

## 11. Preguntas abiertas para Nico

1. Al reiniciar algo que corre en una terminal, ¿lo paso a segundo plano con log (propuesta) o siempre abro Terminal?
2. ¿nvm y pyenv se cargan en `.zprofile` o en `.zshrc`? Eso define si el default es `-l` o `-il`.
3. Si se cae un proyecto fijado, ¿solo aviso (propuesta) o lo relanzo?
4. ¿Te sirve matar los Dev sin confirmación?

## 12. Decisiones cerradas con precedente

Cerradas con precedente de la comunidad. Se implementan tal cual y reemplazan lo que digan las secciones 5, 7 y 11 donde choquen.

1. **Proceso lanzado en una terminal ajena** (no lo lanzó la app): se ofrece Cerrar y Copiar comando. Si hay comando y cwd registrados, también «Relanzar en segundo plano», con NSAlert de confirmación. Lo relanzado queda adoptado: lo lanzó la app. Nunca se abre Terminal.app (patrón LeftOpen, Overmind, PM2). Esto reemplaza «Relanzar en Terminal».
2. **Fijado caído:** por defecto solo notificación y estado «caído» con la acción Lanzar (PortKiller). El auto-relanzado es opt-in por proyecto y solo para procesos lanzados por la app. Backoff de 1, 2, 4, 8 y 16 s, con tope de 30 s y máximo 5 intentos. Se considera estable tras 30 s de uptime. Después pasa a «Fallido» con notificación. Un cierre manual cancela el auto-relanzado (Docker, process-compose).
3. **Matar:** SIGTERM al grupo de procesos del launcher. Se verifica PID y hora de inicio antes de cada señal (anti-reuso; hay un fixture de PID reusado). Si a los 5 s el puerto sigue abierto, la fila ofrece «Forzar (SIGKILL)», un segundo gesto explícito al estilo LeftOpen. Dev sin confirmación. Confirmación siempre para Sistema, root, UID ajeno y launchd con KeepAlive. brew services se detiene con `brew services stop`.
4. **Lanzar:** shell de login (`zsh -l -c`, porque `~/.zprofile` solo carga brew shellenv), sesión propia (`POSIX_SPAWN_SETSID`) y log en `~/Library/Application Support/CuotaIA/logs/`. Debe sobrevivir a un reinicio de la app.

Respuestas a la sección 11: 1 pasa a segundo plano con log; 2 default `-l`; 3 solo aviso, auto-relanzado opt-in; 4 sí, sin confirmación para Dev.
