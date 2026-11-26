# Make-Post

`send_msg` posta um arquivo Markdown em webhooks do Discord, Fluxer e Stoat, com um único comando para todas as plataformas. Também encaminha posts do blog (hgbits.github.io) direto, sem reescrever.

## 📥 Instalação

Você pode utilizar o `send_msg` como uma função carregada no seu shell (~/.bashrc ou ~/.zshrc) ou salvar como um script executável no seu sistema.

Dependências: `bash`, `jq`, `curl` e `awk` (o `awk` só é usado no modo blog).

Opção 1: Adicionar ao ~/.bashrc ou ~/.zshrc
- Copie o código da função para o final do seu arquivo ~/.bashrc ou ~/.zshrc.
- Atualize o seu terminal: source ~/.bashrc

Opção 2: Salvar como script executável no PATH
- Salve o código em um arquivo chamado sender_web dentro de /usr/local/bin/ (ou outro diretório presente no seu $PATH).
- Adicione uma chamada para a função no final do arquivo (`send_msg "$@"`) ou adapte-o para execução direta.
- Dê permissão de execução: chmod +x /usr/local/bin/sender_web

## ⚙️ Configuração

Os webhooks ficam em `~/.webhooks.txt` (ou no arquivo apontado por `MSG_WEBHOOKS_FILE`). O arquivo guarda credenciais: use `chmod 600`.

```
# servidor1
# canal-geral
discord|https://discord.com/api/webhooks/...
# canal-anuncios
fluxer|https://fluxer.app/api/webhooks/...
# canal-random
stoat|https://stoat.chat/api/webhooks/...

# servidor2
discord|https://discord.com/api/webhooks/...#rotulo extra
```

- Uma linha `# nome` antes de um bloco define o servidor; cada `# nome` seguinte, antes de uma URL, define o canal daquela URL.
- Uma linha em branco encerra o bloco do servidor.
- Cada URL leva o prefixo `plataforma|` (`discord`, `fluxer` ou `stoat`). O prefixo só é opcional para URLs do discord.com/discordapp.com.

Variáveis de ambiente: `MSG_WEBHOOKS_FILE`, `MSG_WEBHOOKS_LOG` (padrão `~/.webhooks.log`) e `MSG_SITE_URL` (padrão `https://hgbits.github.io`, usado no modo blog).

## 🚀 Uso

```
send_msg <Tipo> <Arquivo.md> [Título] [Opções]
send_msg --listar
```

Tipos:
- `Simples`: texto puro, sem caixa de destaque.
- `Elegante`: embed colorido com timestamp (Discord/Fluxer).
- `Alerta`: como Elegante, com menção `@everyone` (pede confirmação se `--to` não for usado).
- `Dinamico`: como Elegante, com `[Título]` (obrigatório, ou `title:` no front matter).

Opções:
- `--to <nome>`: envia só para os destinos que casarem (servidor, canal ou plataforma; aceita vários separados por vírgula).
- `-f, --file <arquivo>`: anexa um arquivo (Discord/Fluxer; o Stoat ignora anexos).
- `--mention <texto>`: texto da menção no tipo Alerta.
- `--color <cor>`: cor do embed em hex (`#3498db`) ou decimal.
- `--listar`: lista os destinos cadastrados.
- `--raw`, `--blog`, `--url`, `--forcar-18`: ver modo blog abaixo.
- `-h, --help [seção]`: ajuda; seções: `tipos opcoes blog webhooks ambiente exemplos tudo`.

Exemplos:

```
send_msg Elegante ./notas.md --to "Devs"
send_msg Dinamico ./release.md "Release v2.0" --to stoat
send_msg Alerta ./build_log.txt -f ./build.zip --to "discord,fluxer"
```

## 📝 Modo blog

Posts do blog entram em modo blog automaticamente: o arquivo tem front matter (`---` ... `---`), está numa pasta chamada `posts` ou você passou `--blog`. `--raw` desliga e envia o arquivo como está. Arquivos sem front matter fora de `posts/` se comportam como sempre.

```
send_msg Elegante ~/hgbits.github.io/content/posts/Meu-Post.md --to "Devs"
```

Do front matter são usados `title` (título do embed), `date`, `updated`, `tags`, `authorship`, `classification`, `development`, `excerpt` e `breaks`. O link do post (`MSG_SITE_URL/posts/<arquivo>.html`) vira a url do embed; só é deduzido quando o arquivo está em `posts/`, senão use `--url <link>`.

O Markdown é convertido como o `build.py` do blog entende:
- linhas seguidas viram um parágrafo; quebra de linha só com `breaks: true`, tag Poesia, dois espaços ou `\` no fim da linha;
- `[[TOC]]` é removido; `# ` vira `##`; um `# Título` inicial igual ao título é descartado;
- `![Capa do Post](...)` vira a capa do embed (Discord/Fluxer; o Stoat não recebe capa); as demais imagens viram links;
- links para outro post `.md` viram a URL da página, se o arquivo existir ao lado; links que não dá pra resolver viram só o texto;
- tabelas viram bloco de código alinhado.

Posts com `classification: 18+` saem só com título, resumo e link: o blog esconde o corpo atrás de uma confirmação de idade, que um webhook não tem como reproduzir. `--forcar-18` envia o texto completo, depois de uma confirmação.

## ⚠️ Premissas não testadas

- Fluxer é tratado como compatível com o embed e o anexo multipart do Discord, sem teste contra um servidor real.
- Stoat usa `colour`, não tem timestamp em embed de webhook e não recebe anexos nem capa por este script.
- Limites de tamanho (2000/4096) assumidos iguais aos do Discord nas três plataformas.
- O conversor do modo blog foi testado só com mawk; o código é awk POSIX.
