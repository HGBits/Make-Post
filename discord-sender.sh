send_discord2() {
    # 1. Caminho da lista de webhooks e limites
    local WEBHOOKS_FILE="${DISCORD_WEBHOOKS_FILE:-$HOME/.discord_webhooks.txt}"
    local CONTENT_LIMIT=2000      # limite do Discord para "content"
    local EMBED_DESC_LIMIT=4096   # limite do Discord para "description" de embed
    local COLOR_PADRAO=3447003    # azul
    local COLOR_ALERTA=16766720   # amarelo

    # 2. Parse de flags (--to, --file, --listar, --help)
    local ONLY_LIST="" LISTAR=0 ATTACHMENT="" SHOW_HELP=0
    local ARGS=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                SHOW_HELP=1; shift ;;
            --to)
                ONLY_LIST="$2"; shift 2 ;;
            --to=*)
                ONLY_LIST="${1#--to=}"; shift ;;
            -f|--file)
                ATTACHMENT="$2"; shift 2 ;;
            --file=*)
                ATTACHMENT="${1#--file=}"; shift ;;
            --listar)
                LISTAR=1; shift ;;
            *)
                ARGS+=("$1"); shift ;;
        esac
    done
    set -- "${ARGS[@]}"

    # 2a. Exibe o --help prioritariamente (sem exigir dependências ou arquivos)
    if [[ "$SHOW_HELP" -eq 1 ]]; then
        cat << 'EOF'
USO:
    send_discord2 <Tipo> <Arquivo.md> [Título] [Opções]
    send_discord2 --listar

DESCRIÇÃO:
    Envia o conteúdo de um arquivo Markdown para os webhooks do Discord
    configurados. Suporta divisão automática de mensagens longas, envio 
    de anexos e tratamento de rate limit (HTTP 429).

PARÂMETROS POSICIONAIS:
    <Tipo>          Estilo visual da mensagem (obrigatório).
    <Arquivo.md>    Caminho do arquivo Markdown contendo o texto da mensagem.
    [Título]        Título do Embed. Obrigatório apenas quando <Tipo> for "Dinamico".

TIPOS DE MENSAGEM:
    Simples         Texto puro sem caixa de destaque (até 2000 caracteres/bloco).
    Elegante        Caixa de Embed na cor azul padrão (até 4096 caracteres/bloco).
    Alerta          Caixa de Embed amarela com menção '@everyone 🚨 Nova atualização disponível!'.
    Dinamico        Caixa de Embed azul com um [Título] personalizado na primeira parte.

OPÇÕES:
    -h, --help            Exibe esta mensagem de ajuda.
    --to <nome>           Filtra os destinatários pelo rótulo no arquivo de webhooks.
                          Aceita múltiplos alvos separados por vírgula (ex: --to "Devs,Prod").
    -f, --file <arquivo>  Anexa um arquivo local (enviado junto do primeiro bloco da mensagem).
    --listar              Exibe a lista de servidores e rótulos cadastrados e encerra.

CONFIGURAÇÃO E AMBIENTE:
    Arquivo padrão:       ~/.discord_webhooks.txt
    Variável de ambiente: DISCORD_WEBHOOKS_FILE (permite alterar o caminho do arquivo padrão).
    Dependências:         'jq' e 'curl' devem estar instalados no sistema.

EXEMPLOS:
    1. Enviar um aviso simples para todos os webhooks configurados:
       send_discord2 Simples ./notas.md

    2. Enviar embed com título para destinatários específicos:
       send_discord2 Dinamico ./release.md "Release v2.0" --to "Geral, Anúncios"

    3. Enviar um alerta com arquivo anexado:
       send_discord2 Alerta ./build_log.txt -f ./build.zip --to "SysOps"

    4. Listar os destinatários cadastrados:
       send_discord2 --listar
EOF
        return 0
    fi

    # 3. Validações iniciais de ambiente
    if ! command -v jq &> /dev/null; then
        echo "Erro: 'jq' não está instalado."
        return 1
    fi
    if [[ ! -f "$WEBHOOKS_FILE" ]]; then
        echo "Erro: Arquivo '$WEBHOOKS_FILE' não encontrado."
        echo "Crie com: touch \"$WEBHOOKS_FILE\" && chmod 600 \"$WEBHOOKS_FILE\""
        return 1
    fi

    # Validação do anexo
    if [[ -n "$ATTACHMENT" && ! -f "$ATTACHMENT" ]]; then
        echo "Erro: Arquivo de anexo '$ATTACHMENT' não encontrado."
        return 1
    fi

    # 4. Modo --listar: mostra os nomes cadastrados e sai
    if [[ "$LISTAR" -eq 1 ]]; then
        echo "Servidores em $WEBHOOKS_FILE:"
        local line url inline_label context="" label
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="$(echo -n "$line" | xargs)"
            if [[ -z "$line" ]]; then
                context=""
                continue
            fi
            if [[ "$line" =~ ^# ]]; then
                local comment="${line#\#}"
                comment="$(echo -n "$comment" | xargs)"
                if [[ -n "$comment" ]]; then
                    if [[ -n "$context" ]]; then context="$context - $comment"; else context="$comment"; fi
                fi
                continue
            fi

            url="${line%%#*}"; inline_label="${line#*#}"
            [[ "$inline_label" == "$line" ]] && inline_label=""
            url="$(echo -n "$url" | xargs)"; inline_label="$(echo -n "$inline_label" | xargs)"

            if [[ -n "$context" && -n "$inline_label" ]]; then
                label="$context ($inline_label)"
            elif [[ -n "$context" ]]; then
                label="$context"
            else
                label="$inline_label"
            fi
            context=""

            echo "  - ${label:-$url}"
        done < "$WEBHOOKS_FILE"
        return 0
    fi

    # 5. Leitura dos argumentos posicionais
    if [[ $# -lt 2 ]]; then
        echo "Uso incorreto."
        echo "Sintaxe: send_discord2 <Tipo> <Arquivo.md> [Título] [--to nome] [--file anexo.ext] [--listar]"
        echo ""
        echo "Tipos disponíveis: Simples | Elegante | Alerta | Dinamico"
        echo "Use 'send_discord2 --help' para ver a documentação completa."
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
    local TIPO_LOWER="${TIPO,,}"

    if [[ "$TIPO_LOWER" == "dinamico" && -z "$TITULO" ]]; then
        echo "Erro: O tipo 'Dinamico' exige um título como terceiro parâmetro."
        return 1
    fi

    # 6. Função interna: quebra texto em pedaços <= $2 caracteres
    _split_chunks() {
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
            CHUNKS+=("${remaining:0:cutlen}")
            remaining="${remaining:cutlen}"
            remaining="${remaining#$'\n'}"
        done
        CHUNKS+=("$remaining")
    }

    # 7. Monta os payloads
    local -a PAYLOADS
    case "$TIPO_LOWER" in
        simples)
            _split_chunks "$CONTENT" "$CONTENT_LIMIT"
            PAYLOADS=()
            for c in "${CHUNKS[@]}"; do
                PAYLOADS+=("$(jq -n --arg content "$c" '{content: $content}')")
            done
            ;;
        elegante)
            _split_chunks "$CONTENT" "$EMBED_DESC_LIMIT"
            PAYLOADS=()
            for c in "${CHUNKS[@]}"; do
                PAYLOADS+=("$(jq -n --arg desc "$c" --argjson color "$COLOR_PADRAO" '{embeds: [{description: $desc, color: $color}]}')")
            done
            ;;
        alerta)
            _split_chunks "$CONTENT" "$EMBED_DESC_LIMIT"
            PAYLOADS=()
            local i=0
            for c in "${CHUNKS[@]}"; do
                if [[ $i -eq 0 ]]; then
                    PAYLOADS+=("$(jq -n --arg desc "$c" --argjson color "$COLOR_ALERTA" \
                        '{content: "@everyone 🚨 Nova atualização disponível!", embeds: [{description: $desc, color: $color}]}')")
                else
                    PAYLOADS+=("$(jq -n --arg desc "$c" --argjson color "$COLOR_ALERTA" '{embeds: [{description: $desc, color: $color}]}')")
                fi
                ((i++))
            done
            ;;
        dinamico)
            _split_chunks "$CONTENT" "$EMBED_DESC_LIMIT"
            PAYLOADS=()
            local i=0
            for c in "${CHUNKS[@]}"; do
                if [[ $i -eq 0 ]]; then
                    PAYLOADS+=("$(jq -n --arg title "$TITULO" --arg desc "$c" --argjson color "$COLOR_PADRAO" \
                        '{embeds: [{title: $title, description: $desc, color: $color}]}')")
                else
                    PAYLOADS+=("$(jq -n --arg desc "$c" --argjson color "$COLOR_PADRAO" '{embeds: [{description: $desc, color: $color}]}')")
                fi
                ((i++))
            done
            ;;
        *)
            echo "Erro: Tipo '$TIPO' não reconhecido."
            return 1
            ;;
    esac

    if [[ ${#PAYLOADS[@]} -gt 1 ]]; then
        echo "Mensagem dividida em ${#PAYLOADS[@]} partes (limite do Discord)."
    fi

    echo "Preparando envio no modelo: $TIPO"
    [[ -n "$ATTACHMENT" ]] && echo "Anexo: $ATTACHMENT"
    echo "-----------------------------------"

    # 8. Processamento do arquivo de webhooks e envio
    local line url inline_label context="" label send_it target ok_any=0
    local -a WANTED
    if [[ -n "$ONLY_LIST" ]]; then
        IFS=',' read -ra WANTED <<< "$ONLY_LIST"
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(echo -n "$line" | xargs)"
        
        if [[ -z "$line" ]]; then
            context=""
            continue
        fi

        if [[ "$line" =~ ^# ]]; then
            local comment="${line#\#}"
            comment="$(echo -n "$comment" | xargs)"
            if [[ -n "$comment" ]]; then
                if [[ -n "$context" ]]; then context="$context - $comment"; else context="$comment"; fi
            fi
            continue
        fi

        url="${line%%#*}"; inline_label="${line#*#}"
        [[ "$inline_label" == "$line" ]] && inline_label=""
        url="$(echo -n "$url" | xargs)"; inline_label="$(echo -n "$inline_label" | xargs)"

        if [[ -n "$context" && -n "$inline_label" ]]; then
            label="$context ($inline_label)"
        elif [[ -n "$context" ]]; then
            label="$context"
        else
            label="$inline_label"
        fi
        context=""

        send_it=1
        if [[ -n "$ONLY_LIST" ]]; then
            send_it=0
            if [[ -n "$label" ]]; then
                for target in "${WANTED[@]}"; do
                    target="$(echo -n "$target" | xargs)"
                    [[ "${label,,}" == *"${target,,}"* ]] && send_it=1
                done
            fi
        fi
        [[ "$send_it" -eq 0 ]] && continue

        local nome_exibicao="${label:-${url:0:45}}"
        local p_idx=0
        for PAYLOAD in "${PAYLOADS[@]}"; do
            echo -n "Enviando para: ${nome_exibicao}... "
            local RESPONSE HTTP_STATUS BODY
            local curl_args=(-s -w $'\n%{http_code}' -X POST)

            # Envia o anexo apenas no primeiro pedaço da mensagem (se for mensagem longa)
            if [[ -n "$ATTACHMENT" && $p_idx -eq 0 ]]; then
                curl_args+=(-F "payload_json=$PAYLOAD" -F "file=@$ATTACHMENT")
            else
                curl_args+=(-H "Content-Type: application/json" -d "$PAYLOAD")
            fi

            RESPONSE=$(curl "${curl_args[@]}" "$url")
            HTTP_STATUS="${RESPONSE##*$'\n'}"
            BODY="${RESPONSE%$'\n'*}"

            # Rate limit
            if [[ "$HTTP_STATUS" -eq 429 ]]; then
                local RETRY_AFTER
                RETRY_AFTER=$(echo "$BODY" | jq -r '.retry_after // 1')
                echo "429 (rate limit), aguardando ${RETRY_AFTER}s..."
                sleep "$RETRY_AFTER"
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
            ((p_idx++))
        done
        sleep 0.3
    done < "$WEBHOOKS_FILE"

    echo "-----------------------------------"
    if [[ -n "$ONLY_LIST" && "$ok_any" -eq 0 ]]; then
        echo "Nenhum destino bateu com --to \"$ONLY_LIST\". Confira os nomes com: send_discord2 --listar"
    fi
    echo "Envio concluído!"
}
