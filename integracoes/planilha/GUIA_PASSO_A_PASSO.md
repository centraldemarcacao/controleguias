# Guia passo a passo — Controle de Guias (v11)

Tudo roda nos planos **gratuitos**: Supabase Free, GitHub Pages/Actions, Google Sheets + Apps Script e Brevo (300 e-mails/dia).
Segredos (senhas, chaves) **nunca** vão para o chat nem para o repositório: você os digita direto nos painéis indicados.

## O que o sistema faz
1. **Destinatários:** cadastre quem recebe as guias (nome + e-mail).
2. **Enviar guias:** escolha o destinatário, digite os pacientes um por um (cada um com o seu convênio) e clique **Enviar**.
   Ao enviar: o **e-mail** sai na hora para o destinatário (nomes + convênios), a **planilha** é preenchida e, se você marcar "Imprimir as etiquetas ao enviar" (ou clicar em "Imprimir etiquetas" depois), elas abrem numa única folha, mostrando só **"Para: destinatário"**. Cada paciente é **Consulta** ou **Quimioterapia** e vai para a aba correspondente.
3. **Guias enviadas:** buscar por nome, convênio ou destinatário; exportar; excluir (apaga o nome, definitivo).
4. **Convênios, Sincronização e Acessos** (Acessos só para o proprietário).

## Passo a passo (feito uma única vez)

### 1. Planilha Google + Apps Script (planilha automática)
1. Gere um segredo longo e aleatório (40+ caracteres; use o gerador do seu gerenciador de senhas). Guarde-o; ele será usado duas vezes (passos 1.3 e 4).
2. Abra a planilha **"Controle de Guias"** → menu **Extensões → Apps Script**. Apague o conteúdo de `Code.gs` e cole **somente** o arquivo `integracoes/planilha/Planilha.gs`. Salve.
3. Engrenagem **Configurações do projeto → Propriedades do script → Adicionar**: nome `SHEETS_HMAC_SECRET`, valor = o segredo do passo 1.
4. **Implantar → Nova implantação → tipo "App da Web"** → *Executar como:* **Eu** → *Quem pode acessar:* **Qualquer pessoa** → Implantar. Autorize quando o Google pedir. Copie a URL que termina em `/exec`.
   (A segurança vem da assinatura HMAC + horário + código único: sem a assinatura nada é gravado.) As abas **Consultas** e **Quimioterapia** são criadas sozinhas no primeiro envio de cada tipo (uma aba antiga "Guias" vira "Consultas"). Para conferir a versão no ar, abra a URL `/exec` numa janela anônima: deve mostrar "Controle de Guias - planilha v14". Ao trocar o código, use sempre **Implantar → Gerenciar implantações → lápis → Nova versão** (a URL não muda).

### 2. E-mail (Brevo)
1. Crie a conta gratuita em brevo.com e valide seu e-mail.
2. **Remetentes e IP → Remetentes → Adicionar** o e-mail que enviará as mensagens (pode ser Gmail/Outlook) e confirme o código recebido.
3. **Configurações → Chaves de API → Gerar uma chave v3**. Copie (`xkeysib-...`).

### 3. Segredos no Supabase
Painel do projeto → **Edge Functions → Secrets → Add new secret**. Cadastre:

| Nome | Valor |
|---|---|
| `APPS_SCRIPT_URL` | a URL `/exec` do passo 1.4 |
| `SHEETS_HMAC_SECRET` | o **mesmo** segredo do passo 1 |
| `BREVO_API_KEY` | a chave do passo 2.3 |
| `MAIL_FROM_EMAIL` | o remetente validado no passo 2.2 |
| `MAIL_FROM_NAME` | `Controle de Guias` |

(Não precisa mais de `FORMS_HMAC_SECRET`; o Google Forms foi removido.)

### 4. Primeiro acesso
1. Abra **https://centraldemarcacao.github.io/controleguias/** e entre com seu e-mail e senha.
2. **Conta → Trocar PIN** e troque o PIN provisório (1234 é fraco e foi exposto em conversa).
3. Se for imprimir etiquetas, permita **pop-ups** para o site no navegador. Se bloquear, use *Reimprimir etiquetas* em *Últimas remessas*.
4. **Destinatários → Novo destinatário** (ex.: Thalita + o e-mail dela).
5. **Convênios:** confira a lista (SUS e Particular já existem); crie os demais.
6. **Enviar guias:** destinatário → pacientes (Jurema Brito, Carolina Silvestre, Tadeu Silva…, cada um com o convênio) → **Enviar**.
   Confira: e-mail chegou, planilha ganhou as linhas, etiquetas abriram numa folha, **Sincronização** mostra "enviado".
7. Guias de teste antigas (as 3 de 22/12 e `S-S2SK66XT`): em **Guias enviadas** use **Excluir** (PIN + digitar EXCLUIR) — ou deixe; não atrapalham.
   Envios antigos com erro: **Sincronização → Reprocessar os com erro** (depois de configurar os passos 1–3).

### 5. Acessos de outras pessoas (opcional)
Aba **Acessos** (só você): "Liberar novo acesso" envia o convite por e-mail e grava perfil e PIN. Só os perfis *Controle de Guias*, *Gestor* e *Administrador* têm telas; a Recepção e a Quimioterapia deixaram de usar o sistema.

### 6. Proteção dos dados (backups)
- **GitHub → Settings → Secrets → Actions:** cadastre `SUPABASE_DB_URL` (string de conexão do banco, *Session pooler*) e `BACKUP_PASSPHRASE` (frase longa, 16+ caracteres; **guarde em dois lugares**, sem ela o backup não abre). Depois rode *Actions → Backup diário do banco → Run workflow*.
- O sistema mostra uma **faixa vermelha** no topo (para o Controle de Guias e o Administrador) se o último backup tiver mais de 48 horas; o teste de restauração roda todo dia 3 (*Teste mensal de restauração do backup*) e também pode ser rodado à mão.
- **Sincronização → Proteção dos dados → Conferir integridade** recalcula as cadeias de hash e confirma que nenhuma guia nem a auditoria foi alterada.
- **Cópia semanal da planilha no seu Drive:** cole o `Planilha.gs` atualizado, escolha a função `instalarBackupSemanal` e clique em *Executar* (autorize). Nova implantação só é necessária se quiser a versão v15 no endereço /exec.

### 7. Opcional
- Workflow **Atualizar banco** do GitHub: cadastre o segredo `SUPABASE_DB_URL` (Settings → Secrets → Actions) com a connection string do Supabase. Só você digita; não envie no chat.
- Em Supabase → Edge Functions, a função antiga **`forms-lote`** pode ser excluída (já foi desativada).
- Sem nomes no e-mail: `update public.parametros set valor='false' where chave='email_com_nomes';`

## Se algo falhar
- Qualquer erro de planilha/e-mail aparece em **Sincronização** com a mensagem e o botão **Reprocessar** (os envios são idempotentes; nada é perdido).
- "não configurada": falta algum segredo do passo 3. "não assinado/expirado": o segredo do Apps Script difere do Supabase, ou a implantação não é "Qualquer pessoa".
- Pausar a integração: `update public.parametros set valor='false' where chave='sync_ativo';`
- A exclusão de guia **não é reversível** (o nome é apagado de propósito).

## Verificações automáticas (desenvolvimento)
`bash supabase/tests/run_local.sh` · `node --experimental-strip-types supabase/functions/guia-sync/teste.mjs` · `python3 tests/e2e/run_e2e.py`
