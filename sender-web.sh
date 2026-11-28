#!/usr/bin/env bash

# ============================================================================
# send_msg — posta um arquivo Markdown em webhooks do Discord, Fluxer e Stoat
# ============================================================================
#
# ATENÇÃO / PREMISSAS ASSUMIDAS (confira antes de confiar de olhos fechados):
#   - Fluxer é tratado como compatível com o formato de embed do Discord
#     (title/description/color/timestamp) e com o mesmo mecanismo de anexo
#     multipart (payload_json + files[n]), por ser um fork com API
#     equivalente. Isso NÃO foi testado contra um servidor Fluxer real —
#     teste com --to fluxer antes de confiar em produção.
#   - Stoat (ex-Revolt) usa "colour" em vez de "color" no embed e NÃO tem
#     campo de timestamp em embeds de webhook — por isso o timestamp é
#     omitido nas mensagens Elegante/Alerta/Dinamico quando o alvo é Stoat.
#   - Anexos (-f/--file) NÃO são suportados em webhooks do Stoat neste
#     script (a API de upload de arquivo do Stoat é um fluxo separado, não
#     um simples multipart no webhook) — se você mandar -f com um alvo
#     Stoat, a mensagem de texto/embed é enviada e o anexo é silenciosamente
#     ignorado só para aquele alvo, com aviso no terminal.
#   - Limites de tamanho de conteúdo/embed do Fluxer e do Stoat foram
#     assumidos iguais aos do Discord (2000/4096 chars) por falta de
#     confirmação oficial. Ajuste PLATFORM_CONTENT_LIMIT/PLATFORM_EMBED_LIMIT
#     abaixo se a API rejeitar por tamanho.
#   - "Alerta" manda o texto "@everyone" junto do conteúdo em todas as
#     plataformas, mas isso só dispara notificação de fato no Discord/Fluxer.
#     No Stoat não há confirmação de que um webhook consiga mencionar
#     @everyone de verdade — o texto vai, o ping pode não disparar.
#   - MODO BLOG (posts do hgbits.github.io): o conversor de Markdown é um awk
#     POSIX embutido; foi testado com mawk. A imagem de capa vai em
#     embed.image no Discord/Fluxer (Fluxer assumido igual ao Discord, sem
#     teste real); o Stoat não recebe capa (a mídia de embed de webhook lá é
#     um anexo já enviado, não uma URL). Cabeçalhos (#, ##, ###) e links
#     [texto](url) dentro do embed são renderizados pelo Discord; nas outras
#     plataformas isso é assumido, não confirmado.
#   - Posts +18 exigem confirmação interativa antes de incluir conteúdo ou
#     anexos; sem terminal, somente o aviso, a capa e o link são publicados.
# ============================================================================

# ---- Configuração por plataforma -------------------------------------------
declare -A PLATFORM_CONTENT_LIMIT=( [discord]=2000 [fluxer]=2000 [stoat]=2000 )
declare -A PLATFORM_EMBED_LIMIT=(   [discord]=4096 [fluxer]=4096 [stoat]=4096 )
declare -A PLATFORM_COLOR_KEY=(     [discord]=color [fluxer]=color [stoat]=colour )
declare -A PLATFORM_SUPPORTS_TS=(   [discord]=1 [fluxer]=1 [stoat]=0 )
declare -A PLATFORM_SUPPORTS_ATTACH=( [discord]=1 [fluxer]=1 [stoat]=0 )
declare -A PLATFORM_SUPPORTS_IMAGE=(  [discord]=1 [fluxer]=1 [stoat]=0 )
declare -A PLATFORM_DISPLAY=( [discord]="Discord" [fluxer]="Fluxer" [stoat]="Stoat" )

# ---- Funções auxiliares -----------------------------------------------------

# Quebra texto em pedaços <= $2 caracteres, cortando em quebras de linha
# quando possível. Preenche o array global CHUNKS.
_split_chunks() {
    # Locale fixo em UTF-8: garante que o corte por índice conte
    # caracteres, não bytes, mesmo se quem chamar estiver em LC_ALL=C.
    local LC_ALL=C.UTF-8

    local text="$1" max="$2"
    CHUNKS=()
    local remaining="$text"
    while (( ${#remaining} > max )); do
        local piece="${remaining:0:max}"
        local before_last_nl="${piece%$'\n'*}"
        local cutlen
        if [[ "$before_last_nl" != "$piece" ]]; then
            cutlen=${#before_last_nl}
        else
            cutlen=$max
        fi
        local chunk="${remaining:0:cutlen}"
        remaining="${remaining:cutlen}"
        remaining="${remaining#$'\n'}"
        [[ -n "$chunk" ]] && CHUNKS+=("$chunk")
    done
    [[ -n "$remaining" ]] && CHUNKS+=("$remaining")
}

_trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# Detecta a plataforma pelo domínio quando a linha não traz um prefixo
# explícito (compatibilidade com arquivos antigos só-Discord).
_detect_platform_from_url() {
    local url="$1"
    if [[ "$url" =~ ^https://([a-z0-9-]+\.)*(discord|discordapp)\.com/ ]]; then
        echo "discord"
    elif [[ "$url" =~ ^https://([a-z0-9-]+\.)*stoat\.chat/ ]]; then
        echo "stoat"
    elif [[ "$url" =~ ^https://([a-z0-9-]+\.)*fluxer\.app/ ]]; then
        echo "fluxer"
    fi
}

# Monta um objeto de embed (JSON) já adaptado à plataforma: usa a chave de
# cor certa (color/colour), inclui "title"/"url" só se não vazios, só inclui
# "timestamp" se a plataforma suportar e só inclui "image" (capa) se a
# plataforma suportar.
_build_embed_json() {
    local platform="$1" desc="$2" color="$3" title="$4" ts="$5" url="${6:-}" image="${7:-}"
    local color_key="${PLATFORM_COLOR_KEY[$platform]}"
    local include_ts="false" include_img="false"
    [[ "${PLATFORM_SUPPORTS_TS[$platform]}" -eq 1 ]] && include_ts="true"
    [[ "${PLATFORM_SUPPORTS_IMAGE[$platform]}" -eq 1 ]] && include_img="true"

    jq -n \
        --arg desc "$desc" \
        --arg colorKey "$color_key" \
        --argjson color "$color" \
        --arg title "$title" \
        --arg ts "$ts" \
        --arg url "$url" \
        --arg image "$image" \
        --argjson includeTs "$include_ts" \
        --argjson includeImg "$include_img" \
        '
        {description: $desc}
        + {($colorKey): $color}
        + (if ($title != "") then {title: $title} else {} end)
        + (if ($url != "") then {url: $url} else {} end)
        + (if ($includeImg and $image != "") then {image: {url: $image}} else {} end)
        + (if $includeTs then {timestamp: $ts} else {} end)
        '
}

# Lê uma linha do arquivo de webhooks e atualiza SERVER/CHANNEL (variáveis
# locais do chamador — bash resolve isso por escopo dinâmico). Retorna 0
# com URL_OUT/LABEL_OUT/PLATFORM_OUT preenchidos quando a linha era uma URL
# válida; retorna 1 quando a linha não gerou URL (comentário, linha em
# branco, plataforma desconhecida, URL malformada, etc).
#
# Formato de cada linha de webhook:
#   [plataforma|]URL[#rótulo inline]
# onde plataforma é "discord", "fluxer" ou "stoat". O prefixo é opcional
# só para URLs do discord.com/discordapp.com (compatibilidade com arquivos
# antigos) — para Fluxer e Stoat o prefixo é obrigatório.
_process_webhook_line() {
    local raw="$1"
    raw="$(_trim "$raw")"

    if [[ -z "$raw" ]]; then
        SERVER=""; CHANNEL=""
        return 1
    fi
    if [[ "$raw" =~ ^# ]]; then
        local comment="${raw#\#}"
        comment="$(_trim "$comment")"
        if [[ -n "$comment" ]]; then
            if [[ -z "$SERVER" ]]; then SERVER="$comment"; else CHANNEL="$comment"; fi
        fi
        return 1
    fi

    local platform="" rest="$raw"
    if [[ "$raw" =~ ^([A-Za-z]+)\|(.+)$ ]]; then
        platform="${BASH_REMATCH[1],,}"
        rest="${BASH_REMATCH[2]}"
        if [[ "$platform" != "discord" && "$platform" != "fluxer" && "$platform" != "stoat" ]]; then
            echo "Aviso: plataforma desconhecida '$platform', linha ignorada: $raw" >&2
            return 1
        fi
    fi

    local url inline_label
    url="${rest%%#*}"; inline_label="${rest#*#}"
    [[ "$inline_label" == "$rest" ]] && inline_label=""
    url="$(_trim "$url")"; inline_label="$(_trim "$inline_label")"

    if [[ -z "$platform" ]]; then
        platform="$(_detect_platform_from_url "$url")"
        if [[ -z "$platform" ]]; then
            echo "Aviso: não deu pra identificar a plataforma (prefixe a linha com 'discord|', 'fluxer|' ou 'stoat|'): $url" >&2
            return 1
        fi
    fi

    if [[ ! "$url" =~ ^https://[^[:space:]]+/webhooks/[^[:space:]]+ ]]; then
        echo "Aviso: linha ignorada, não parece uma URL de webhook válida: $url" >&2
        return 1
    fi

    local label=""
    if [[ -n "$SERVER" && -n "$CHANNEL" ]]; then
        label="$SERVER - $CHANNEL"
    elif [[ -n "$SERVER" ]]; then
        label="$SERVER"
    fi
    if [[ -n "$inline_label" ]]; then
        if [[ -n "$label" ]]; then label="$label ($inline_label)"; else label="$inline_label"; fi
    fi
    CHANNEL=""   # limpa só o canal - o servidor continua valendo pros próximos

    URL_OUT="$url"
    LABEL_OUT="$label"
    PLATFORM_OUT="$platform"
    return 0
}

# Confirmação obrigatória para conteúdo +18. Nunca presume consentimento:
# sem um TTY disponível, retorna recusa e mantém apenas aviso/link.
_confirm_adult_content() {
    local answer="" tty_fd
    if [[ ! -t 0 && ! -t 1 && ! -t 2 ]]; then
        echo "Aviso: sem terminal interativo; conteúdo +18 será omitido."
        return 1
    fi
    if ! exec {tty_fd}<>/dev/tty 2>/dev/null; then
        echo "Aviso: sem terminal interativo; conteúdo +18 será omitido."
        return 1
    fi
    printf '%s ' 'Este post é +18. Deseja enviar o conteúdo junto com a publicação?' >&"$tty_fd"
    if ! IFS= read -r -u "$tty_fd" answer; then
        exec {tty_fd}>&-
        echo "Aviso: não foi possível obter confirmação; conteúdo +18 será omitido."
        return 1
    fi
    exec {tty_fd}>&-
    [[ "$answer" =~ ^[Ss]$ ]]
}

# ---- Modo blog ----------------------------------------------------------------
# Lê posts no formato do blog (hgbits.github.io): front matter "chave: valor"
# entre linhas '---' e corpo em Markdown. O parser de front matter espelha o
# parse_frontmatter() do build.py: uma propriedade simples por linha, sem YAML.

# Valor de front matter normalizado como o build.py faz: tira \ " ' das
# pontas e converte pra minúsculas (classification, authorship, breaks...).
_blog_norm() {
    local v="$1"
    v="$(_trim "$v")"
    while [[ "$v" == [\\\"\']* ]]; do v="${v:1}"; done
    while [[ "$v" == *[\\\"\'] ]]; do v="${v%?}"; done
    printf '%s' "${v,,}"
}

# Percent-encoding (RFC 3986): só A-Za-z0-9 - _ . ~ ficam intactos.
_urlencode() {
    jq -rn --arg s "$1" '$s|@uri'
}

# "2026-11-12" -> "12 nov 2026" (igual ao format_date do build.py; data
# inválida volta como veio).
_blog_format_date() {
    local iso="$1"
    local -a meses=("" jan fev mar abr mai jun jul ago set out nov dez)
    if [[ "$iso" =~ ^([0-9]{4})-([0-9]{1,2})-([0-9]{1,2})$ ]] \
        && date -d "$iso" &>/dev/null; then
        printf '%02d %s %s' "$((10#${BASH_REMATCH[3]}))" \
            "${meses[$((10#${BASH_REMATCH[2]}))]}" "${BASH_REMATCH[1]}"
    else
        printf '%s' "$iso"
    fi
}

# Minutos de leitura como no build.py: max(1, round(palavras/200)), com o
# arredondamento "para o par mais próximo" do round() do Python.
_blog_reading_time() {
    local words="$1" q r
    q=$(( words / 200 )); r=$(( words % 200 ))
    if (( r > 100 )) || (( r == 100 && q % 2 == 1 )); then q=$(( q + 1 )); fi
    (( q < 1 )) && q=1
    printf '%d' "$q"
}

# Lê o front matter de $1 em BLOG_FM (array associativo do chamador) e marca
# BLOG_HAS_FM / BLOG_BODY_START (1ª linha do corpo). Retorna 1 sem front matter.
_blog_parse_frontmatter() {
    local file="$1" line n=0 closed=0
    BLOG_HAS_FM=0; BLOG_BODY_START=1; BLOG_FM=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$(( n + 1 ))
        line="${line%$'\r'}"
        if (( n == 1 )); then
            [[ "$line" =~ ^---[[:space:]]*$ ]] || return 1
            continue
        fi
        if [[ "$line" =~ ^---[[:space:]]*$ ]]; then closed=1; break; fi
        if [[ "$line" == *:* ]]; then
            BLOG_FM["$(_trim "${line%%:*}")"]="$(_trim "${line#*:}")"
        fi
    done < "$file"
    if (( ! closed )); then BLOG_FM=(); return 1; fi
    BLOG_HAS_FM=1; BLOG_BODY_START=$(( n + 1 ))
    return 0
}

# Conversor Markdown do blog -> Discord (awk POSIX, roda com LC_ALL=C).
IFS= read -r -d '' _BLOG_AWK_PROG <<'AWK' || true
# Converte o corpo Markdown de um post do blog para o dialeto do Discord.
# Espelha as regras de markdown_to_html() do build.py (mesmo subconjunto:
# código, imagem em bloco, tabela, # ## ###, citação, lista com "- ",
# parágrafo) e escreve Markdown em vez de HTML.
# Entrada: corpo do post (sem front matter). Variáveis via ENVIRON:
#   BLOG_SITE  URL base do site        BLOG_DIR    pasta do arquivo de origem
#   BLOG_HARD  1 = quebra de linha simples vira quebra (poesia / breaks)
#   BLOG_TITLE título do post (um "# " inicial igual a ele é descartado)
# Saída: 1ª linha = URL absoluta da capa (vazia se não houver); o resto é o
# corpo convertido.

function trim(s)  { sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function rtrim(s) { sub(/[ \t\r]+$/, "", s); return s }
function startswith(s, p) { return substr(s, 1, length(p)) == p }

function init(   i, c) {
    for (i = 1; i < 256; i++) {
        c = sprintf("%c", i)
        ORD[c] = i
        CHR[sprintf("%02X", i)] = c
    }
}

# Percent-encoding. strict=1: só A-Za-z0-9 . _ ~ - ficam (slugs de post);
# strict=0: mantém também os delimitadores de URL já existentes.
function urlenc(s, strict,   i, c, out) {
    out = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c ~ /[A-Za-z0-9._~-]/ || (!strict && index("/:?#@!$&'()*+,;=%[]", c)))
            out = out c
        else
            out = out sprintf("%%%02X", ORD[c])
    }
    return out
}

function urldec(s,   i, c, h, out) {
    out = ""; i = 1
    while (i <= length(s)) {
        c = substr(s, i, 1); h = toupper(substr(s, i + 1, 2))
        if (c == "%" && h ~ /^[0-9A-F][0-9A-F]$/) { out = out CHR[h]; i += 3 }
        else { out = out c; i++ }
    }
    return out
}

# Comprimento em caracteres UTF-8 (conta bytes que não são de continuação).
function u8len(s,   i, n, o) {
    n = 0
    for (i = 1; i <= length(s); i++) {
        o = ORD[substr(s, i, 1)]
        if (o < 128 || o > 191) n++
    }
    return n
}

function exists(path,   r, dummy) {
    r = (getline dummy < path)
    if (r >= 0) { close(path); return 1 }
    return 0
}

# src de imagem -> URL absoluta (no build.py: resolve_src com root "../").
function abs_src(src) {
    if (src ~ /^([A-Za-z][A-Za-z0-9+.-]*:)?\/\//) return src
    if (src ~ /^#/) return ""
    if (src ~ /^\//) return SITE urlenc(src, 0)
    return SITE "/" urlenc(src, 0)
}

# href de link -> URL absoluta, ou "" quando não dá pra resolver (vira só o
# texto). Links para .md viram a página gerada, se o arquivo existir ao lado
# (como o post_links do build.py).
function resolve_href(h,   path, frag, qry, k, fn, stem) {
    sub(/[ \t].*$/, "", h)
    if (h == "") return ""
    if (h ~ /^[A-Za-z][A-Za-z0-9+.-]*:/ || h ~ /^\/\//) return h
    if (h ~ /^#/) return ""
    frag = ""; qry = ""; path = h
    k = index(path, "#"); if (k) { frag = substr(path, k); path = substr(path, 1, k - 1) }
    k = index(path, "?"); if (k) { qry = substr(path, k); path = substr(path, 1, k - 1) }
    if (tolower(path) ~ /\.md$/) {
        fn = urldec(path); sub(/.*\//, "", fn)
        if (exists(DIR "/" fn)) {
            stem = fn; sub(/\.[^.]*$/, "", stem)
            return SITE "/posts/" urlenc(stem, 1) ".html" qry frag
        }
        return ""
    }
    if (path ~ /^\//) return SITE urlenc(h, 0)
    return SITE "/posts/" urlenc(h, 0)
}

function img_link(alt, src,   u) {
    if (src == "" || src ~ /\/$/) return ""
    u = abs_src(src)
    if (u == "") return ""
    return "[🖼️ " (alt == "" ? "imagem" : alt) "](" u ")"
}

function do_images(s,   out, m, st, ln, p, alt, src) {
    out = ""
    while (match(s, /!\[[^]]*\]\([^) \t]+([ \t]+"[^"]*")?\)/)) {
        st = RSTART; ln = RLENGTH
        m = substr(s, st, ln)
        out = out substr(s, 1, st - 1)
        s = substr(s, st + ln)
        p = index(m, "](")
        alt = substr(m, 3, p - 3)
        src = substr(m, p + 2, length(m) - p - 2); sub(/[ \t].*$/, "", src)
        out = out img_link(alt, src)
    }
    return out s
}

function do_links(s,   out, m, st, ln, p, label, href, r) {
    out = ""
    while (match(s, /\[[^]]+\]\([^)]+\)/)) {
        st = RSTART; ln = RLENGTH
        m = substr(s, st, ln)
        out = out substr(s, 1, st - 1)
        s = substr(s, st + ln)
        p = index(m, "](")
        label = substr(m, 2, p - 2)
        href = substr(m, p + 2, length(m) - p - 2)
        r = resolve_href(href)
        out = out (r == "" ? label : "[" label "](" r ")")
    }
    return out s
}

# Imagens e links são reescritos; **negrito**, *itálico* e `código` já são
# Markdown válido no Discord. Trechos entre crases ficam intocados.
function inline(s,   out, st, ln) {
    out = ""
    while (match(s, /`[^`]+`/)) {
        st = RSTART; ln = RLENGTH
        out = out do_links(do_images(substr(s, 1, st - 1))) substr(s, st, ln)
        s = substr(s, st + ln)
    }
    return out do_links(do_images(s))
}

function emit(kind, text) {
    if (started && !(kind == "li" && prev == "li")) BODY = BODY "\n"
    BODY = BODY text "\n"
    prev = kind; started = 1
}

# Parágrafo: linhas seguidas viram uma só (espaço), exceto com BLOG_HARD ou
# linha terminada em dois espaços / barra invertida (render_paragraph).
function render_par(np,   k, raw, last, explicit, cur, cn, out, on) {
    out = ""; on = 0; cur = ""; cn = 0
    for (k = 1; k <= np; k++) {
        raw = PL[k]; last = (k == np)
        explicit = (!last && (raw ~ /  $/ || raw ~ /\\$/))
        if (explicit) { sub(/[ \t\r]+$/, "", raw); sub(/\\+$/, "", raw); sub(/[ \t\r]+$/, "", raw) }
        else raw = rtrim(raw)
        cur = cn ? cur " " raw : raw; cn++
        if (!last && (HARD || explicit)) {
            out = out (on ? "\n" : "") inline(cur); on++
            cur = ""; cn = 0
        }
    }
    return out (on ? "\n" : "") inline(cur)
}

function split_cells(line, arr,   t, n, c) {
    t = trim(line); sub(/^\|+/, "", t); sub(/\|+$/, "", t)
    n = split(t, arr, "|")
    for (c = 1; c <= n; c++) arr[c] = trim(arr[c])
    return n
}

function pad(s, w,   n) {
    n = w - u8len(s)
    while (n-- > 0) s = s " "
    return s
}

# Discord não tem tabela: vira bloco de código com colunas alinhadas.
function render_table(nc, nr,   c, r, w, line, sep, out) {
    for (c = 1; c <= nc; c++) {
        w[c] = u8len(HC[c])
        for (r = 1; r <= nr; r++) if (u8len(RC[r, c]) > w[c]) w[c] = u8len(RC[r, c])
    }
    line = ""; sep = ""
    for (c = 1; c <= nc; c++) {
        line = line (c > 1 ? " | " : "") pad(HC[c], w[c])
        sep = sep (c > 1 ? "-+-" : "")
        for (r = 0; r < w[c]; r++) sep = sep "-"
    }
    out = "```\n" rtrim(line) "\n" sep
    for (r = 1; r <= nr; r++) {
        line = ""
        for (c = 1; c <= nc; c++) line = line (c > 1 ? " | " : "") pad(RC[r, c], w[c])
        out = out "\n" rtrim(line)
    }
    return out "\n```"
}

{ sub(/\r$/, ""); L[++n] = $0 }

END {
    init()
    SITE = ENVIRON["BLOG_SITE"]; DIR = ENVIRON["BLOG_DIR"]
    HARD = (ENVIRON["BLOG_HARD"] == "1")
    TITLE = tolower(trim(ENVIRON["BLOG_TITLE"]))
    i = 1
    while (i <= n) {
        line = L[i]; t = trim(line)

        # bloco de código
        if (startswith(t, "```")) {
            buf = t; i++
            while (i <= n && !startswith(trim(L[i]), "```")) { buf = buf "\n" L[i]; i++ }
            i++
            emit("code", buf "\n```")
            continue
        }

        # imagem em bloco; a 1ª "Capa do Post" vira a capa do embed
        if (t ~ /^!\[[^]]*\]\([^) \t]+([ \t]+"[^"]*")?\)$/) {
            p = index(t, "](")
            alt = substr(t, 3, p - 3)
            inner = substr(t, p + 2, length(t) - p - 2)
            src = inner; sub(/[ \t].*$/, "", src)
            cap = ""
            if (match(inner, /"[^"]*"$/)) cap = substr(inner, RSTART + 1, RLENGTH - 2)
            i++
            if (alt == "Capa do Post" && !cover_done) {
                cover_done = 1
                if (src != "" && src !~ /\/$/) COVER = abs_src(src)
                continue
            }
            if (src == "" || src ~ /\/$/) continue
            l = img_link(alt, src)
            if (l == "") continue
            if (cap != "") l = l " — *" cap "*"
            emit("p", l)
            continue
        }

        # tabela: linha com "|" seguida da linha separadora ---|---
        if (index(line, "|") && i + 1 <= n && L[i + 1] ~ /^[ \t]*\|?[ \t]*:?--+:?[ \t]*(\|[ \t]*:?--+:?[ \t]*)*\|?[ \t]*$/) {
            delete HC; delete RC
            nc = split_cells(line, HC)
            i += 2; nr = 0
            while (i <= n && trim(L[i]) != "" && index(L[i], "|")) {
                nr++
                k = split_cells(L[i], TMP)
                for (c = 1; c <= k; c++) RC[nr, c] = TMP[c]
                if (k > nc) nc = k
                i++
            }
            emit("code", render_table(nc, nr))
            continue
        }

        # "# " no corpo vira "##" (como o build.py: o h1 é o título do post);
        # um "# " inicial igual ao título é descartado (o embed já o mostra)
        if (startswith(line, "# ")) {
            i++
            if (!started && tolower(trim(substr(line, 3))) == TITLE) continue
            emit("h", "## " inline(substr(line, 3)))
            continue
        }
        if (startswith(line, "## ")) { emit("h", "## " inline(substr(line, 4))); i++; continue }
        if (startswith(line, "### ")) { emit("h", "### " inline(substr(line, 5))); i++; continue }

        # citação: linhas "> " seguidas formam um parágrafo só
        if (startswith(line, "> ")) {
            q = ""
            while (i <= n && startswith(L[i], "> ")) { q = (q == "" ? "" : q " ") substr(L[i], 3); i++ }
            emit("q", "> " inline(q))
            continue
        }

        # lista
        if (startswith(line, "- ")) { emit("li", "- " inline(substr(line, 3))); i++; continue }

        # linha em branco
        if (t == "") { i++; continue }

        # parágrafo
        np = 0; PL[++np] = line; i++
        while (i <= n && trim(L[i]) != "" && !(startswith(L[i], "# ") || startswith(L[i], "## ") \
               || startswith(L[i], "### ") || startswith(L[i], "> ") || startswith(L[i], "- ") \
               || startswith(L[i], "```"))) {
            PL[++np] = L[i]; i++
        }
        text = render_par(np)
        if (trim(text) != "[[TOC]]") emit("p", text)
    }
    print "COVER:" COVER
    printf "%s", BODY
}
AWK

# Prepara um post do blog para envio. Usa/preenche variáveis do chamador
# (escopo dinâmico): MARKDOWN_FILE, TIPO_LOWER, BLOG_FM, BLOG_BODY_START,
# BLOG_URL, SITE_URL -> CONTENT, BLOG_TITLE, BLOG_COVER, BLOG_BYLINE.
_blog_load_post() {
    local stem parent title
    stem="$(basename "$MARKDOWN_FILE")"; stem="${stem%.*}"
    parent="$(basename "$(dirname "$(realpath "$MARKDOWN_FILE")")")"

    title="${TITULO:-${BLOG_FM[title]:-}}"
    [[ -z "$title" ]] && title="$stem"
    BLOG_TITLE="$title"

    # Link do post: só deduzido quando o arquivo está numa pasta "posts"
    # (como em content/posts/); fora dela, use --url.
    if [[ -z "$BLOG_URL" && "$parent" == "posts" ]]; then
        BLOG_URL="$SITE_URL/posts/$(_urlencode "$stem").html"
    fi

    command -v awk &>/dev/null || { echo "Erro: 'awk' não está instalado."; return 1; }

    local raw_body body words minutes
    raw_body="$(tail -n +"$BLOG_BODY_START" "$MARKDOWN_FILE")"
    words=$(printf '%s' "$raw_body" | wc -w)
    minutes=$(_blog_reading_time "$words")

    # Linha de byline, como no cabeçalho do post no site.
    local date="${BLOG_FM[date]:-}" updated="${BLOG_FM[updated]:-}"
    updated="$(_trim "${updated//[\"\']/}")"
    local byline="" authorship classification
    [[ -n "$date" ]] && byline="Publicado em: $(_blog_format_date "$date")"
    [[ -n "$updated" ]] && byline+="${byline:+ · }Atualizado em: $(_blog_format_date "$updated")"
    byline+="${byline:+ · }$minutes min de leitura"
    local tags_raw="${BLOG_FM[tags]:-}" tag tags_out=""
    local -a tag_arr
    IFS=',' read -ra tag_arr <<< "$tags_raw"
    for tag in "${tag_arr[@]}"; do
        tag="$(_trim "$tag")"
        [[ -n "$tag" ]] && tags_out+="${tags_out:+, }$tag"
    done
    [[ -n "$tags_out" ]] && byline+=" · $tags_out"
    authorship="$(_blog_norm "${BLOG_FM[authorship]:-}")"
    case "$authorship" in
        human)        byline+=" · Feito por humano" ;;
        ai-assisted)  byline+=" · Auxiliado por IA" ;;
        ai-generated) byline+=" · Feito integralmente por IA" ;;
    esac
    classification="$(_blog_norm "${BLOG_FM[classification]:-}")"
    case "$classification" in
        "+14"|"14+"|teen) byline+=" · +14" ;;
        "18+"|adult)      byline+=" · +18" ;;
    esac
    [[ "$(_blog_norm "${BLOG_FM[development]:-}")" == "true" ]] && byline+=" · Em desenvolvimento"
    BLOG_BYLINE="*${byline}*"

    # Quebra de linha simples vira quebra de linha em "breaks: true" e em
    # posts com a tag Poesia (igual ao build.py); senão linhas seguidas
    # formam um só parágrafo.
    local hard=0
    [[ "$(_blog_norm "${BLOG_FM[breaks]:-}")" =~ ^(true|1|yes|sim)$ ]] && hard=1
    for tag in "${tag_arr[@]}"; do
        [[ "$(_trim "${tag,,}")" == "poesia" ]] && hard=1
    done

    # A decisão +18 é tomada uma única vez antes da distribuição aos destinos.
    local adult=0 conv first
    [[ "$classification" == "18+" || "$classification" == "adult" ]] && adult=1

    if (( adult )); then
        local body_head
        body_head="$(printf '%s\n' "$raw_body" | awk '
            /^[[:space:]]*!\[Capa do Post\]\(/ { print; exit }
        ')"
        if [[ -n "$body_head" ]]; then
            conv="$(printf '%s\n' "$body_head" | LC_ALL=C \
                BLOG_SITE="$SITE_URL" BLOG_DIR="$(dirname "$(realpath "$MARKDOWN_FILE")")" \
                BLOG_HARD="$hard" BLOG_TITLE="${BLOG_FM[title]:-$stem}" awk "$_BLOG_AWK_PROG")" || return 1
            first="${conv%%$'\n'*}"
            BLOG_COVER="${first#COVER:}"
        fi
    fi

    if (( adult && ! INCLUDE_ADULT_CONTENT )); then
        local excerpt="${BLOG_FM[excerpt]:-}"
        echo "Aviso: publicação +18 sem conteúdo; enviando apenas resumo, capa e link."
        body="${excerpt}${excerpt:+$'\n\n'}🔒 Conteúdo +18: o texto completo está no blog."
    else
        conv="$(printf '%s\n' "$raw_body" | LC_ALL=C \
            BLOG_SITE="$SITE_URL" BLOG_DIR="$(dirname "$(realpath "$MARKDOWN_FILE")")" \
            BLOG_HARD="$hard" BLOG_TITLE="${BLOG_FM[title]:-$stem}" awk "$_BLOG_AWK_PROG")" || return 1
        first="${conv%%$'\n'*}"
        BLOG_COVER="${first#COVER:}"
        if [[ "$conv" == *$'\n'* ]]; then body="${conv#*$'\n'}"; else body=""; fi
    fi

    if [[ "$TIPO_LOWER" == "simples" ]]; then
        CONTENT="**$title**"$'\n'"$BLOG_BYLINE"$'\n\n'"$body"
        [[ -n "$BLOG_URL" ]] && CONTENT+=$'\n\n'"$BLOG_URL"
    else
        CONTENT="$BLOG_BYLINE"$'\n\n'"$body"
    fi
    return 0
}

# ---- Ajuda ------------------------------------------------------------------
# send_msg --help             -> essencial (uso, tipos, opções principais)
# send_msg --help <seção>     -> detalhe de uma seção (ver _send_msg_help_sections)

_send_msg_help_essencial() {
    cat << 'EOF'
send_msg — envia um arquivo Markdown para webhooks (Discord, Fluxer, Stoat)

USO:
    send_msg <Tipo> <Arquivo.md> [Título] [Opções]
    send_msg --listar

TIPOS:
    Simples | Elegante | Alerta | Dinamico      (Dinamico exige [Título])

OPÇÕES PRINCIPAIS:
    --to <nome>           Envia só para os destinos que casarem
    -f, --file <arquivo>  Anexa um arquivo (Discord/Fluxer)
    --listar              Lista os destinos cadastrados
    -h, --help [seção]    Esta ajuda, ou o detalhe de uma seção

EXEMPLOS:
    send_msg Elegante ./notas.md --to "Devs"
    send_msg Elegante content/posts/Meu-Post.md       (post do blog, sem reescrever)

MAIS DETALHES:  send_msg --help <seção>
    tipos  opcoes  blog  webhooks  ambiente  exemplos  tudo
EOF
}

_send_msg_help_tipos() {
    cat << 'EOF'
TIPOS DE MENSAGEM:
    Simples         Texto puro sem caixa de destaque.
    Elegante        Caixa de Embed colorida, com timestamp automático (Discord/Fluxer).
    Alerta          Como Elegante + menção "@everyone" (pede confirmação se --to não for usado).
    Dinamico        Como Elegante + [Título] personalizado na primeira parte.

PARÂMETROS POSICIONAIS:
    <Tipo>          Estilo visual da mensagem (obrigatório).
    <Arquivo.md>    Caminho do arquivo Markdown contendo o texto da mensagem.
    [Título]        Título do Embed. Obrigatório apenas quando <Tipo> for "Dinamico"
                    (a menos que o arquivo seja um post do blog com "title:").
EOF
}

_send_msg_help_opcoes() {
    cat << 'EOF'
OPÇÕES:
    -h, --help [seção]    Exibe a ajuda (essencial) ou o detalhe de uma seção.
    --to <nome>           Filtra os destinatários. Casa por substring contra "Servidor",
                          "Canal", "Servidor - Canal" OU o nome da plataforma
                          (discord/fluxer/stoat). Aceita múltiplos alvos separados
                          por vírgula (ex: --to "Devs,stoat").
    -f, --file <arquivo>  Anexa um arquivo local (só Discord/Fluxer — Stoat ignora
                          anexos, ver PREMISSAS no topo do script).
    --mention <texto>     Texto da menção no tipo Alerta.
    --color <cor>         Cor do embed em hex (#3498db) ou decimal (3447003).
    --listar              Exibe a lista de servidores/canais/plataformas cadastrados e encerra.
    --url <url>           Link do post (por padrão deduzido se o arquivo estiver em "posts/").
EOF
}

_send_msg_help_blog() {
    cat << 'EOF'
MODO BLOG (posts do hgbits.github.io):
    Todo arquivo Markdown precisa conter front matter válido (--- ... ---)
    e é processado pelas regras do blog.

    Do front matter são usados: title (título do embed), date/updated, tags,
    authorship, classification, development, excerpt e breaks.
    O link do post (MSG_SITE_URL/posts/<arquivo>.html) vira a url do embed.

    O Markdown é convertido como o build.py entende:
      - linhas seguidas viram um parágrafo; quebra só com "breaks: true", tag
        Poesia, dois espaços ou "\" no fim da linha
      - [[TOC]] é removido; "# " vira "##"; "# Título" inicial igual ao título sai
      - ![Capa do Post](...) vira a capa do embed (Discord/Fluxer; Stoat não);
        outras imagens viram links
      - links para outro post .md viram a URL da página (se o .md existir ao
        lado do arquivo); links que não dá pra resolver viram só o texto
      - tabelas viram bloco de código alinhado

    Posts "classification: 18+" exigem confirmação interativa. Se confirmado,
    o conteúdo é enviado; se recusado ou sem terminal, somente resumo, capa
    e link são publicados, sem anexos.
EOF
}

_send_msg_help_webhooks() {
    cat << 'EOF'
FORMATO DO ARQUIVO DE WEBHOOKS (~/.webhooks.txt):
    Uma linha "# nome" antes de um bloco define o nome do SERVIDOR.
    Cada "# nome" seguinte, antes de uma URL, define o CANAL daquela URL.
    Uma linha em branco encerra o bloco do servidor atual.
    Cada URL leva o prefixo "plataforma|" (discord, fluxer ou stoat).
    O prefixo é opcional só pra discord.com/discordapp.com (compat. antiga).

        # servidor1
        # canal-geral
        discord|https://discord.com/api/webhooks/...
        # canal-anuncios
        fluxer|https://fluxer.app/api/webhooks/...
        # canal-random
        stoat|https://stoat.chat/api/webhooks/...

        # servidor2
        discord|https://discord.com/api/webhooks/...#rotulo extra
EOF
}

_send_msg_help_ambiente() {
    cat << 'EOF'
CONFIGURAÇÃO E AMBIENTE:
    Arquivo de webhooks:  ~/.webhooks.txt  (ou MSG_WEBHOOKS_FILE)
    Arquivo de log:       ~/.webhooks.log  (ou MSG_WEBHOOKS_LOG)
    Site dos posts:       https://hgbits.github.io  (ou MSG_SITE_URL)
    Dependências:         'jq' e 'curl' devem estar instalados no sistema
                          ('awk' também, para converter os posts).
    Permissão:            o arquivo de webhooks guarda credenciais; use chmod 600.
EOF
}

_send_msg_help_exemplos() {
    cat << 'EOF'
EXEMPLOS:
    1. Enviar um aviso simples para todos os webhooks configurados:
       send_msg Simples ./notas.md

    2. Enviar embed com título só para os alvos do Stoat:
       send_msg Dinamico ./release.md "Release v2.0" --to "stoat"

    3. Enviar um alerta com anexo, só pra Discord e Fluxer:
       send_msg Alerta ./build_log.txt -f ./build.zip --to "discord,fluxer"

    4. Listar os destinatários cadastrados:
       send_msg --listar

    5. Publicar um post (título, capa e metadados saem do front matter):
       send_msg Elegante ~/hgbits.github.io/content/posts/Meu-Post.md --to "Devs"

    6. Post fora de "posts/": informe o link você mesmo:
       send_msg Dinamico ./rascunho.md --url https://hgbits.github.io/posts/X.html
EOF
}

_send_msg_help() {
    local section="${1,,}"
    case "$section" in
        "")
            _send_msg_help_essencial ;;
        tipos|tipo)
            _send_msg_help_tipos ;;
        opcoes|opções|opcao|opção|flags)
            _send_msg_help_opcoes ;;
        blog|posts|post)
            _send_msg_help_blog ;;
        webhooks|webhook|arquivo)
            _send_msg_help_webhooks ;;
        ambiente|config|configuracao|configuração)
            _send_msg_help_ambiente ;;
        exemplos|exemplo)
            _send_msg_help_exemplos ;;
        tudo|all|completo)
            _send_msg_help_essencial; echo
            _send_msg_help_tipos; echo
            _send_msg_help_opcoes; echo
            _send_msg_help_blog; echo
            _send_msg_help_webhooks; echo
            _send_msg_help_ambiente; echo
            _send_msg_help_exemplos ;;
        *)
            echo "Seção desconhecida: '$1'"
            echo "Seções: tipos  opcoes  blog  webhooks  ambiente  exemplos  tudo"
            return 1 ;;
    esac
}

send_msg() {
    # 1. Caminho da lista de webhooks, log e limites
    local WEBHOOKS_FILE="${MSG_WEBHOOKS_FILE:-$HOME/.webhooks.txt}"
    local LOGFILE="${MSG_WEBHOOKS_LOG:-$HOME/.webhooks.log}"
    local COLOR_PADRAO=3447003    # azul
    local COLOR_ALERTA=16766720   # amarelo
    local MENTION_TEXT="Nova atualização disponível!"

    # 2. Parse de flags (--to, --file, --listar, --help [seção], --mention, --color)
    local ONLY_LIST="" LISTAR=0 SHOW_HELP=0 HELP_SECTION="" COLOR_OVERRIDE=""
    local URL_OVERRIDE="" INCLUDE_ADULT_CONTENT=1
    local SITE_URL="${MSG_SITE_URL:-https://hgbits.github.io}"
    SITE_URL="${SITE_URL%/}"
    local -a ATTACHMENTS=()
    local ARGS=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                SHOW_HELP=1; shift
                # Seção opcional: só consome o próximo argumento se ainda não
                # houve posicionais e ele não for uma flag (ex: --help webhooks)
                if [[ $# -gt 0 && "$1" != -* && ${#ARGS[@]} -eq 0 ]]; then
                    HELP_SECTION="$1"; shift
                fi ;;
            --help=*)
                SHOW_HELP=1; HELP_SECTION="${1#--help=}"; shift ;;
            --to)
                ONLY_LIST="$2"; shift 2 ;;
            --to=*)
                ONLY_LIST="${1#--to=}"; shift ;;
            -f|--file)
                ATTACHMENTS+=("$2"); shift 2 ;;
            --file=*)
                ATTACHMENTS+=("${1#--file=}"); shift ;;
            --mention)
                MENTION_TEXT="$2"; shift 2 ;;
            --mention=*)
                MENTION_TEXT="${1#--mention=}"; shift ;;
            --color)
                COLOR_OVERRIDE="$2"; shift 2 ;;
            --color=*)
                COLOR_OVERRIDE="${1#--color=}"; shift ;;
            --url)
                URL_OVERRIDE="$2"; shift 2 ;;
            --url=*)
                URL_OVERRIDE="${1#--url=}"; shift ;;
            --listar)
                LISTAR=1; shift ;;
            -*)
                echo "Erro: opção desconhecida '$1'." >&2
                return 2 ;;
            *)
                ARGS+=("$1"); shift ;;
        esac
    done
    set -- "${ARGS[@]}"

    # 2a. Exibe o --help prioritariamente (sem exigir dependências ou arquivos)
    if [[ "$SHOW_HELP" -eq 1 ]]; then
        _send_msg_help "$HELP_SECTION"
        return $?
    fi

    # 3. Validações iniciais de ambiente
    if ! command -v jq &> /dev/null; then
        echo "Erro: 'jq' não está instalado."
        return 1
    fi
    if [[ ! -f "$WEBHOOKS_FILE" ]]; then
        echo "Erro: Arquivo '$WEBHOOKS_FILE' não encontrado."
        if [[ -f "$HOME/.discord_webhooks.txt" ]]; then
            echo "Encontrei '$HOME/.discord_webhooks.txt' do script antigo (send_discord)."
            echo "Migre pra cá: cp \"$HOME/.discord_webhooks.txt\" \"$WEBHOOKS_FILE\""
            echo "(as URLs do Discord continuam funcionando sem prefixo; adicione fluxer|/stoat| pros novos alvos)"
        else
            echo "Crie com: touch \"$WEBHOOKS_FILE\" && chmod 600 \"$WEBHOOKS_FILE\""
        fi
        return 1
    fi

    # Aviso de permissão: o arquivo guarda webhooks válidos (credenciais)
    local FILE_PERMS
    FILE_PERMS=$(stat -c %a "$WEBHOOKS_FILE" 2>/dev/null)
    if [[ -n "$FILE_PERMS" && "$FILE_PERMS" != "600" ]]; then
        echo "Aviso: '$WEBHOOKS_FILE' está com permissão $FILE_PERMS (esperado: 600)."
        echo "  Esse arquivo contém webhooks válidos. Considere: chmod 600 \"$WEBHOOKS_FILE\""
    fi

    # Validação dos anexos
    local att
    for att in "${ATTACHMENTS[@]}"; do
        if [[ ! -f "$att" ]]; then
            echo "Erro: Arquivo de anexo '$att' não encontrado."
            return 1
        fi
    done

    # Validação e conversão de --color (hex #rrggbb ou decimal)
    local EFFECTIVE_COLOR_PADRAO="$COLOR_PADRAO"
    local EFFECTIVE_COLOR_ALERTA="$COLOR_ALERTA"
    if [[ -n "$COLOR_OVERRIDE" ]]; then
        local hex="${COLOR_OVERRIDE#\#}"
        local dec
        if [[ "$hex" =~ ^[0-9A-Fa-f]{6}$ ]]; then
            dec=$((16#$hex))
        elif [[ "$COLOR_OVERRIDE" =~ ^[0-9]+$ ]]; then
            dec="$COLOR_OVERRIDE"
        else
            echo "Erro: --color inválido. Use hex (#3498db) ou decimal (3447003)."
            return 1
        fi
        EFFECTIVE_COLOR_PADRAO="$dec"
        EFFECTIVE_COLOR_ALERTA="$dec"
    fi

    # 4. Modo --listar: mostra os nomes cadastrados e sai
    if [[ "$LISTAR" -eq 1 ]]; then
        echo "Destinos em $WEBHOOKS_FILE:"
        local line SERVER="" CHANNEL="" URL_OUT LABEL_OUT PLATFORM_OUT
        while IFS= read -r line || [[ -n "$line" ]]; do
            if _process_webhook_line "$line"; then
                echo "  - [${PLATFORM_DISPLAY[$PLATFORM_OUT]}] ${LABEL_OUT:-$URL_OUT}"
            fi
        done < "$WEBHOOKS_FILE"
        return 0
    fi

    # 5. Leitura dos argumentos posicionais
    if [[ $# -lt 2 ]]; then
        echo "Uso incorreto."
        echo "Sintaxe: send_msg <Tipo> <Arquivo.md> [Título] [--to nome] [-f anexo] [--listar] [--url link]"
        echo ""
        echo "Tipos disponíveis: Simples | Elegante | Alerta | Dinamico"
        echo "Use 'send_msg --help' (essencial) ou 'send_msg --help tudo' (completo)."
        return 1
    fi

    local TIPO="$1"
    local MARKDOWN_FILE="$2"
    local TITULO="$3"

    if [[ ! -f "$MARKDOWN_FILE" ]]; then
        echo "Erro: Arquivo markdown '$MARKDOWN_FILE' não encontrado."
        return 1
    fi

    local TIPO_LOWER="${TIPO,,}"
    if [[ "$TIPO_LOWER" != "simples" && "$TIPO_LOWER" != "elegante" && "$TIPO_LOWER" != "alerta" && "$TIPO_LOWER" != "dinamico" ]]; then
        echo "Erro: Tipo '$TIPO' não reconhecido."
        return 1
    fi

    # Fluxo único: todo Markdown precisa de front matter válido.
    local BLOG_URL="$URL_OVERRIDE" BLOG_TITLE="" BLOG_COVER="" BLOG_BYLINE=""
    local -A BLOG_FM=()
    local BLOG_HAS_FM=0 BLOG_BODY_START=1
    if ! _blog_parse_frontmatter "$MARKDOWN_FILE"; then
        echo "Erro: '$MARKDOWN_FILE' precisa começar com front matter válido (--- ... ---)."
        return 1
    fi

    local classification
    classification="$(_blog_norm "${BLOG_FM[classification]:-}")"
    if [[ "$classification" == "18+" || "$classification" == "adult" ]]; then
        if _confirm_adult_content; then
            INCLUDE_ADULT_CONTENT=1
        else
            INCLUDE_ADULT_CONTENT=0
        fi
    fi

    local CONTENT
    _blog_load_post || return 1
    if [[ -z "$CONTENT" ]]; then
        echo "Erro: o arquivo '$MARKDOWN_FILE' está vazio."
        return 1
    fi

    # Título do embed: título posicional, se informado, ou title do front matter.
    local EMBED_TITLE=""
    [[ "$TIPO_LOWER" != "simples" ]] && EMBED_TITLE="$BLOG_TITLE"
    if [[ "$TIPO_LOWER" == "dinamico" && -z "$EMBED_TITLE" ]]; then
        echo "Erro: O tipo 'Dinamico' exige um título (3º parâmetro ou 'title:' no front matter)."
        return 1
    fi

    # Confirmação de segurança: Alerta sem --to menciona @everyone em TODOS
    # os alvos cadastrados de uma vez (nas 3 plataformas).
    if [[ "$TIPO_LOWER" == "alerta" && -z "$ONLY_LIST" ]]; then
        local total_targets
        total_targets=$(grep -Ecv '^[[:space:]]*$|^[[:space:]]*#' "$WEBHOOKS_FILE")
        local CONFIRMA
        read -rp "Isso vai mencionar @everyone em $total_targets destino(s), sem filtro --to. Confirma? [s/N] " CONFIRMA
        if [[ ! "$CONFIRMA" =~ ^[Ss]$ ]]; then
            echo "Cancelado."
            return 1
        fi
    fi

    local TS
    TS=$(date -u +"%Y-%m-%dT%H:%M:%S.000Z")

    # 6. Cache de payloads por plataforma (chunking depende do limite de
    # cada uma, então não dá pra montar um único conjunto de payloads).
    local -A _PAYLOAD_STORE=()   # chave "$platform:$idx" -> payload JSON
    local -A _PAYLOAD_COUNT=()   # chave "$platform" -> nº de partes
    local -A _PAYLOAD_DONE=()    # chave "$platform" -> já processado?
    local -A _ATTACH_WARNED=()   # avisa só uma vez por plataforma sem anexo

    _ensure_payloads_for() {
        local platform="$1"
        [[ -n "${_PAYLOAD_DONE[$platform]:-}" ]] && return 0

        local content_limit="${PLATFORM_CONTENT_LIMIT[$platform]}"
        local embed_limit="${PLATFORM_EMBED_LIMIT[$platform]}"
        local -a payloads=()

        case "$TIPO_LOWER" in
            simples)
                _split_chunks "$CONTENT" "$content_limit"
                for c in "${CHUNKS[@]}"; do
                    payloads+=("$(jq -n --arg content "$c" '{content: $content}')")
                done
                ;;
            elegante|alerta|dinamico)
                _split_chunks "$CONTENT" "$embed_limit"
                local color="$EFFECTIVE_COLOR_PADRAO"
                [[ "$TIPO_LOWER" == "alerta" ]] && color="$EFFECTIVE_COLOR_ALERTA"
                local i=0
                for c in "${CHUNKS[@]}"; do
                    # título, link do post e capa só vão no 1º pedaço
                    local embed e_title="" e_url="" e_img=""
                    if [[ $i -eq 0 ]]; then
                        e_title="$EMBED_TITLE"; e_url="$BLOG_URL"; e_img="$BLOG_COVER"
                    fi
                    embed="$(_build_embed_json "$platform" "$c" "$color" "$e_title" "$TS" "$e_url" "$e_img")"
                    if [[ "$TIPO_LOWER" == "alerta" && $i -eq 0 ]]; then
                        payloads+=("$(jq -n --arg mention "@everyone 🚨 $MENTION_TEXT" --argjson e "$embed" \
                            '{content: $mention, embeds: [$e]}')")
                    else
                        payloads+=("$(jq -n --argjson e "$embed" '{embeds: [$e]}')")
                    fi
                    ((i++))
                done
                ;;
        esac

        local idx=0
        for p in "${payloads[@]}"; do
            _PAYLOAD_STORE["$platform:$idx"]="$p"
            ((idx++))
        done
        _PAYLOAD_COUNT[$platform]=$idx
        _PAYLOAD_DONE[$platform]=1
    }

    local SEND_ATTACHMENTS=1
    if [[ "${classification:-}" == "18+" || "${classification:-}" == "adult" ]] && (( ! INCLUDE_ADULT_CONTENT )); then
        SEND_ATTACHMENTS=0
        echo "Anexos omitidos porque o conteúdo +18 não foi autorizado."
    fi
    echo "Preparando envio no modelo: $TIPO"
    (( SEND_ATTACHMENTS )) && [[ ${#ATTACHMENTS[@]} -gt 0 ]] && echo "Anexos: ${ATTACHMENTS[*]} (só aplicados em Discord/Fluxer)"
    echo "-----------------------------------"

    # 7. Processamento do arquivo de webhooks e envio
    local line SERVER="" CHANNEL="" URL_OUT LABEL_OUT PLATFORM_OUT
    local send_it target ok_any=0
    local -a WANTED
    if [[ -n "$ONLY_LIST" ]]; then
        IFS=',' read -ra WANTED <<< "$ONLY_LIST"
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        _process_webhook_line "$line" || continue
        local url="$URL_OUT" label="$LABEL_OUT" platform="$PLATFORM_OUT"

        send_it=1
        if [[ -n "$ONLY_LIST" ]]; then
            send_it=0
            local match_str="${platform} ${label}"
            for target in "${WANTED[@]}"; do
                target="$(_trim "$target")"
                [[ "${match_str,,}" == *"${target,,}"* ]] && send_it=1
            done
        fi
        [[ "$send_it" -eq 0 ]] && continue

        _ensure_payloads_for "$platform"
        local n_payloads="${_PAYLOAD_COUNT[$platform]}"

        local usar_anexo=0
        if (( SEND_ATTACHMENTS )) && [[ ${#ATTACHMENTS[@]} -gt 0 ]]; then
            if [[ "${PLATFORM_SUPPORTS_ATTACH[$platform]}" -eq 1 ]]; then
                usar_anexo=1
            elif [[ -z "${_ATTACH_WARNED[$platform]:-}" ]]; then
                echo "Aviso: ${PLATFORM_DISPLAY[$platform]} não suporta os anexos deste script — enviando só o texto/embed pros alvos dessa plataforma."
                _ATTACH_WARNED[$platform]=1
            fi
        fi

        local nome_exibicao="[${PLATFORM_DISPLAY[$platform]}] ${label:-${url:0:45}}"
        local p_idx
        for (( p_idx=0; p_idx<n_payloads; p_idx++ )); do
            local PAYLOAD="${_PAYLOAD_STORE["$platform:$p_idx"]}"
            echo -n "Enviando para: ${nome_exibicao}... "
            local RESPONSE HTTP_STATUS BODY
            local curl_args=(-s -w $'\n%{http_code}' -X POST)
            local PAYLOAD_TMP=""

            # Anexos só vão junto do primeiro pedaço da mensagem, e só se a
            # plataforma suportar.
            if [[ "$usar_anexo" -eq 1 && $p_idx -eq 0 ]]; then
                PAYLOAD_TMP=$(mktemp)
                printf '%s' "$PAYLOAD" > "$PAYLOAD_TMP"
                # "<" faz o curl LER o conteúdo do arquivo como valor do
                # campo (sem tratá-lo como upload). Usar "@" aqui (ou nada)
                # manda o path como string literal e quebra o envio.
                curl_args+=(-F "payload_json=<${PAYLOAD_TMP};type=application/json")
                local idx=0
                local a
                for a in "${ATTACHMENTS[@]}"; do
                    curl_args+=(-F "files[$idx]=@$a")
                    ((idx++))
                done
            else
                curl_args+=(-H "Content-Type: application/json" -d "$PAYLOAD")
            fi

            if ! RESPONSE=$(curl "${curl_args[@]}" "$url"); then
                echo "❌ FALHA DE REDE (curl não conseguiu conectar)"
                echo "$(date -Iseconds) plataforma=$platform tipo=$TIPO destino=\"$nome_exibicao\" status=REDE_FALHOU" >> "$LOGFILE"
                [[ -n "$PAYLOAD_TMP" ]] && rm -f "$PAYLOAD_TMP"
                continue
            fi
            HTTP_STATUS="${RESPONSE##*$'\n'}"
            BODY="${RESPONSE%$'\n'*}"

            # Rate limit: espera o tempo pedido e tenta de novo
            if [[ "$HTTP_STATUS" -eq 429 ]]; then
                local RETRY_AFTER
                RETRY_AFTER=$(echo "$BODY" | jq -r '.retry_after // 1')
                echo "429 (rate limit), aguardando ${RETRY_AFTER}s..."
                sleep "$RETRY_AFTER"
                RESPONSE=$(curl "${curl_args[@]}" "$url")
                HTTP_STATUS="${RESPONSE##*$'\n'}"
                BODY="${RESPONSE%$'\n'*}"
                echo -n "retry: "
            # Erro do lado do servidor (5xx): uma segunda tentativa após pausa curta
            elif [[ "$HTTP_STATUS" -ge 500 && "$HTTP_STATUS" -le 599 ]]; then
                echo -n "$HTTP_STATUS (erro do servidor), tentando de novo em 2s... "
                sleep 2
                RESPONSE=$(curl "${curl_args[@]}" "$url")
                HTTP_STATUS="${RESPONSE##*$'\n'}"
                BODY="${RESPONSE%$'\n'*}"
                echo -n "retry: "
            fi

            if [[ "$HTTP_STATUS" -eq 204 || "$HTTP_STATUS" -eq 200 ]]; then
                echo "✅ OK ($HTTP_STATUS)"
                ok_any=1
            else
                echo "❌ FALHOU ($HTTP_STATUS) — ${BODY:0:200}"
            fi

            [[ -n "$PAYLOAD_TMP" ]] && rm -f "$PAYLOAD_TMP"

            echo "$(date -Iseconds) plataforma=$platform tipo=$TIPO destino=\"$nome_exibicao\" status=$HTTP_STATUS" >> "$LOGFILE"
        done
        sleep 0.3
    done < "$WEBHOOKS_FILE"

    unset -f _ensure_payloads_for

    echo "-----------------------------------"
    if [[ -n "$ONLY_LIST" && "$ok_any" -eq 0 ]]; then
        echo "Nenhum destino bateu com --to \"$ONLY_LIST\". Confira os nomes com: send_msg --listar"
    fi
    echo "Envio concluído! (log: $LOGFILE)"
}
