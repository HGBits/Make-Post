ortografia-antiga() {
    local config="${XDG_CONFIG_HOME:-$HOME/.config}/ortografia-antiga"
    local personal="$config/pt_BR.dic"
    local dict="${ORTOGRAFIA_DIC:-}"
    local tmp="" mdir="" py="" lista=0 status=0
    local -a arquivos=()

    while (($#)); do
        case "$1" in
            -l|--lista) lista=1 ;;
            -h|--ajuda)
                cat <<'AJUDA'
Uso: ortografia-antiga [-l] [arquivo...]
  (sem opção)  verificação interativa do Hunspell (corrige o arquivo)
  -l, --lista  só relata, sem interação: detecta formas AO90 com equivalente
               brasileiro anterior conhecido; ignora front matter, código e URLs;
               código de saída 1 se houver problemas (serve em hook/CI)
  Sem arquivo, lê a entrada padrão.
  ORTOGRAFIA_DIC=pt_BR,en_US  sobrescreve os dicionários.
AJUDA
                return 0 ;;
            --) shift; arquivos+=("$@"); break ;;
            *) arquivos+=("$1") ;;
        esac
        shift
    done

    if ! command -v hunspell >/dev/null 2>&1; then
        printf 'Erro: Hunspell não está instalado.\n' >&2
        return 1
    fi

    # type -P ignora funções/aliases do shell (ex.: wrappers lazy do pyenv).
    local py3
    py3="$(type -P python3)" || {
        printf 'Erro: Python 3 não está instalado.\n' >&2
        return 1
    }

    mkdir -p "$config"

    # Jargão técnico (hardening, firewall, kernel...) é inglês: usa pt_BR + en_US
    # quando o dicionário inglês existe. Sobrescreva com ORTOGRAFIA_DIC.
    if [[ -z "$dict" ]]; then
        dict="pt_BR"
        if hunspell -D </dev/null 2>&1 | grep -qE '/en_US$'; then
            dict="pt_BR,en_US"
        fi
    fi

    [[ -f "$personal" ]] || : > "$personal"

    # O formato de -p é lista de palavras: remove a contagem herdada do .dic.
    sed -i '1{/^[0-9]\+$/d}' "$personal"

    # Chaves de front matter (YAML) do blog: não são texto em português.
    # Garante idempotentemente, inclusive em dicionários já existentes.
    local -a chaves=(
        title date excerpt tags authorship updated
        classification development revision layout draft slug
        ai-assisted
        # Nomes próprios e termos técnicos recorrentes no blog.
        NixOS Nix nixpkgs systemd nftables iptables WireGuard Tor
        GrapheneOS LineageOS Btrfs LUKS LVM Hyprland Wayland Xlibre
        Flatpak AppImage AUR GPG sbctl Snapper zram Codeberg Forgejo
        Proton ProtonMail Bash sudo doas AppArmor SELinux seccomp
        namespaces sandbox firewall
        # Nomes citados nos posts (autores, canais) e neologismos seus.
        cypherpunk cypherpunks libertarianismo Fhoer Turguniev
        Bitcoinheiros Slackjeff Rikerlinux Lunduke Safesrc Ancapsu
        Safatle Kogos Akita Bolsonaro bolsonarista bolsonaristas
        gadoalismo gadoalista gadoalistas
    )
    local chave
    for chave in "${chaves[@]}"; do
        grep -qxF -- "$chave" "$personal" || printf '%s\n' "$chave" >> "$personal"
    done

    # Sem arquivos informados, recebe o texto pela entrada padrão.
    if [[ ${#arquivos[@]} -eq 0 ]]; then
        tmp="$(mktemp)"
        cat > "$tmp"
        arquivos=("$tmp")
    fi

    trap '[[ -n "$tmp" ]] && rm -f "$tmp"; [[ -n "$mdir" ]] && rm -rf "$mdir"; trap - RETURN' RETURN

    # Script Python: modo "detectar" (grafias anteriores ao Acordo) e
    # modo "mascarar" (cópia só com prosa, mesmas linhas).
    read -r -d '' py <<'PY' || true
import re
import sys
import unicodedata
from pathlib import Path

# Perfil brasileiro anterior ao AO90 (base histórica: ortografia brasileira
# consolidada após a reforma de 1971). Formato: forma AO90:forma anterior.
# Fonte única: alimenta a detecção e o dicionário pessoal do Hunspell.
# Não incluir formas já abolidas no Brasil em 1971 (pára, pêlo etc.) nem
# variantes luso-brasileiras facultativas sem uma regra brasileira inequívoca.
PARES = """
ideia:idéia ideias:idéias assembleia:assembléia assembleias:assembléias
plateia:platéia plateias:platéias geleia:geléia geleias:geléias
epopeia:epopéia epopeias:epopéias odisseia:odisséia odisseias:odisséias
estreia:estréia estreias:estréias estreiam:estréiam europeia:européia europeias:européias
colmeia:colméia colmeias:colméias diarreia:diarréia diarreias:diarréias
Coreia:Coréia
heroico:heróico heroica:heróica heroicos:heróicos heroicas:heróicas
joia:jóia joias:jóias boia:bóia boias:bóias jiboia:jibóia jiboias:jibóias
paranoia:paranóia paranoias:paranóias paranoico:paranóico
paranoica:paranóica paranoicos:paranóicos paranoicas:paranóicas
asteroide:asteróide asteroides:asteróides alcaloide:alcalóide
alcaloides:alcalóides androide:andróide androides:andróides
celuloide:celulóide apoio:apóio apoia:apóia apoiam:apóiam
voo:vôo voos:vôos enjoo:enjôo enjoos:enjôos zoo:zôo zoos:zôos
abençoo:abençôo perdoo:perdôo
creem:crêem deem:dêem leem:lêem veem:vêem preveem:prevêem
descreem:descrêem releem:relêem reveem:revêem proveem:provêem
feiura:feiúra feiuras:feiúras baiuca:baiúca baiucas:baiúcas
linguiça:lingüiça linguiças:lingüiças linguista:lingüista
linguistas:lingüistas linguística:lingüística linguístico:lingüístico
linguísticas:lingüísticas linguísticos:lingüísticos
frequente:freqüente frequentes:freqüentes frequência:freqüência
frequências:freqüências frequentar:freqüentar frequento:freqüento
sequência:seqüência sequências:seqüências sequestro:seqüestro
sequestros:seqüestros sequestrar:seqüestrar sequestrou:seqüestrou
consequência:conseqüência consequências:conseqüências
consequente:conseqüente consequentes:conseqüentes
tranquilo:tranqüilo tranquila:tranqüila tranquilos:tranqüilos
tranquilas:tranqüilas tranquilidade:tranqüilidade
cinquenta:cinqüenta equidade:eqüidade equino:eqüino equinos:eqüinos
delinquente:delinqüente delinquentes:delinqüentes unguento:ungüento
aguentar:agüentar aguento:agüento aguentou:agüentou
pinguim:pingüim pinguins:pingüins sagui:sagüi saguis:sagüis
bilíngue:bilíngüe bilíngues:bilíngües

antirreligioso:anti-religioso antirreligiosa:anti-religiosa
antirreligiosos:anti-religiosos antirreligiosas:anti-religiosas
antissocial:anti-social antissociais:anti-sociais
antissemitismo:anti-semitismo antissemita:anti-semita antissemitas:anti-semitas
contrarregra:contra-regra contrarregras:contra-regras
contrassenha:contra-senha contrassenhas:contra-senhas
infrassom:infra-som infrassons:infra-sons minissaia:mini-saia minissaias:mini-saias
coeducação:co-educação autoestrada:auto-estrada autoestradas:auto-estradas
autoaprendizagem:auto-aprendizagem autoaprendizagens:auto-aprendizagens
agroindustrial:agro-industrial agroindustriais:agro-industriais
aeroespacial:aero-espacial aeroespaciais:aero-espaciais
extraescolar:extra-escolar extraescolares:extra-escolares
"""
formas = dict(p.split(":") for p in PARES.split())
formas = {k.lower(): v for k, v in formas.items()}

padrao = re.compile(
    r"(?<!\w)(" + "|".join(map(re.escape, formas)) + r")(?!\w)",
    re.IGNORECASE
)

RE_CODIGO = re.compile(r"`[^`]*`")
RE_LIXO = re.compile(r"https?://\S+|\]\([^)\s]*|\[\[TOC\]\]|<[^>]+>")
RE_CHAVE = re.compile(r"^[A-Za-z_][\w-]*:")


def branquear(m):
    return " " * len(m.group(0))


def mascarar_linhas(linhas):
    """Esvazia o que não é prosa, preservando o número das linhas:
    chaves de front matter, blocos e trechos de código, URLs, alvos de
    links/imagens e tags HTML."""
    saida = []
    cerca = False
    fm = bool(linhas) and linhas[0].strip() == "---"
    for i, linha in enumerate(linhas):
        if fm:
            if i > 0 and linha.strip() == "---":
                fm = False
            elif i > 0:
                linha = RE_CHAVE.sub(branquear, linha)
            saida.append(linha)
            continue
        if linha.lstrip().startswith(("```", "~~~")):
            cerca = not cerca
            saida.append("")
            continue
        if cerca:
            saida.append("")
            continue
        linha = RE_CODIGO.sub(branquear, linha)
        linha = RE_LIXO.sub(branquear, linha)
        saida.append(linha)
    return saida


def preservar_caixa(original, substituta):
    if original.isupper():
        return substituta.upper()
    if original[:1].isupper():
        return substituta.capitalize()
    return substituta


def ler(nome):
    try:
        return Path(nome).read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as erro:
        print(f"Não foi possível ler {nome}: {erro}", file=sys.stderr)
        return None


modo = sys.argv[1]

if modo == "dicionario":
    for antiga in dict.fromkeys(dict(p.split(":") for p in PARES.split()).values()):
        print(antiga)
    sys.exit(0)

if modo == "mascarar":
    linhas = ler(sys.argv[2])
    if linhas is None:
        sys.exit(2)
    Path(sys.argv[3]).write_text(
        "\n".join(mascarar_linhas(linhas)) + "\n", encoding="utf-8"
    )
    sys.exit(0)

achou = False
for nome in sys.argv[2:]:
    linhas = ler(nome)
    if linhas is None:
        continue
    for numero, linha in enumerate(mascarar_linhas(linhas), 1):
        # Letras fora do Latin-1 e acentos combinantes (ex.: "ẽ" em "vocẽ").
        for tok in re.finditer(r"[\w\u0300-\u036f]+", linha):
            for c in tok.group(0):
                if (c.isalpha() and ord(c) > 0xFF) or unicodedata.category(c) == "Mn":
                    print(
                        f"{nome}:{numero}: caractere suspeito {c!r} "
                        f"(U+{ord(c):04X}) em '{tok.group(0)}'"
                    )
                    achou = True
                    break
        for ocorrencia in padrao.finditer(linha):
            original = ocorrencia.group(0)
            antiga = preservar_caixa(original, formas[original.lower()])
            print(
                f"{nome}:{numero}: {original} -> {antiga} "
                f"(grafia anterior ao Acordo)"
            )
            achou = True
sys.exit(1 if achou else 0)
PY

    # Aceita no Hunspell todas as formas históricas da tabela acima (idempotente).
    "$py3" -c "$py" dicionario | grep -vxFf "$personal" >> "$personal"

    # Detecta formas do AO90 que possuem uma forma brasileira anterior conhecida.
    "$py3" -c "$py" detectar "${arquivos[@]}" || status=1

    printf '\n--- Verificação ortográfica ---\n'
    if ((lista)); then
        local f m linha i=0
        mdir="$(mktemp -d)"
        for f in "${arquivos[@]}"; do
            m="$mdir/$((i++))-$(basename -- "$f")"
            "$py3" -c "$py" mascarar "$f" "$m" || continue
            while IFS= read -r linha; do
                status=1
                linha="${linha/#"$m"/$f}"
                # "arq:5: Locate: erro | Try: sugestão" -> "arq:5: erro -> sugestão"
                if [[ $linha =~ ^(.*:[0-9]+:)\ Locate:\ (.*)\ \|\ Try:\ ?(.*)$ ]]; then
                    printf '%s %s -> %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]:-?}"
                elif [[ $linha =~ ^(.*:[0-9]+:)\ Locate:\ (.*)$ ]]; then
                    printf '%s %s -> ?\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
                else
                    printf '%s\n' "$linha"
                fi
            done < <(hunspell -i utf-8 -u3 -d "$dict" -p "$personal" "$m" 2> >(grep -v "iconv" >&2))
        done
        return "$status"
    fi

    hunspell -d "$dict" -p "$personal" "${arquivos[@]}"
}
