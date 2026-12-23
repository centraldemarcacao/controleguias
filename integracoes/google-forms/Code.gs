/**
 * Controle de Guias — Google Forms -> Edge Function `forms-lote`.
 * Projeto Apps Script vinculado à PLANILHA de respostas (propriedade e acesso exclusivos do dono).
 * Gatilho: "Ao enviar formulário" (onFormSubmit), instalado por instalarGatilho().
 *
 * Propriedades do script (Configurações do projeto > Propriedades do script) — nunca no código:
 *   FORMS_HMAC_SECRET  mesmo valor do segredo da Edge Function
 *   FUNCTION_URL       https://<ref>.supabase.co/functions/v1/forms-lote
 */
var DESTINATARIO_PADRAO = 'Thalita';
var CAMPO_NOMES = ['Nomes dos pacientes', 'Pacientes', 'Nome do paciente'];   // título(s) da pergunta com os nomes
var CAMPO_DEST = ['Destinatário', 'Destinatária', 'Para'];                      // opcional
var TENTATIVAS = 3;

function instalarGatilho() {
  ScriptApp.getProjectTriggers().forEach(function (t) { ScriptApp.deleteTrigger(t); });
  ScriptApp.newTrigger('onFormSubmit').forSpreadsheet(SpreadsheetApp.getActive()).onFormSubmit().create();
}

/** Executar UMA vez: cria o Form "Entrega de guias", liga a esta planilha e instala o gatilho. */
function criarFormulario() {
  var ss = SpreadsheetApp.getActive();
  var f = FormApp.create('Entrega de guias');
  f.setDescription('Informe os nomes dos pacientes cujas guias estao sendo entregues.');
  f.addParagraphTextItem().setTitle('Nomes dos pacientes').setHelpText('Um nome por linha.').setRequired(true);
  f.addTextItem().setTitle('Destinatário').setHelpText('Opcional. Se ficar em branco, assume ' + DESTINATARIO_PADRAO + '.');
  f.setDestination(FormApp.DestinationType.SPREADSHEET, ss.getId());
  instalarGatilho();
  Logger.log('Link para enviar a ' + DESTINATARIO_PADRAO + ' (so o Form): ' + f.getPublishedUrl());
  Logger.log('Link de edicao (so seu): ' + f.getEditUrl());
}

function onFormSubmit(e) {
  var props = PropertiesService.getScriptProperties();
  var segredo = props.getProperty('FORMS_HMAC_SECRET'), url = props.getProperty('FUNCTION_URL');
  if (!segredo || !url) throw new Error('Configure FORMS_HMAC_SECRET e FUNCTION_URL nas propriedades do script.');

  var resp = e.response, itens = resp.getItemResponses(), nomes = [], dest = DESTINATARIO_PADRAO;
  itens.forEach(function (ir) {
    var t = String(ir.getItem().getTitle()).trim(), v = ir.getResponse();
    if (CAMPO_NOMES.indexOf(t) >= 0) nomes = nomes.concat(extrairNomes(v));
    else if (CAMPO_DEST.indexOf(t) >= 0 && String(v).trim()) dest = String(v).trim();
  });
  // Também aceita campos separados "Paciente 1", "Paciente 2"...
  itens.forEach(function (ir) {
    if (/^paciente\s*\d+$/i.test(String(ir.getItem().getTitle()).trim())) nomes = nomes.concat(extrairNomes(ir.getResponse()));
  });
  nomes = deduplicar(nomes);

  var chave = 'forms-' + resp.getId();             // idempotente: mesma resposta = mesma chave
  var corpo = JSON.stringify({ destinatario: dest, nomes: nomes, tipo: 'envio' });
  var r = enviar(url, segredo, chave, corpo);
  registrar(e, r, nomes.length);
}

/** Aceita array (checkbox), linhas, vírgulas ou ponto e vírgula. */
function extrairNomes(v) {
  var lista = Array.isArray(v) ? v : String(v || '').split(/[\r\n;,]+/);
  return lista.map(function (s) { return String(s).replace(/^\s*[-*•\d.)]+\s+/, '').replace(/\s+/g, ' ').trim(); })
              .filter(function (s) { return s.length > 0; });
}

function deduplicar(a) {
  var visto = {}, out = [];
  a.forEach(function (n) { var k = n.toLowerCase(); if (!visto[k]) { visto[k] = 1; out.push(n); } });
  return out;
}

function hex(bytes) {
  return bytes.map(function (b) { return ('0' + (b & 0xFF).toString(16)).slice(-2); }).join('');
}

function enviar(url, segredo, chave, corpo) {
  var ultimo = { codigo: 0, texto: 'sem resposta' };
  for (var i = 1; i <= TENTATIVAS; i++) {
    var ts = String(Math.floor(Date.now() / 1000));
    var sig = hex(Utilities.computeHmacSha256Signature(ts + '.' + chave + '.' + corpo, segredo));
    try {
      var res = UrlFetchApp.fetch(url, {
        method: 'post', contentType: 'application/json', payload: corpo, muteHttpExceptions: true,
        headers: { 'X-Timestamp': ts, 'X-Nonce': chave, 'X-Signature': sig }
      });
      ultimo = { codigo: res.getResponseCode(), texto: res.getContentText() };
      if (ultimo.codigo < 500) return ultimo;      // 2xx/4xx não repete (4xx é erro de conteúdo)
    } catch (err) { ultimo = { codigo: 0, texto: String(err) }; }
    Utilities.sleep(1000 * i);
  }
  return ultimo;
}

/** Marca o resultado na planilha (sem nomes duplicados em log; só contagens). */
function registrar(e, r, total) {
  var ok = r.codigo === 200, info = '';
  try { var j = JSON.parse(r.texto); info = ok ? ('gravados ' + j.gravados + ' | vinculadas ' + j.vinculadas + ' | sem guia ' + j.sem_guia + (j.duplicado ? ' | duplicado' : '')) : j.erro; } catch (x) { info = r.texto; }
  var aba = e.range ? e.range.getSheet() : SpreadsheetApp.getActiveSheet();
  var linha = e.range ? e.range.getRow() : aba.getLastRow();
  var col = aba.getLastColumn() + 1;
  var cab = aba.getRange(1, 1, 1, aba.getLastColumn()).getValues()[0], idx = cab.indexOf('Status integração');
  if (idx >= 0) col = idx + 1; else aba.getRange(1, col).setValue('Status integração');
  aba.getRange(linha, col).setValue((ok ? 'OK' : 'ERRO ' + r.codigo) + ' — ' + info + ' (' + total + ' nomes)');
  if (!ok) throw new Error('Falha ao enviar lote: HTTP ' + r.codigo + ' ' + info);   // dispara e-mail de falha do gatilho
}

/** Teste manual sem Forms: simula o lote de validação. */
function testeLoteValidacao() {
  var p = PropertiesService.getScriptProperties();
  var corpo = JSON.stringify({ destinatario: 'Thalita', nomes: ['Jurema Brito', 'Carolina Silvestre', 'Tadeu Silva'], tipo: 'envio' });
  Logger.log(JSON.stringify(enviar(p.getProperty('FUNCTION_URL'), p.getProperty('FORMS_HMAC_SECRET'), 'teste-' + Date.now(), corpo)));
}
