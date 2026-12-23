# AGENTS.md

## Project

EduScout unifica ofertas de trabajo académico (cargos docentes y concursos académicos) de
instituciones de educación superior chilenas en un buscador filtrable. El backend scrapea las
páginas de las instituciones (axios/Cheerio vía adaptadores por fuente), consolida en
PostgreSQL y expone una API; el frontend (Next.js) es una SPA que consume esa API. El
despliegue de producción son 2 VMs `VM.Standard.E2.1.Micro` (Oracle Cloud Always Free)
con Docker Compose en topología split (`eduscout-db`: solo PostgreSQL;
`eduscout-app`: backend + frontend + nginx), dominio `eduscout.cl` vía Cloudflare (DNS only).

## Stack

- **Backend:** NestJS 11, PostgreSQL 17, Drizzle ORM, Bun
- **Frontend:** Next.js 16, React 19, Tailwind CSS v4, Bun
- **All UI text, seed data, and Swagger descriptions are in Spanish**

## Quick Reference

Todos los comandos se ejecutan en el directorio del submódulo correspondiente.

Backend (`eduscout-back/`):

- **Dev server**: `bun run start:dev` (requiere Postgres: `bun run docker:up`)
- **Build**: `bun run build`
- **Start prod**: `bun run start:prod`
- **Test**: `bun test`
- **Lint**: `bun run lint`
- **Typecheck**: `bun run typecheck`
- **Migraciones/seed**: `bun run db:migrate`, `bun run db:seed`

Frontend (`eduscout-front/`):

- **Dev server**: `bun run dev` (puerto 3000)
- **Build**: `bun run build`
- **Start prod**: `bun run start`
- **Lint**: `bun run lint`
- **Typecheck**: `bun run typecheck`

## Architecture

Monorepo raíz con submódulos git independientes (pipelines y repos propios):

- `eduscout-back/` — API NestJS: módulos `sources`, `jobs`, `scraping`, `database` (Drizzle + `postgres`).
- `eduscout-front/` — Next.js App Router (`src/app/...`), API consumida server-side.
- `deploy/` — infraestructura de producción: `docker-compose.app.yml` + `docker-compose.db.yml` (split), `nginx.conf` (80/443 →
  `frontend:3000`, `backend:3001`), `terraform/` (VM Oracle), scripts y timers systemd.
- Producción: nginx (Let's Encrypt) → frontend Next standalone → backend NestJS → PostgreSQL 17.
  PostgreSQL corre en la VM `eduscout-db` (solo `5432` alcanzable desde el CIDR de la VCN
  `10.0.0.0/16`); backend/frontend/nginx en `eduscout-app`. Solo 80/443 y 22 (SSH) expuestos.

## Conventions

- Todo texto visible (UI, seed, Swagger) está en español.
- Uso de Bun como gestor y runtime; ESLint 9 con config flat (`eslint.config.mjs`).
- La API del backend se sirve bajo el prefijo `/api/`.
- Los commits siguen Conventional Commits (feat/fix/chore/docs).

## Testing

- Backend: `bun test` (jest config en `package.json`, tests en `src/**/*.spec.ts`).
- Frontend: sin suites de tests.

## Gotchas

- **Migraciones custom (drizzle-kit)**: para migraciones de SOLO SQL (cambios de datos, no de
  schema) usar `bunx drizzle-kit generate --custom --name <slug>` y rellenar el `.sql`. OJO:
  drizzle-kit solo aplica entradas del journal con `when` mayor al último aplicado en la DB — si
  interpolas/cambias timestamps (`when`) de migraciones previas, actualízalos para mantener el orden.
- **Cron de scraping en prod**: `SCRAPING_CRON_ENABLED=true` en `deploy/.env` (F2 validado:
  12/12 fuentes OK desde el VPS, decisión 2a, corrida diaria 06:00 America/Santiago).
  La imagen se construye vía CI en cada push a `main`.
- **`NEXT_PUBLIC_API_URL`**: horneada en el build del Dockerfile (`http://backend:3001`, red interna).
- **Arranque prod backend**: `bun dist/src/main.js` (el bundle queda en `dist/src/`, no `dist/`).
- **Fuentes del frontend**: los woff2 viven en `eduscout-front/src/app/fonts/` y se cargan con
  `next/font/local`. No volver a `next/font/google`: descargaba las fuentes en cada build y el CI
  fallaba de forma intermitente con `Module not found: @vercel/turbopack-next/internal/font/google/font`.
- **Ofertas vencidas y desaparecidas**: al final de cada scraping se ejecuta
  `deactivateExpired()` (`deadline < now()`) y, por fuente, `deactivateMissingForSource()`
  cuando la corrida fue exitosa y trajo ofertas: las que ya no aparecen quedan `is_active = false`.
  Esas ofertas salen de los listados, del sitemap y del JSON-LD `JobPosting`.
- **Salud del scraping**: además del informe diario, `ScrapingService` evalúa cada corrida contra
  las anteriores (error de fuente, 0 ofertas o caída > `SCRAPING_HEALTH_DROP_THRESHOLD` respecto
  del promedio de hasta 3 corridas exitosas) y avisa por Telegram. El último informe incluye
  `healthIssues` y el panel admin los muestra. Config: `SCRAPING_HEALTH_DROP_THRESHOLD` (0.5),
  `SCRAPING_HEALTH_MIN_BASELINE` (4).
- **Búsqueda libre**: texto completo en español con índice GIN `jobs_search_vector_idx` (título y
  departamento peso A, empresa B, descripción/requisitos C), AND entre palabras, sinónimos
  académicos (`common/db/job-search.ts`) y fallback trigram para palabras parciales/subcadenas.
  Las keywords de alertas conservan su semántica OR en `buildAlertMatchConditions`.
- **Duplicados**: `jobs.dedupe_key` (título + institución + ciudad normalizados), `apply_url_key`
  (URL sin tracking) y `canonical_job_id`. Al final de cada scraping `reconcileDuplicates()`
  agrupa activas por ambas huellas y deja visible solo la canónica (menor ID); listados, conteos,
  sitemap y matches de alertas usan solo canónicas. El detalle de un duplicado redirige a la
  canónica. Ofertas existentes reciben sus huellas en el primer scraping posterior a la migración
  `0026`.
- **Correo y alertas**: los postulantes nuevos deben verificar su correo (`POST
  /api/candidates/verify-email`, token 24 h) antes de crear/editar/reactivar alertas; el
  notificador solo envía correo a correos verificados y no suprimidos. Cada correo incluye enlace
  de baja (`/baja?token=…`) y cabeceras `List-Unsubscribe`/`List-Unsubscribe-Post` hacia
  `POST /api/candidates/unsubscribe/:token`. Un rechazo SMTP 5xx (rebote duro) suprime el correo
  (`email_suppressed_at`). Los postulantes pueden elegir resumen `instant` (cada scraping) o
  `weekly` (cron lunes 08:00 America/Santiago). En cada scraping el matching evalúa las ofertas
  activas y canónicas que aún no tienen match para la alerta (`NOT EXISTS` sobre
  `alert_matches`), así que nuevas ofertas, cambios, reapariciones y duplicados promovidos a
  canónicos gatillan la alerta sin depender de `scrapedAt` ni repetir avisos ya enviados.
- **DNS de correo (OCI Email Delivery)**: además del DKIM (CNAME) y SPF
  (`v=spf1 include:rp.oracleemaildelivery.com ~all`) de `deploy/terraform/email.tf`, crear el
  registro `_dmarc.eduscout.cl` TXT con `v=DMARC1; p=none; rua=mailto:no-reply@eduscout.cl` y
  endurecer a `quarantine` cuando los reportes estén limpios. `SMTP_FROM` debe ser el remitente
  aprobado (`ACCEPTED`/`email_sender_address`).
- **Código postal**: `jobs.postal_code` (migración `0020`) se extrae de `ubicacion.codigoPostal` en
  los adapters de `trabajando.cl` y Santo Tomás; alimenta el `PostalAddress` del JSON-LD. Cuando
  la fuente no lo publica, el frontend usa el código comunal de
  `eduscout-front/src/lib/chile-postal-codes.ts` (aproximación, no dirección exacta).
- **Dirección**: `jobs.street_address` (migración `0022`) se extrae de `ubicacion.direccion` en
  esos mismos adapters y se usa como `streetAddress` del JSON-LD. La región se deduce de la
  ubicación en `JobsRepository.upsert` cuando el adapter no la informa (la explícita manda).
- **GHCR**: los paquetes (`eduscout-back`, `eduscout-front`) son públicos; el pull anónimo requiere
  intercambiar un bearer token (`https://ghcr.io/token?scope=repository:...:pull`).
- **Oracle/Terraform**: shape A1 free = 4 OCPU/24 GB totales por tenant; regiones con un solo AD
  (Santiago) y "out of host capacity" común → reintentar (`deploy/terraform/retry.sh`, 15 min).
- **iptables de Ubuntu en Oracle**: las imágenes bloquean 80/443 por defecto aun con la security
  list abierta; requiere `iptables -I INPUT ... -j ACCEPT` + `netfilter-persistent save`.
- **Backups de DB cifrados (VM db)**: nightly 04:00 UTC vía `deploy/scripts/backup-db.sh` → GPG
  AES256. Passphrase en `/opt/eduscout/deploy/.backup-gpg-passphrase` (root 600); copia local
  gitignored en `deploy/.backup-gpg-passphrase`. Decifrar: `gpg --batch --decrypt --pinentry-mode
  loopback --passphrase-file <pass>` (ver `PLAN_TRABAJO.md`).
- **Residuo pre-split en app VM**: ~~todavía hay un `deploy-db-1` + timer `eduscout-deploy-db`
  corriendo en `eduscout-app`~~ → LIMPIADO 16/09 noche (timer/service disabled, contenedor
  removido; volumen `deploy_postgres_data` conservado, DB residual estaba vacía).
- **Bot de Telegram local vs prod**: `eduscout-back/.env` (dev) usa el MISMO `TELEGRAM_BOT_TOKEN`
  que prod → si corres `bun run start:dev` mientras el bot de prod hace polling, Telegram
  responde `409 Conflict` (doble `getUpdates`) cada ~60s. Correr solo una instancia a la vez o
  usar un token de prueba local.
- **Medición de audiencia (sin analítica de terceros)**: nginx escribe el access log en
  `deploy/logs/nginx/` (bind mount en `docker-compose.app.yml`); los reportes se generan con
  `deploy/scripts/log-report.sh` (goaccess en Docker, `--ignore-crawlers`). La atribución de
  registros vive en `candidates.acquisition_*` (migración `0018`) y se captura en el navegador
  (`eduscout-front/src/lib/attribution.ts`, ventana de 30 días). La CSP la emite el proxy de
  Next.js (`eduscout-front/src/proxy.ts`) con un nonce nuevo por request y
  `script-src 'self' 'nonce-…' 'strict-dynamic'`; GA/Plausible cloud no funcionarían sin añadirlos
  ahí. nginx no define CSP para las páginas (solo para `/reportes/`).
  OJO: `logs/nginx` debe ser `root:ubuntu 775` — nginx corre con `cap_drop: ALL` y no puede
  crear el log en un directorio ajeno (`[emerg] open() ... Permission denied` en `nginx -s
  reopen`); `deploy.sh` (`prepare_logs`) lo deja así en cada corrida.
  El reporte se ve en `https://eduscout.cl/reportes/` (Basic Auth, `logs/.htpasswd` no
  versionado; el timer `eduscout-log-report` lo regenera a diario).
