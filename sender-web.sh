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
# ============================================================================

# ---- Configuração por plataforma -------------------------------------------
declare -A PLATFORM_CONTENT_LIMIT=( [discord]=2000 [fluxer]=2000 [stoat]=2000 )
declare -A PLATFORM_EMBED_LIMIT=(   [discord]=4096 [fluxer]=4096 [stoat]=4096 )
declare -A PLATFORM_COLOR_KEY=(     [discord]=color [fluxer]=color [stoat]=colour )
declare -A PLATFORM_SUPPORTS_TS=(   [discord]=1 [fluxer]=1 [stoat]=0 )
declare -A PLATFORM_SUPPORTS_ATTACH=( [discord]=1 [fluxer]=1 [stoat]=0 )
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
# cor certa (color/colour), inclui "title" só se não vazio, e só inclui
# "timestamp" se a plataforma suportar.
_build_embed_json() {
    local platform="$1" desc="$2" color="$3" title="$4" ts="$5"
    local color_key="${PLATFORM_COLOR_KEY[$platform]}"
    local include_ts="false"
    [[ "${PLATFORM_SUPPORTS_TS[$platform]}" -eq 1 ]] && include_ts="true"

    jq -n \
        --arg desc "$desc" \
        --arg colorKey "$color_key" \
        --argjson color "$color" \
        --arg title "$title" \
        --arg ts "$ts" \
        --argjson includeTs "$include_ts" \
        '
        {description: $desc}
        + {($colorKey): $color}
        + (if ($title != "") then {title: $title} else {} end)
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

EXEMPLO:
    send_msg Elegante ./notas.md --to "Devs"

MAIS DETALHES:  send_msg --help <seção>
    tipos  opcoes  webhooks  ambiente  exemplos  tudo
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
    [Título]        Título do Embed. Obrigatório apenas quando <Tipo> for "Dinamico".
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
    Dependências:         'jq' e 'curl' devem estar instalados no sistema.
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
            _send_msg_help_webhooks; echo
            _send_msg_help_ambiente; echo
            _send_msg_help_exemplos ;;
        *)
            echo "Seção desconhecida: '$1'"
            echo "Seções: tipos  opcoes  webhooks  ambiente  exemplos  tudo"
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
            --listar)
                LISTAR=1; shift ;;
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
        echo "Sintaxe: send_msg <Tipo> <Arquivo.md> [Título] [--to nome] [-f anexo] [--listar]"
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

    local CONTENT
    CONTENT=$(cat "$MARKDOWN_FILE")
    if [[ -z "$CONTENT" ]]; then
        echo "Erro: o arquivo '$MARKDOWN_FILE' está vazio."
        return 1
    fi

    local TIPO_LOWER="${TIPO,,}"
    if [[ "$TIPO_LOWER" == "dinamico" && -z "$TITULO" ]]; then
        echo "Erro: O tipo 'Dinamico' exige um título como terceiro parâmetro."
        return 1
    fi
    if [[ "$TIPO_LOWER" != "simples" && "$TIPO_LOWER" != "elegante" && "$TIPO_LOWER" != "alerta" && "$TIPO_LOWER" != "dinamico" ]]; then
        echo "Erro: Tipo '$TIPO' não reconhecido."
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
            elegante)
                _split_chunks "$CONTENT" "$embed_limit"
                for c in "${CHUNKS[@]}"; do
                    local embed
                    embed="$(_build_embed_json "$platform" "$c" "$EFFECTIVE_COLOR_PADRAO" "" "$TS")"
                    payloads+=("$(jq -n --argjson e "$embed" '{embeds: [$e]}')")
                done
                ;;
            alerta)
                _split_chunks "$CONTENT" "$embed_limit"
                local i=0
                for c in "${CHUNKS[@]}"; do
                    local embed
                    embed="$(_build_embed_json "$platform" "$c" "$EFFECTIVE_COLOR_ALERTA" "" "$TS")"
                    if [[ $i -eq 0 ]]; then
                        payloads+=("$(jq -n --arg mention "@everyone 🚨 $MENTION_TEXT" --argjson e "$embed" \
                            '{content: $mention, embeds: [$e]}')")
                    else
                        payloads+=("$(jq -n --argjson e "$embed" '{embeds: [$e]}')")
                    fi
                    ((i++))
                done
                ;;
            dinamico)
                _split_chunks "$CONTENT" "$embed_limit"
                local i=0
                for c in "${CHUNKS[@]}"; do
                    local embed
                    if [[ $i -eq 0 ]]; then
                        embed="$(_build_embed_json "$platform" "$c" "$EFFECTIVE_COLOR_PADRAO" "$TITULO" "$TS")"
                    else
                        embed="$(_build_embed_json "$platform" "$c" "$EFFECTIVE_COLOR_PADRAO" "" "$TS")"
                    fi
                    payloads+=("$(jq -n --argjson e "$embed" '{embeds: [$e]}')")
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

    echo "Preparando envio no modelo: $TIPO"
    [[ ${#ATTACHMENTS[@]} -gt 0 ]] && echo "Anexos: ${ATTACHMENTS[*]} (só aplicados em Discord/Fluxer)"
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
        if [[ ${#ATTACHMENTS[@]} -gt 0 ]]; then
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
