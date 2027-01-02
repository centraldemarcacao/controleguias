/**
 * Controle de Guias — sincronização imediata com a planilha vinculada ao Google Forms.
 * Projeto Apps Script vinculado à PLANILHA do dono (Extensões > Apps Script dentro da planilha). Não precisa de Google Form.
 * Implantar: Implantar > Nova implantação > Tipo "App da Web" > Executar como "Eu" > Quem pode acessar "Qualquer pessoa".
 * (A URL fica secreta e toda chamada exige assinatura HMAC-SHA256 + data/hora + nonce.)
 *
 * Propriedades do script: SHEETS_HMAC_SECRET (mesmo valor do segredo da Edge Function guia-sync).
 * As abas "Consultas" e "Quimioterapia" são criadas sozinhas (a antiga "Guias" é renomeada para "Consultas"): cada guia enviada vira uma linha na aba do seu tipo (chave = coluna "Vínculo");
 * a exclusão da guia no sistema remove a linha. Uma remessa inteira chega numa única chamada (criar_lote).
 */
var ABA_CONSULTA = 'Consultas', ABA_QUIMIO = 'Quimioterapia', ABA_ANTIGA = 'Guias';   // a aba antiga "Guias" vira "Consultas" sozinha
var COLUNAS = ['Vínculo', 'Data/hora', 'Paciente', 'Convênio', 'Destinatário', 'Enviado por', 'Guia', 'Remessa'];
var VERSAO = 'v15';
var JANELA_S = 300;

// Abrir o endereço /exec no navegador mostra esta linha: serve para conferir qual versão do código está no ar.
function doGet() { return ContentService.createTextOutput('Controle de Guias - planilha v15 (abas Consultas e Quimioterapia)'); }

function doPost(e) {
  try {
    var segredo = PropertiesService.getScriptProperties().getProperty('SHEETS_HMAC_SECRET');
    if (!segredo) return saida({ ok: false, erro: 'Segredo não configurado no Apps Script.' });
    var m = JSON.parse(e.postData.contents);
    if (!/^\d{10}$/.test(String(m.ts)) || !/^[A-Za-z0-9-]{8,64}$/.test(String(m.nonce)) || (m.op !== 'criar' && m.op !== 'criar_lote' && m.op !== 'excluir') || typeof m.payload !== 'string') {
      return saida({ ok: false, erro: 'Requisição malformada [v14] ts=' + /^\d{10}$/.test(String(m.ts)) + ' nonce=' + /^[A-Za-z0-9-]{8,64}$/.test(String(m.nonce)) + ' op=' + String(m.op).slice(0, 20) + ' payload=' + typeof m.payload + '.' });
    }
    if (Math.abs(Math.floor(Date.now() / 1000) - Number(m.ts)) > JANELA_S) return saida({ ok: false, erro: 'Data/hora fora da janela.' });
    var esperado = hex(Utilities.computeHmacSha256Signature(m.ts + '.' + m.nonce + '.' + m.op + '.' + m.payload, segredo));
    if (!iguais(esperado, String(m.sig || '').toLowerCase())) return saida({ ok: false, erro: 'Assinatura inválida.' });
    var cache = CacheService.getScriptCache();
    if (cache.get('n_' + m.nonce)) return saida({ ok: false, erro: 'Requisição repetida.' });
    cache.put('n_' + m.nonce, '1', 600);

    var dados = JSON.parse(m.payload);
    var lock = LockService.getScriptLock();
    lock.waitLock(20000);
    try {
      return saida(m.op === 'criar' ? criar(dados) : m.op === 'criar_lote' ? criarLote(dados) : excluir(dados));
    } finally { lock.releaseLock(); }
  } catch (err) {
    return saida({ ok: false, erro: 'Erro no Apps Script: ' + String(err).slice(0, 150) });
  }
}

function abaNome(tipo) { return tipo === 'Quimioterapia' ? ABA_QUIMIO : ABA_CONSULTA; }

function aba(nome) {
  var ss = SpreadsheetApp.getActive();
  var sh = ss.getSheetByName(nome);
  if (!sh && nome === ABA_CONSULTA) { var antiga = ss.getSheetByName(ABA_ANTIGA); if (antiga) { antiga.setName(ABA_CONSULTA); sh = antiga; } }
  if (!sh) sh = ss.insertSheet(nome);
  var cab = sh.getRange(1, 1, 1, COLUNAS.length);
  if (String(cab.getValues()[0]) !== String(COLUNAS)) {   // aba nova (ou cabeçalho antigo): grava o cabeçalho
    cab.setValues([COLUNAS]).setFontWeight('bold').setBackground('#0d3b66').setFontColor('#ffffff');
    sh.setFrozenRows(1);
  }
  return sh;
}

function achar(sh, syncId) {
  var n = sh.getLastRow();
  if (n < 2) return -1;
  var v = sh.getRange(2, 1, n - 1, 1).getValues();
  for (var i = 0; i < v.length; i++) if (String(v[i][0]) === syncId) return i + 2;
  return -1;
}

// Primeira linha livre (coluna A vazia): se alguém só limpar o conteúdo de uma linha em vez de excluí-la, a próxima guia ocupa o buraco.
function primeiraLivre(sh) {
  var n = sh.getLastRow(); if (n < 2) return 2;
  var v = sh.getRange(2, 1, n - 1, 1).getValues();
  for (var i = 0; i < v.length; i++) if (String(v[i][0]) === '') return i + 2;
  return n + 1;
}

function linhaDe(d) { return [d.sync_id, d.criada_em, d.paciente, d.convenio, d.destinatario || '', d.enviado_por || '', d.numero, d.remessa || '']; }

// Grava (ou atualiza) uma linha na aba do tipo da guia; se ela estiver na outra aba, move.
function gravar(d) {
  var alvo = aba(abaNome(d.tipo)), outra = aba(alvo.getName() === ABA_QUIMIO ? ABA_CONSULTA : ABA_QUIMIO);
  var antiga = achar(outra, d.sync_id); if (antiga > 0) outra.deleteRow(antiga);
  var linha = achar(alvo, d.sync_id), v = linhaDe(d);
  if (linha < 0) return v; else alvo.getRange(linha, 1, 1, COLUNAS.length).setValues([v]);   // idempotente
  return null;
}

function criar(d) {
  if (!d || !/^[0-9a-f-]{36}$/.test(String(d.sync_id))) return { ok: false, erro: 'Vínculo inválido.' };
  var nova = gravar(d);
  if (nova) { var sh1 = aba(abaNome(d.tipo)); sh1.getRange(primeiraLivre(sh1), 1, 1, COLUNAS.length).setValues([nova]); }
  return { ok: true };
}

// Remessa: todas as linhas de uma vez; as que já existem são atualizadas, as novas entram no fim da aba do seu tipo.
function criarLote(d) {
  if (!d || !d.linhas || !d.linhas.length || d.linhas.length > 100) return { ok: false, erro: 'Lote inválido.' };
  var novas = {};
  novas[ABA_CONSULTA] = []; novas[ABA_QUIMIO] = [];
  for (var i = 0; i < d.linhas.length; i++) {
    var x = d.linhas[i];
    if (!/^[0-9a-f-]{36}$/.test(String(x.sync_id))) return { ok: false, erro: 'Vínculo inválido no lote.' };
    var nova = gravar(x);
    if (nova) novas[abaNome(x.tipo)].push(nova);
  }
  [ABA_CONSULTA, ABA_QUIMIO].forEach(function (nome) {
    var l = novas[nome]; if (!l.length) return;
    var sh = aba(nome);
    l.forEach(function (linha) { sh.getRange(primeiraLivre(sh), 1, 1, COLUNAS.length).setValues([linha]); });
  });
  return { ok: true, linhas: d.linhas.length };
}

function excluir(d) {
  if (!d || !/^[0-9a-f-]{36}$/.test(String(d.sync_id))) return { ok: false, erro: 'Vínculo inválido.' };
  [ABA_CONSULTA, ABA_QUIMIO, ABA_ANTIGA].forEach(function (nome) {
    var sh = nome === ABA_ANTIGA ? SpreadsheetApp.getActive().getSheetByName(nome) : aba(nome);   // "Guias" antiga: só se ainda existir
    var linha = sh ? achar(sh, d.sync_id) : -1; if (linha > 0) sh.deleteRow(linha);
  });   // já removida = sucesso
  return { ok: true };
}

function saida(o) { return ContentService.createTextOutput(JSON.stringify(o)).setMimeType(ContentService.MimeType.JSON); }
function hex(bytes) { return bytes.map(function (b) { return ('0' + (b & 0xFF).toString(16)).slice(-2); }).join(''); }
function iguais(a, b) { if (a.length !== b.length) return false; var d = 0; for (var i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i); return d === 0; }

/* ---------- Cópia de segurança semanal da planilha (no seu Google Drive) ----------
 * Rode UMA vez a função instalarBackupSemanal (botão Executar) e autorize. Toda segunda-feira, de madrugada,
 * uma cópia da planilha é salva na pasta "Controle de Guias - Backups" do seu Drive; as 12 mais recentes ficam guardadas.
 * É uma segunda cópia FORA do GitHub e do Supabase (não inclui guias já excluídas, pois a exclusão apaga a linha). */
var PASTA_BACKUP = 'Controle de Guias - Backups', COPIAS_GUARDADAS = 12;

function backupSemanal() {
  var ss = SpreadsheetApp.getActiveSpreadsheet();
  var pastas = DriveApp.getFoldersByName(PASTA_BACKUP);
  var pasta = pastas.hasNext() ? pastas.next() : DriveApp.createFolder(PASTA_BACKUP);
  var carimbo = Utilities.formatDate(new Date(), Session.getScriptTimeZone(), 'yyyy-MM-dd');
  DriveApp.getFileById(ss.getId()).makeCopy('Backup ' + ss.getName() + ' ' + carimbo, pasta);
  var arquivos = [], it = pasta.getFiles();
  while (it.hasNext()) { var f = it.next(); arquivos.push({ f: f, t: f.getDateCreated().getTime() }); }
  arquivos.sort(function (a, b) { return b.t - a.t; });
  for (var i = COPIAS_GUARDADAS; i < arquivos.length; i++) arquivos[i].f.setTrashed(true);
}

function instalarBackupSemanal() {
  ScriptApp.getProjectTriggers().forEach(function (t) { if (t.getHandlerFunction() === 'backupSemanal') ScriptApp.deleteTrigger(t); });
  ScriptApp.newTrigger('backupSemanal').timeBased().onWeekDay(ScriptApp.WeekDay.MONDAY).atHour(3).create();
  backupSemanal();   // já faz a primeira cópia agora
}
