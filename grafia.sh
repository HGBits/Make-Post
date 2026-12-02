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
  -l, --lista  só relata, sem interação: ignora front matter, código e URLs;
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

    if ! command -v python3 >/dev/null 2>&1; then
        printf 'Erro: Python 3 não está instalado.\n' >&2
        return 1
    fi

    mkdir -p "$config"

    # Jargão técnico (hardening, firewall, kernel...) é inglês: usa pt_BR + en_US
    # quando o dicionário inglês existe. Sobrescreva com ORTOGRAFIA_DIC.
    if [[ -z "$dict" ]]; then
        dict="pt_BR"
        if hunspell -D </dev/null 2>&1 | grep -qE '/en_US$'; then
            dict="pt_BR,en_US"
        fi
    fi

    # Cria o dicionário pessoal na primeira execução.
    if [[ ! -f "$personal" ]]; then
        cat > "$personal" <<'EOF'
idéia
idéias
assembléia
assembléias
heróico
heróica
heróicos
heróicas
vôo
vôos
enjôo
enjôos
platéia
platéias
geléia
geléias
jóia
jóias
bóia
bóias
jibóia
jibóias
paranóia
paranóias
EOF
    fi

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
from pathlib import Path

formas = {
    "ideia": "idéia",
    "ideias": "idéias",
    "assembleia": "assembléia",
    "assembleias": "assembléias",
    "heroico": "heróico",
    "heroica": "heróica",
    "heroicos": "heróicos",
    "heroicas": "heróicas",
    "voo": "vôo",
    "voos": "vôos",
    "enjoo": "enjôo",
    "enjoos": "enjôos",
    "plateia": "platéia",
    "plateias": "platéias",
    "geleia": "geléia",
    "geleias": "geléias",
    "joia": "jóia",
    "joias": "jóias",
    "boia": "bóia",
    "boias": "bóias",
    "jiboia": "jibóia",
    "jiboias": "jibóias",
    "paranoia": "paranóia",
    "paranoias": "paranóias",
    "epopeia": "epopéia",
    "epopeias": "epopéias",
    "creem": "crêem",
    "deem": "dêem",
    "leem": "lêem",
    "veem": "vêem",
    "preveem": "prevêem",
    "descreem": "descrêem",
    "releem": "relêem",
}

padrao = re.compile(
    r"(?<!\w)(" + "|".join(map(re.escape, formas)) + r")(?!\w)",
    re.IGNORECASE
)

RE_CODIGO = re.compile(r"`[^`]*`")
RE_LIXO = re.compile(r"https?://\S+|\]\([^)]*\)|<[^>]+>")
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

    # Detecta grafias modernas que possuem uma forma antiga conhecida.
    python3 -c "$py" detectar "${arquivos[@]}" || status=1

    printf '\n--- Verificação ortográfica ---\n'
    if ((lista)); then
        local f m linha i=0
        mdir="$(mktemp -d)"
        for f in "${arquivos[@]}"; do
            m="$mdir/$((i++))-$(basename -- "$f")"
            python3 -c "$py" mascarar "$f" "$m" || continue
            while IFS= read -r linha; do
                status=1
                printf '%s\n' "${linha/#"$m"/$f}"
            done < <(hunspell -i utf-8 -u3 -d "$dict" -p "$personal" "$m")
        done
        return "$status"
    fi

    hunspell -d "$dict" -p "$personal" "${arquivos[@]}"
}
