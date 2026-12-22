/**
 * Controle de Guias — sincronização imediata com a planilha vinculada ao Google Forms.
 * Projeto Apps Script vinculado à PLANILHA DE RESPOSTAS do Form (propriedade do dono).
 * Implantar: Implantar > Nova implantação > Tipo "App da Web" > Executar como "Eu" > Quem pode acessar "Qualquer pessoa".
 * (A URL fica secreta e toda chamada exige assinatura HMAC-SHA256 + data/hora + nonce.)
 *
 * Propriedades do script: SHEETS_HMAC_SECRET (mesmo valor do segredo da Edge Function guia-sync).
 * Observação: o Google Forms não permite inserir/excluir respostas por programa. O vínculo é a aba "Guias"
 * da planilha do Form: cada guia criada vira uma linha (chave = coluna "Vínculo"); a exclusão remove a linha.
 */
var ABA_GUIAS = 'Guias';
var COLUNAS = ['Vínculo', 'Guia', 'Paciente', 'Convênio', 'Localização', 'Tipo', 'Status', 'Criada em'];
var JANELA_S = 300;

function doPost(e) {
  try {
    var segredo = PropertiesService.getScriptProperties().getProperty('SHEETS_HMAC_SECRET');
    if (!segredo) return saida({ ok: false, erro: 'Segredo não configurado no Apps Script.' });
    var m = JSON.parse(e.postData.contents);
    if (!/^\d{10}$/.test(String(m.ts)) || !/^[A-Za-z0-9-]{8,64}$/.test(String(m.nonce)) || (m.op !== 'criar' && m.op !== 'excluir') || typeof m.payload !== 'string') {
      return saida({ ok: false, erro: 'Requisição malformada.' });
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
      return saida(m.op === 'criar' ? criar(dados) : excluir(dados));
    } finally { lock.releaseLock(); }
  } catch (err) {
    return saida({ ok: false, erro: 'Erro no Apps Script: ' + String(err).slice(0, 150) });
  }
}

function aba() {
  var ss = SpreadsheetApp.getActive();
  var sh = ss.getSheetByName(ABA_GUIAS);
  if (!sh) {
    sh = ss.insertSheet(ABA_GUIAS);
    sh.getRange(1, 1, 1, COLUNAS.length).setValues([COLUNAS]).setFontWeight('bold').setBackground('#0d3b66').setFontColor('#ffffff');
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

function criar(d) {
  if (!d || !/^[0-9a-f-]{36}$/.test(String(d.sync_id))) return { ok: false, erro: 'Vínculo inválido.' };
  var sh = aba(), linha = achar(sh, d.sync_id);
  var vals = [[d.sync_id, d.numero, d.paciente, d.convenio, d.local, d.tipo, d.status, d.criada_em]];
  if (linha < 0) sh.appendRow(vals[0]); else sh.getRange(linha, 1, 1, COLUNAS.length).setValues(vals);   // idempotente
  return { ok: true };
}

function excluir(d) {
  if (!d || !/^[0-9a-f-]{36}$/.test(String(d.sync_id))) return { ok: false, erro: 'Vínculo inválido.' };
  var sh = aba(), linha = achar(sh, d.sync_id);
  if (linha > 0) sh.deleteRow(linha);                                                                     // já removida = sucesso
  return { ok: true };
}

function saida(o) { return ContentService.createTextOutput(JSON.stringify(o)).setMimeType(ContentService.MimeType.JSON); }
function hex(bytes) { return bytes.map(function (b) { return ('0' + (b & 0xFF).toString(16)).slice(-2); }).join(''); }
function iguais(a, b) { if (a.length !== b.length) return false; var d = 0; for (var i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i); return d === 0; }
