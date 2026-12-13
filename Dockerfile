# ─────────────────────────────────────────────────────────────
# Stage 1: fuente oficial del binario cscli
# Se toma directo de la imagen que publica crowdsecurity, sin
# vendorizar ningún .deb en este repo. Cada build "tira" de lo
# que esté publicado como :latest en ese momento.
# ─────────────────────────────────────────────────────────────
FROM crowdsecurity/crowdsec:latest AS crowdsec-src

# ─────────────────────────────────────────────────────────────
# Stage 1b: Node.js (LTS) tomado de la imagen oficial de Node.
# Evita descargar el tarball desde nodejs.org durante el build,
# que era lo que fallaba (exit code 127 en el RUN de Node).
# ─────────────────────────────────────────────────────────────
FROM node:lts-slim AS node-src

# ─────────────────────────────────────────────────────────────
# Stage 2: servidor MCP con transporte SSE
#
# mcp-shell-server solo habla stdio (no expone red por sí mismo).
# mcp-proxy es el puente que lo sirve como SSE/HTTP en un puerto,
# para que LibreChat (u otro cliente) lo alcance por red.
# No se forkea nada: ambos se instalan como paquetes pip.
#
# Nota de procedencia: este Dockerfile NO deriva del oficial de
# tumf/mcp-shell-server (https://github.com/tumf/mcp-shell-server/
# blob/main/Dockerfile) — ese solo hace `pip install .` desde su
# propio código fuente y corre por stdio puro, sin SSE ni soporte
# para múltiples servidores. Acá se usa el paquete publicado en
# PyPI como una pieza más de un stack distinto (mcp-proxy + varios
# servidores nombrados vía servers.json). Ningún bloque de abajo
# está tomado de ese archivo; es un diseño propio de punta a punta.
# ─────────────────────────────────────────────────────────────
FROM python:3.13-slim AS base

WORKDIR /app

# Dependencias mínimas de sistema: ca-certificates, curl, unzip, xz-utils,
# libstdc++6 y libatomic1 (runtime de node copiado desde node-src),
# git (necesario para que uvx instale paquetes desde repositorios git)
RUN apt-get update \
&& apt-get install -y --no-install-recommends ca-certificates curl unzip xz-utils libstdc++6 libatomic1 git \
&& rm -rf /var/lib/apt/lists/*

# Repositorio oficial de PostgreSQL (PGDG): mantiene "postgresql-client"
# siempre apuntando a la última versión mayor disponible, necesaria para
# pg_dump/pg_restore de postgres-mcp_server.py.
# Fuente: https://www.postgresql.org/download/linux/debian/
RUN apt-get update \
    && apt-get install -y --no-install-recommends postgresql-common \
    && /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y \
    && apt-get install -y --no-install-recommends postgresql-client \
    && rm -rf /var/lib/apt/lists/*

# Node.js y npm copiados desde la etapa node-src (imagen oficial, LTS).
# npx queda como symlink a npm dentro de node_modules, por eso se copian
# ambos directorios.
COPY --from=node-src /usr/local/bin/node /usr/local/bin/node
COPY --from=node-src /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -sf /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -sf /usr/local/lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
    && node --version && npm --version

# ─────────────────────────────────────────────────────────────
# Katana — crawler activo de ProjectDiscovery para extracción de
# endpoints (incluye los que solo aparecen en JavaScript, no
# linkeados en el HTML). Repo: https://github.com/projectdiscovery/katana
# Manual/flags: https://docs.projectdiscovery.io/tools/katana/overview
#
# Resuelve "latest" DINÁMICAMENTE en cada build, pero sin pasar por
# la API REST (api.github.com/repos/.../releases/latest) — esa API
# tiene rate limit de 60 requests/hora sin autenticar por IP, y se
# agota rápido con varios rebuilds seguidos. En cambio, se sigue el
# redirect propio de la página de releases (github.com, no la API),
# que no comparte ese límite: /releases/latest redirige a
# /releases/tag/<version-real>, de ahí se saca el tag y se arma la
# URL de descarga del asset directo — el binario que se instala
# siempre es la versión que esté publicada como "latest" en ese
# momento, no una fija.
#
# Usa curl (no wget) porque curl ya se instaló arriba para Node.js —
# evita sumar una segunda herramienta que hace lo mismo.
# ─────────────────────────────────────────────────────────────
RUN KATANA_TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/projectdiscovery/katana/releases/latest | grep -oE '[^/]+$') \
    && KATANA_VERSION="${KATANA_TAG#v}" \
    && curl -fsSL -o /tmp/katana.zip "https://github.com/projectdiscovery/katana/releases/download/${KATANA_TAG}/katana_${KATANA_VERSION}_linux_amd64.zip" \
    && unzip /tmp/katana.zip -d /usr/local/bin katana \
    && chmod +x /usr/local/bin/katana \
    && rm /tmp/katana.zip

# ─────────────────────────────────────────────────────────────
# Subfinder — enumeración PASIVA de subdominios (ProjectDiscovery),
# nunca toca el dominio en sí. Repo: https://github.com/projectdiscovery/subfinder
# Mismo patrón que Katana: resuelve "latest" por el redirect de
# github.com (no la API, evita su rate limit). Funciona sin API key;
# para más cobertura acepta claves opcionales en provider-config.yaml.
# ─────────────────────────────────────────────────────────────
RUN SUBFINDER_TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/projectdiscovery/subfinder/releases/latest | grep -oE '[^/]+$') \
    && SUBFINDER_VERSION="${SUBFINDER_TAG#v}" \
    && curl -fsSL -o /tmp/subfinder.zip "https://github.com/projectdiscovery/subfinder/releases/download/${SUBFINDER_TAG}/subfinder_${SUBFINDER_VERSION}_linux_amd64.zip" \
    && unzip /tmp/subfinder.zip -d /usr/local/bin subfinder \
    && chmod +x /usr/local/bin/subfinder \
    && rm /tmp/subfinder.zip

# ─────────────────────────────────────────────────────────────
# dnsx — resolución DNS en bulk (ProjectDiscovery), paso intermedio entre
# Subfinder (encuentra subdominios) y httpx (verifica cuáles tienen HTTP
# vivo). Nunca se conecta al host en sí, solo consulta un resolver DNS.
# Repo: https://github.com/projectdiscovery/dnsx
# Mismo patrón que Katana/Subfinder: resuelve "latest" por el redirect de
# github.com (no la API, evita su rate limit).
# ─────────────────────────────────────────────────────────────
RUN DNSX_TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/projectdiscovery/dnsx/releases/latest | grep -oE '[^/]+$') \
    && DNSX_VERSION="${DNSX_TAG#v}" \
    && curl -fsSL -o /tmp/dnsx.zip "https://github.com/projectdiscovery/dnsx/releases/download/${DNSX_TAG}/dnsx_${DNSX_VERSION}_linux_amd64.zip" \
    && unzip /tmp/dnsx.zip -d /usr/local/bin dnsx \
    && chmod +x /usr/local/bin/dnsx \
    && rm /tmp/dnsx.zip

# ─────────────────────────────────────────────────────────────
# ffuf — fuerza bruta de rutas/archivos para el server MCP de red
# (net_ffuf_scan). Repo: https://github.com/ffuf/ffuf
# Flags: https://github.com/ffuf/ffuf/wiki/Usage-and-examples
#
# Mismo patrón que Katana/Subfinder arriba: resuelve "latest" siguiendo
# el redirect de /releases/latest (no la API REST, por el rate limit de
# 60 req/hora sin autenticar). OJO: a diferencia de Katana/Subfinder, el
# asset de ffuf es .tar.gz, no .zip — se verificó el patrón de nombre
# contra el .goreleaser.yml oficial del repo (name_template de la
# sección "archives") y contra el listado real de assets de una release
# publicada: ffuf_<version>_linux_amd64.tar.gz (sin "v" en la versión).
# Se extrae con tar (ya disponible en la imagen base de Debian, no hace
# falta instalarlo), no con unzip.
# ─────────────────────────────────────────────────────────────
RUN FFUF_TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/ffuf/ffuf/releases/latest | grep -oE '[^/]+$') \
    && FFUF_VERSION="${FFUF_TAG#v}" \
    && curl -fsSL -o /tmp/ffuf.tar.gz "https://github.com/ffuf/ffuf/releases/download/${FFUF_TAG}/ffuf_${FFUF_VERSION}_linux_amd64.tar.gz" \
    && tar -xzf /tmp/ffuf.tar.gz -C /usr/local/bin ffuf \
    && chmod +x /usr/local/bin/ffuf \
    && rm /tmp/ffuf.tar.gz

# ─────────────────────────────────────────────────────────────
# httpx (ProjectDiscovery) — toolkit de recon HTTP a escala para el server
# MCP de red (net_httpx_probe). Repo: https://github.com/projectdiscovery/httpx
#
# ⚠️ COLISIÓN DE NOMBRES REAL (no teórica): el paquete Python "httpx"
# (encode/httpx), instalado más abajo con pip para el MCP de Telegram,
# ADEMÁS de la librería instala un console-script ejecutable en
# /usr/local/bin/httpx. Como ese pip corre DESPUÉS de este bloque, pisaba
# al binario Go de ProjectDiscovery y net_httpx_probe terminaba ejecutando
# el CLI de Python (que no entiende los flags de PD) → "sin respuestas".
# Solución: instalamos el binario de ProjectDiscovery con nombre PROPIO
# `httpx-pd`, así nunca colisiona. El server MCP de red llama a `httpx-pd`;
# el `httpx` pelado queda para el CLI/librería de Python.
#
# Mismo patrón que Katana/Subfinder: resuelve "latest" siguiendo el
# redirect de /releases/latest (no la API REST, por el rate limit de 60
# req/hora sin autenticar). Asset .zip, verificado contra un listado real
# de release: httpx_<version>_linux_amd64.zip.
# ─────────────────────────────────────────────────────────────
RUN HTTPX_TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/projectdiscovery/httpx/releases/latest | grep -oE '[^/]+$') \
    && HTTPX_VERSION="${HTTPX_TAG#v}" \
    && curl -fsSL -o /tmp/httpx.zip "https://github.com/projectdiscovery/httpx/releases/download/${HTTPX_TAG}/httpx_${HTTPX_VERSION}_linux_amd64.zip" \
    && unzip /tmp/httpx.zip -d /tmp/httpx-pd httpx \
    && mv /tmp/httpx-pd/httpx /usr/local/bin/httpx-pd \
    && chmod +x /usr/local/bin/httpx-pd \
    && rm -rf /tmp/httpx.zip /tmp/httpx-pd

# ─────────────────────────────────────────────────────────────
# naabu (ProjectDiscovery) — port scanner SYN/CONNECT de alta velocidad
# para el server MCP de red (net_naabu_scan). Repo: https://github.com/projectdiscovery/naabu
# Pensado como descubrimiento rápido de puertos abiertos en rangos grandes,
# complementario a nmap (que sigue siendo quien hace -sV/-O con detalle,
# vía net_nmap_scan, una vez que naabu ya encontró qué puertos están
# abiertos).
#
# Mismo patrón de resolución de "latest" + asset .zip que los anteriores,
# verificado: naabu_<version>_linux_amd64.zip.
#
# El modo SYN (el rápido) necesita root + cap_add: [NET_RAW, NET_ADMIN] en
# el compose — las mismas capabilities que ya usás, opcionalmente, para
# NET_ENABLE_NMAP_PRIVILEGED. Sin esas capabilities, naabu sigue
# funcionando en modo CONNECT (sin privilegios), solo que más lento y más
# fácil de detectar. Gateado además en la app por NET_ENABLE_NAABU_PRIVILEGED
# (ver network-mcp_server.py) — el cap_add del contenedor es necesario pero
# no suficiente, hace falta el opt-in explícito también en la config.
# ─────────────────────────────────────────────────────────────
RUN NAABU_TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/projectdiscovery/naabu/releases/latest | grep -oE '[^/]+$') \
    && NAABU_VERSION="${NAABU_TAG#v}" \
    && curl -fsSL -o /tmp/naabu.zip "https://github.com/projectdiscovery/naabu/releases/download/${NAABU_TAG}/naabu_${NAABU_VERSION}_linux_amd64.zip" \
    && unzip /tmp/naabu.zip -d /usr/local/bin naabu \
    && chmod +x /usr/local/bin/naabu \
    && rm /tmp/naabu.zip

# ─────────────────────────────────────────────────────────────
# nuclei (ProjectDiscovery) — escaneo de vulnerabilidades basado en
# templates para el server MCP de red (net_nuclei_scan). Repo:
# https://github.com/projectdiscovery/nuclei
#
# Mismo patrón de resolución de "latest" + asset .zip que
# Katana/Subfinder/httpx/naabu arriba, verificado contra un release real
# (se descargó y corrió el binario para confirmar nombre de asset,
# versión y flags antes de escribir este bloque y el código del server):
# nuclei_<version>_linux_amd64.zip.
#
# PESO: el binario descomprimido pesa ~137MB (bastante más que
# katana/subfinder/httpx/naabu, que rondan 15-30MB cada uno) — es,
# de lejos, el más pesado de los binarios de ProjectDiscovery en esta
# imagen. Evaluado y aceptado a propósito: completa el combo
# subfinder → httpx → nuclei / katana → nuclei que son justo las
# otras tools que ya tenía este server.
#
# Los templates (nuclei-templates, ~14.600 archivos / ~105MB) NO se
# hornean en esta imagen — clonarlos en cada build los dejaría
# desactualizados al toque (nuclei agrega templates constantemente) y
# sumaría ~105MB más por capa. Se gestionan como volumen montado,
# mismo criterio que la wordlist de ffuf: network-mcp_server.py corre
# `nuclei -update-templates` una sola vez, la primera vez que hace
# falta, contra NET_NUCLEI_TEMPLATES_DIR — hay que montar esa ruta
# por volumen para que persista entre reinicios del contenedor.
# ─────────────────────────────────────────────────────────────
RUN NUCLEI_TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/projectdiscovery/nuclei/releases/latest | grep -oE '[^/]+$') \
    && NUCLEI_VERSION="${NUCLEI_TAG#v}" \
    && curl -fsSL -o /tmp/nuclei.zip "https://github.com/projectdiscovery/nuclei/releases/download/${NUCLEI_TAG}/nuclei_${NUCLEI_VERSION}_linux_amd64.zip" \
    && unzip /tmp/nuclei.zip -d /usr/local/bin nuclei \
    && chmod +x /usr/local/bin/nuclei \
    && rm /tmp/nuclei.zip

# Copiamos SOLO el binario cscli desde la imagen oficial.
# No pasa por apt/dpkg, no queda vendorizado en este repo:
# la próxima vez que se reconstruya esta imagen con --pull,
# se trae automáticamente la versión que sea "latest" en Docker Hub.
COPY --from=crowdsec-src /usr/local/bin/cscli /usr/local/bin/cscli
RUN chmod +x /usr/local/bin/cscli

# mcp-proxy: bridge stdio -> SSE/HTTP
# mcp-shell-server: ejecuta el comando whitelisteado (cscli) vía stdio
# httpx: cliente HTTP (librería) usado por el server MCP de Telegram (envío
# de medios, descargas pinneadas) — repo: https://github.com/encode/httpx.
# Este pip ADEMÁS instala un console-script /usr/local/bin/httpx; por eso el
# binario Go de ProjectDiscovery se instaló arriba como `httpx-pd` (si no,
# este pip lo pisaría). No hay conflicto: encode/httpx = /usr/local/bin/httpx
# + librería; ProjectDiscovery = /usr/local/bin/httpx-pd.
# boto3: SDK de AWS/S3, quedó de un intento anterior con RustFS que
# se descartó (ver historial) — candidato a sacar si no se usa más.
RUN pip install --no-cache-dir mcp-proxy mcp-shell-server httpx boto3

# asyncssh: cliente SSH asíncrono, usado por el server MCP propio ssh-mcp
# (ssh-mcp_server.py) para ejecutar comandos en hosts remotos configurados
# de antemano — distinto de mcp-shell-server, que solo ejecuta LOCAL y
# bloquea `ssh` a propósito. Repo: https://github.com/ronf/asyncssh
# pyyaml: parseo de los archivos de whitelist de comandos en formato YAML
# (SSH_HOST_<ALIAS>_ALLOW_COMMANDS_FILE y SSH_ALLOW_COMMANDS_FILE), usados
# por ssh-mcp_server.py para cargar la lista de comandos permitidos por host
# desde un archivo en vez de (o además de) la variable de entorno inline.
# Repo: https://github.com/yaml/pyyaml
RUN pip install --no-cache-dir asyncssh pyyaml

# asyncpg: driver async de PostgreSQL, usado por el server MCP propio postgres-mcp
# (postgres-mcp_server.py) para conectarse a las bases declaradas en
# PG_DB_CONFIG_FILE y ejecutar SQL siempre vía Connection.prepare() (protocolo
# extendido de Postgres), que por diseño rechaza múltiples sentencias en una
# sola llamada — la defensa central contra inyección de sentencias del server.
# No depende de libpq: implementa el protocolo de wire de Postgres en C puro.
# Repo: https://github.com/MagicStack/asyncpg
RUN pip install --no-cache-dir asyncpg

# aiofiles: escritura asíncrona a disco.
# yt-dlp es una herramienta de línea de comandos (y librería de Python) que descarga video y audio de sitios como YouTube, Vimeo y decenas de plataformas más.
# ambas utilizadas actualmente por Mgr-downloader (downloader_mcp.py).
RUN pip install --no-cache-dir aiofiles yt-dlp

# Librerías del server WebScraper: trafilatura (texto limpio + metadata),
# extruct (datos estructurados: JSON-LD/Open Graph), beautifulsoup4+lxml
# (links/tablas/imágenes de la página). httpx ya está arriba, no se repite.
RUN pip install --no-cache-dir trafilatura extruct beautifulsoup4 lxml lxml-html-clean

# pymongo: cliente de MongoDB, usado por el server MCP de SnapOtter
# (snapotter-mcp_server.py) para leer de la base de LibreChat qué archivo
# adjuntó el último mensaje con archivos (solo lectura, nunca escribe).
# Repo: https://github.com/mongodb/mongo-python-driver
RUN pip install --no-cache-dir pymongo

# uv/uvx: equivalente Python de "npx" — crea entornos efímeros al vuelo
# para correr paquetes sin instalarlos globalmente. Necesario para
# cualquier servidor MCP futuro que se invoque como "uvx <paquete>".
RUN pip install --no-cache-dir uv

# ─────────────────────────────────────────────────────────────
# Nmap — escaneo de puertos/servicios para el server MCP de red.
# Repo: https://github.com/nmap/nmap · Manual: https://nmap.org/book/man.html
# Instalado vía apt (Debian empaqueta una versión estable, no "latest"
# como Katana/cscli arriba — para una versión más nueva habría que
# compilar desde el repo en vez de usar el paquete de Debian).
# Modos -sS/-O (privilegiados) además necesitan cap_add: [NET_RAW,
# NET_ADMIN] en el compose — no alcanza con instalar el binario.
# ─────────────────────────────────────────────────────────────
RUN apt-get update && apt-get install -y --no-install-recommends nmap && rm -rf /var/lib/apt/lists/*

# Puerto donde mcp-proxy expone todos los servidores por SSE/HTTP.
# Referenciado más abajo por EXPOSE y por el ENTRYPOINT — cambiarlo
# acá alcanza para que ambos usos queden consistentes.
ENV MCP_PORT=8000

# servers.json es el default de fallback horneado en la imagen.
# En producción se monta por volumen desde la NAS
# (/DATA/AppData/mcp-crowdsec-gateway/servers.json -> /app/servers.json),
# así que agregar/ajustar servidores o su ALLOW_COMMANDS no requiere
# rebuild: solo editar el archivo en la NAS y reiniciar el contenedor.
COPY servers.json /app/servers.json

# Debe coincidir con el valor de MCP_PORT de arriba — EXPOSE es solo
# documentación para quien lea/use la imagen (no abre el puerto por
# sí mismo), el bind real lo hace mcp-proxy vía --port en el ENTRYPOINT.
EXPOSE 8000

# mcp-proxy lee servers.json y levanta cada servidor nombrado como
# subproceso stdio, exponiéndolos por SSE en:
#   http://0.0.0.0:$MCP_PORT/servers/<nombre>/sse
# --pass-environment reenvía variables del contenedor a los subprocesos
# (por ejemplo CROWDSEC_LAPI_URL); el ALLOW_COMMANDS de cada servidor
# ya viene definido en su propio bloque "env" dentro de servers.json.
ENTRYPOINT ["sh", "-c", "mcp-proxy --pass-environment --port=${MCP_PORT} --host=0.0.0.0 --named-server-config /app/servers.json"]
