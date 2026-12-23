/* Controle de Guias — núcleo: autenticação, navegação, Operação Rápida, "Quem está com o quê" e alertas.
   Dados SEMPRE via RPC (nunca leitura direta de tabela). Sem bibliotecas externas (CSP estrita). */
(() => {
  'use strict';
  const CFG = window.APP_CONFIG || {};
  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const TZ = CFG.TIMEZONE || 'America/Fortaleza';
  const fmtDH = (iso) => (iso ? new Date(iso).toLocaleString('pt-BR', { timeZone: TZ, day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' }) : '—');
  const fmtData = (d) => (d ? String(d).slice(0, 10).split('-').reverse().join('/') : '—');
  const fmtH = (h) => (h == null ? '—' : Number(h) < 48 ? `${Number(h).toFixed(1).replace('.', ',')} h` : `${Math.floor(Number(h) / 24)} d`);

  const STATUS = { na_central: 'Na Central', em_transito: 'Em trânsito', na_recepcao: 'Na Recepção', em_tratamento: 'Em tratamento (Quimio)',
    aguardando_retorno: 'Aguardando retorno', extraviada_suspeita: 'EXTRAVIADA (suspeita)', concluida: 'Concluída', no_faturamento: 'No Faturamento' };
  const TIPO = { consultation: 'Consulta', treatment: 'Tratamento' };
  const ACAO = { create: 'Cadastro', dispatch: 'Despacho', receive: 'Recebimento', session_checkin: 'Check-in de sessão', session_consume: 'Baixa de sessão',
    return_request: 'Pedido de devolução', return_confirm: 'Devolução recebida', mark_missing: 'Extravio reportado', mark_found: 'Guia localizada',
    close: 'Conclusão', dispatch_cancel: 'Despacho cancelado' };
  const PAPEL = { central_guias: 'Central de Guias', recepcao: 'Recepção', quimio: 'Quimioterapia', gestor: 'Gestor', admin: 'Administrador' };
  const KIND = { sla_estourado: 'Prazo do setor estourado', transito_parado: 'Guia parada em trânsito', sessao_sem_baixa: 'Sessão sem baixa', saldo_zerado: 'Saldo zerado',
    saldo_baixo: 'Saldo baixo', validade_proxima: 'Validade próxima', guia_vencida: 'Guia vencida', fim_turno_sem_retorno: 'Fim de turno sem retorno',
    parada_longa: 'Parada há muito tempo', extraviada_suspeita: 'Extravio suspeito', ciclo_parado: 'Ciclo sem movimento', pendencia_manual: 'Pendência reportada' };
  const SEV = { critico: 'er', atencao: 'av', info: '' };
  const DESTINOS = { consultation: { CENTRAL: ['RECEPCAO', 'FATURAMENTO'], RECEPCAO: ['CENTRAL', 'FATURAMENTO'], FATURAMENTO: ['CENTRAL'] },
    treatment: { CENTRAL: ['RECEPCAO', 'QUIMIO', 'FATURAMENTO'], RECEPCAO: ['QUIMIO', 'CENTRAL'], QUIMIO: ['CENTRAL', 'RECEPCAO'], FATURAMENTO: ['CENTRAL'] } };
  const SETOR_NOME = { CENTRAL: 'Central de Guias', RECEPCAO: 'Recepção', QUIMIO: 'Quimioterapia', FATURAMENTO: 'Faturamento' };

  const E = { sess: null, perfil: null, aba: null, abas: {}, idleMin: Number(CFG.IDLE_MINUTES) || 30, alertas: [], mfaFator: null };

  /* ---------------- utilitários de interface ---------------- */
  let tToast;
  function toast(msg, erro = false) {
    const t = $('#toast'); t.textContent = msg; t.className = erro ? 'erro' : ''; t.hidden = false;
    clearTimeout(tToast); tToast = setTimeout(() => { t.hidden = true; }, erro ? 7000 : 3500);
  }
  const pill = (txt, cls = '') => `<span class="pill ${cls}">${esc(txt)}</span>`;
  const statusPill = (g) => pill(STATUS[g.current_status] || g.current_status, g.current_status === 'extraviada_suspeita' ? 'er' : g.current_status === 'em_transito' ? 'av' : g.current_status === 'concluida' ? 'ok' : '');
  function mostrar(view) { ['config', 'login', 'pin'].forEach((v) => { $('#view-' + v).hidden = v !== view; }); $('#view-app').hidden = view !== 'app'; }

  /* ---------------- sessão e API (GoTrue + PostgREST via fetch) ---------------- */
  const CHAVE_S = 'cg_sess';
  const lerSess = () => { try { return JSON.parse(sessionStorage.getItem(CHAVE_S) || 'null'); } catch { return null; } };
  const gravarSess = (s) => { E.sess = s; try { if (s) sessionStorage.setItem(CHAVE_S, JSON.stringify(s)); else sessionStorage.removeItem(CHAVE_S); } catch { /* ignora */ } };
  const base = () => String(CFG.SUPABASE_URL || '').replace(/\/$/, '');
  async function http(caminho, { metodo = 'POST', corpo, token } = {}) {
    const h = { apikey: CFG.SUPABASE_ANON_KEY, 'Content-Type': 'application/json' };
    if (token) h.Authorization = 'Bearer ' + token; else h.Authorization = 'Bearer ' + CFG.SUPABASE_ANON_KEY;
    let r;
    try { r = await fetch(base() + caminho, { method: metodo, headers: h, body: corpo === undefined ? undefined : JSON.stringify(corpo) }); }
    catch { const e = new Error('Sem conexão com o servidor. Verifique a internet e tente de novo.'); e.status = 0; throw e; }
    const txt = await r.text(); let j = null; try { j = txt ? JSON.parse(txt) : null; } catch { j = null; }
    if (!r.ok) {
      const e = new Error((j && (j.message || j.msg || j.error_description || j.error)) || `Erro ${r.status}`); e.status = r.status; e.code = j && j.code; throw e;
    }
    return j;
  }
  const tokens = (j) => ({ access_token: j.access_token, refresh_token: j.refresh_token, exp: Date.now() + (Number(j.expires_in) || 3600) * 1000 - 30000 });
  let refrescando = null;
  async function renovar() {
    if (!E.sess || !E.sess.refresh_token) throw Object.assign(new Error('Sessão expirada. Entre novamente.'), { status: 401 });
    if (!refrescando) {
      refrescando = http('/auth/v1/token?grant_type=refresh_token', { corpo: { refresh_token: E.sess.refresh_token } })
        .then((j) => gravarSess(tokens(j))).finally(() => { refrescando = null; });
    }
    return refrescando;
  }
  async function rpc(nome, args = {}) {
    if (!E.sess) throw Object.assign(new Error('Sessão expirada. Entre novamente.'), { status: 401 });
    if (Date.now() > E.sess.exp) { try { await renovar(); } catch (e) { sairLocal('Sua sessão expirou. Entre novamente.'); throw e; } }
    try { return await http('/rest/v1/rpc/' + nome, { corpo: args, token: E.sess.access_token }); }
    catch (e) {
      if (e.status === 401) { try { await renovar(); return await http('/rest/v1/rpc/' + nome, { corpo: args, token: E.sess.access_token }); } catch (e2) { sairLocal('Sua sessão expirou. Entre novamente.'); throw e2; } }
      throw e;
    }
  }
  // Edge Function (sincronização com a planilha Google e e-mail; convites). Usa o mesmo token da sessão.
  async function fn(nome, corpo = {}) {
    if (!E.sess) throw Object.assign(new Error('Sessão expirada. Entre novamente.'), { status: 401 });
    if (Date.now() > E.sess.exp) await renovar();
    return http('/functions/v1/' + nome, { corpo, token: E.sess.access_token });
  }
  // processa a fila na hora (até 4 passadas, pois a planilha sai em lotes) e devolve um texto curto para o aviso na tela
  async function sincronizar() {
    try {
      const det = []; let passou = 0;
      for (let i = 0; i < 4; i += 1) {
        const r = await fn('guia-sync', { acao: 'processar' });
        if (!r.processados) break;
        passou += r.processados; det.push(...(r.detalhes || []));
      }
      if (!passou) return { ok: true, texto: 'Planilha e e-mail em dia.' };
      const email = det.filter((d) => /^email/.test(d.tipo)), plan = det.filter((d) => /^planilha/.test(d.tipo));
      const partes = []; let ok = true;
      const resumo = (lista, nomeOk, nomeErro) => { if (!lista.length) return; const e = lista.find((d) => !d.ok);
        if (e) { ok = false; partes.push(`${nomeErro}${e.erro ? ' (' + e.erro + ')' : ''}`); } else partes.push(nomeOk); };
      resumo(email, 'E-mail enviado', 'E-mail NÃO enviado'); resumo(plan, 'Planilha atualizada', 'Planilha NÃO atualizada');
      return { ok, texto: partes.join('. ') + (ok ? '.' : '. Use "Reprocessar" na aba Sincronização.'), email: email.length ? !email.some((d) => !d.ok) : null, planilha: plan.length ? !plan.some((d) => !d.ok) : null };
    } catch (e) { return { ok: false, texto: `Sem sincronizar agora (${e.message}). Tente em "Reprocessar" na aba Sincronização.` }; }
  }
  let cacheConv = null;
  async function convenios(forcar = false) { if (!cacheConv || forcar) cacheConv = await rpc('convenios_listar', { p_somente_ativos: false }); return cacheConv; }
  // ação que pode devolver { ok:false, erro } (PIN errado etc.) — lança Error com a mensagem
  async function acao(nome, args) { const r = await rpc(nome, args); if (r && r.ok === false) throw new Error(r.erro || 'Não foi possível concluir.'); return r; }

  /* ---------------- login / MFA / PIN ---------------- */
  async function aposTokens(j) {
    gravarSess(tokens(j));
    const mf = await rpc('mfa_estado').catch(() => null);
    const fator = ((j.user && j.user.factors) || []).find((f) => f.status === 'verified' && f.factor_type === 'totp');
    if (mf && mf.tem_fator && mf.aal !== 'aal2' && fator) { E.mfaFator = fator.id; $('#form-login').hidden = true; $('#form-mfa').hidden = false; $('#mfa-codigo').focus(); return; }
    await entrar();
  }
  async function entrar() {
    try { E.perfil = await rpc('meu_perfil'); } catch (e) { sairLocal(e.status === 401 || /perfil/i.test(e.message) ? 'Seu usuário não tem perfil ativo neste sistema. Procure o administrador.' : e.message); return; }
    try { const c = await rpc('sessao_config'); if (c && c.inatividade_min) E.idleMin = c.inatividade_min; } catch { /* usa padrão */ }
    rpc('registrar_acesso', { p_evento: 'LOGIN' }).catch(() => {});
    if (E.perfil.deve_trocar_pin) { mostrar('pin'); $('#pin-atual').focus(); return; }
    iniciarApp();
  }
  function sairLocal(msg) {
    gravarSess(null); E.perfil = null; clearInterval(E.poll); clearTimeout(E.idle);
    mostrar('login'); $('#form-login').hidden = false; $('#form-mfa').hidden = true; $('#login-senha').value = '';
    const p = $('#login-erro'); if (msg) { p.textContent = msg; p.hidden = false; } else p.hidden = true;
    $$('dialog[open]').forEach((d) => d.close());
  }
  async function sair(motivo) {
    try { await rpc('registrar_acesso', { p_evento: motivo || 'LOGOUT' }); } catch { /* ignora */ }
    try { if (E.avisos) await E.avisos.aoSair(); } catch { /* ignora */ }
    try { await http('/auth/v1/logout', { token: E.sess && E.sess.access_token }); } catch { /* ignora */ }
    sairLocal(motivo === 'LOGOUT_INATIVIDADE' ? 'Você foi desconectado por inatividade.' : '');
  }
  function armarInatividade() {
    const rearmar = () => { clearTimeout(E.idle); E.idle = setTimeout(() => sair('LOGOUT_INATIVIDADE'), E.idleMin * 60000); };
    ['click', 'keydown', 'touchstart', 'pointerdown'].forEach((ev) => document.addEventListener(ev, rearmar, { passive: true }));
    rearmar();
  }

  /* ---------------- diálogo de confirmação de ação ---------------- */
  let acaoAtual = null;
  /* cfg: { titulo, resumo(html), campos:[{id,rotulo,tipo:'texto'|'area'|'select',opcoes:[[v,t]],obrigatorio,valor}], pin:'obrigatorio'|'opcional'|null,
            assinatura:true|false, enviar:async({vals,pin,png,modo})=>msg } */
  function abrirAcao(cfg) {
    const f = $('#form-acao'); f.noValidate = true; $('#acao-erro').hidden = true;
    $('#acao-titulo').textContent = cfg.titulo; $('#acao-resumo').innerHTML = cfg.resumo || ''; $('#acao-resumo').hidden = !cfg.resumo;
    $('#acao-campos').innerHTML = (cfg.campos || []).map((c) => {
      const req = c.obrigatorio ? ' required' : '';
      if (c.tipo === 'select') return `<label>${esc(c.rotulo)}<select id="ac-${c.id}"${req}>${c.opcoes.map(([v, t]) => `<option value="${esc(v)}">${esc(t)}</option>`).join('')}</select></label>`;
      if (c.tipo === 'area') return `<label>${esc(c.rotulo)}<textarea id="ac-${c.id}" rows="3" maxlength="400"${req}>${esc(c.valor || '')}</textarea></label>`;
      return `<label>${esc(c.rotulo)}<input id="ac-${c.id}" type="text" maxlength="200" value="${esc(c.valor || '')}"${req}></label>`;
    }).join('');
    const fs = $('#acao-assin'); fs.hidden = true; fs.innerHTML = ''; acaoAtual = { cfg, ass: null, comAssin: false };
    const exigeAssin = !!E.perfil.params.assinatura_obrigatoria;
    if (cfg.assinatura) {
      const chk = document.createElement('label'); chk.className = 'chk';
      chk.innerHTML = `<input type="checkbox" id="ac-quer-assin"${exigeAssin ? ' checked disabled' : ''}> Coletar assinatura de quem entrega/recebe${exigeAssin ? ' (obrigatória)' : ' (opcional)'}`;
      $('#acao-campos').appendChild(chk);
      acaoAtual.ass = window.Assinatura.montar(fs, { obrigatoria: exigeAssin });
      acaoAtual.ass.reiniciar(E.perfil.nome);
      const sw = () => { acaoAtual.comAssin = $('#ac-quer-assin').checked; fs.hidden = !acaoAtual.comAssin; $('#acao-pin-wrap').hidden = acaoAtual.comAssin || !cfg.pin; };
      $('#ac-quer-assin').addEventListener('change', sw); acaoAtual.sw = sw;
      $$('.eu', fs).forEach((e) => { e.textContent = E.perfil.nome; });
      if (exigeAssin) $('#ac-quer-assin').checked = true;
      sw();
    }
    $('#acao-pin-wrap').hidden = !cfg.pin || acaoAtual.comAssin;
    $('#acao-quem').textContent = E.perfil.nome + (cfg.pin === 'opcional' ? ' (opcional)' : '');
    $('#acao-pin').value = ''; $('#acao-ok').textContent = cfg.rotuloOk || 'Confirmar'; $('#acao-ok').disabled = false;
    $('#dlg-acao').showModal();
    const primeiro = $('#acao-campos input:not([type=checkbox]), #acao-campos select, #acao-campos textarea') || $('#acao-pin'); (primeiro || $('#acao-pin')).focus();
  }
  async function enviarAcao(ev) {
    ev.preventDefault();
    const { cfg, ass, comAssin } = acaoAtual; const erro = $('#acao-erro'); erro.hidden = true;
    const vals = {}; for (const c of cfg.campos || []) { const el = $('#ac-' + c.id); vals[c.id] = el.value.trim(); if (c.obrigatorio && !vals[c.id]) { erro.textContent = `Preencha: ${c.rotulo}.`; erro.hidden = false; return; } }
    let pin = null, png = null, modo = null;
    try {
      if (comAssin) { const o = ass.obter(); png = o.png; modo = o.modo; pin = $('#acao-assin .pin').value; }
      else pin = $('#acao-pin').value;
    } catch (e) { erro.textContent = e.message; erro.hidden = false; return; }
    if (cfg.pin === 'obrigatorio' && !/^\d{4,6}$/.test(pin || '')) { erro.textContent = 'Digite o seu PIN (4 a 6 dígitos).'; erro.hidden = false; return; }
    if (cfg.pin === 'opcional' && !pin) pin = null;
    const ok = $('#acao-ok'); ok.disabled = true;
    try { const msg = await cfg.enviar({ vals, pin, png, modo: png ? modo : null }); $('#dlg-acao').close(); if (msg) toast(msg); if (cfg.depois) await cfg.depois(); }
    catch (e) { erro.textContent = e.message; erro.hidden = false; }
    finally { ok.disabled = false; $('#acao-pin').value = ''; $$('#acao-assin .pin').forEach((i) => { i.value = ''; }); }
  }

  /* ---------------- ações sobre uma guia ---------------- */
  const resumoGuia = (g) => `<b>${esc(g.guide_number)}</b> · ${esc(g.patient_name)} · ${esc(TIPO[g.guide_type])}${g.convenio_nome ? ' · ' + esc(g.convenio_nome) : ''}<br>Com: ${esc(g.sector_name)}${g.current_holder_name ? ' — ' + esc(g.current_holder_name) : ''}`;
  const pinTransf = () => (E.perfil.params.pin_obrigatorio_transferencia ? 'obrigatorio' : 'opcional');
  const pinSessao = () => (E.perfil.params.pin_obrigatorio_sessao ? 'obrigatorio' : 'opcional');
  const meuSetor = () => E.perfil.sector_code;
  const souOperador = () => ['central_guias', 'recepcao', 'quimio'].includes(E.perfil.papel);

  function acoesDisponiveis(g) {
    const a = []; const meu = meuSetor(); const op = souOperador();
    const podeExcluir = ['central_guias', 'gestor', 'admin'].includes(E.perfil.papel);
    if (g.current_status === 'concluida') { if (podeExcluir) a.push('excluir'); return a; }
    if (op && g.current_status === 'em_transito' && g.dispatch_to_code === meu) a.push('receber');
    if (op && g.current_status === 'em_transito' && g.sector_code === meu) a.push('cancelar');
    if (op && g.sector_code === meu && !['em_transito', 'extraviada_suspeita'].includes(g.current_status)) {
      if (g.guide_type === 'treatment' && meu === 'QUIMIO' && g.cycle_custody) a.push('sessao');
      const dest = (DESTINOS[g.guide_type][meu] || []);
      if (dest.length) a.push('despachar');
      if (meu !== 'CENTRAL' && dest.includes('CENTRAL')) a.push('devolver');
      if (meu === 'CENTRAL' && E.perfil.papel === 'central_guias') a.push('fechar');
    }
    if (op && g.current_status === 'extraviada_suspeita') a.push('localizar');
    a.push('reportar'); a.push('historico'); if (podeExcluir) a.push('excluir');
    return a;
  }
  const recarregarGuia = async (id) => { if (E.aba === 'operacao') await E.abas.operacao.guia(id); else await E.abas[E.aba].carregar(); atualizarAlertas(); };

  const ACOES = {
    receber: (g) => abrirAcao({ titulo: 'Receber guia', resumo: resumoGuia(g) + `<br>Entregue por: <b>${esc(g.dispatched_by_name || '—')}</b>`, pin: pinTransf(), assinatura: true,
      campos: [{ id: 'notas', rotulo: 'Observação (opcional)', tipo: 'area' }], rotuloOk: 'Confirmar recebimento',
      enviar: async ({ vals, pin, png, modo }) => { await acao('guia_receber', { p_guide: g.id, p_pin: pin, p_png: png, p_notas: vals.notas || null, p_modo_assin: modo || 'desenhada' }); return 'Guia recebida: agora está com você.'; },
      depois: () => recarregarGuia(g.id) }),
    despachar: (g) => abrirAcao({ titulo: 'Despachar guia', resumo: resumoGuia(g), pin: pinTransf(), assinatura: true, rotuloOk: 'Despachar',
      campos: [{ id: 'destino', rotulo: 'Setor de destino', tipo: 'select', opcoes: DESTINOS[g.guide_type][meuSetor()].map((c) => [c, SETOR_NOME[c]]), obrigatorio: true },
        { id: 'notas', rotulo: 'Observação (opcional)', tipo: 'area' }],
      enviar: async ({ vals, pin, png, modo }) => { await acao('guia_despachar', { p_guide: g.id, p_destino: vals.destino, p_pin: pin, p_notas: vals.notas || null, p_png: png, p_modo_assin: modo || 'desenhada' }); return `Guia a caminho de ${SETOR_NOME[vals.destino]}. Você segue como responsável até o recebimento.`; },
      depois: () => recarregarGuia(g.id) }),
    devolver: (g) => abrirAcao({ titulo: 'Devolver para a Central', resumo: resumoGuia(g), pin: pinTransf(), assinatura: true, rotuloOk: 'Devolver',
      campos: [{ id: 'notas', rotulo: 'Observação (opcional)', tipo: 'area' }],
      enviar: async ({ vals, pin, png, modo }) => { await acao('guia_devolver', { p_guide: g.id, p_destino: 'CENTRAL', p_pin: pin, p_notas: vals.notas || null, p_png: png, p_modo_assin: modo || 'desenhada' }); return 'Devolução registrada. Falta a Central confirmar o recebimento.'; },
      depois: () => recarregarGuia(g.id) }),
    sessao: (g) => {
      const baixa = !!g.open_session_at;
      abrirAcao({ titulo: baixa ? 'Dar baixa da sessão' : 'Check-in da sessão', pin: pinSessao(), rotuloOk: baixa ? 'Dar baixa' : 'Fazer check-in',
        resumo: resumoGuia(g) + `<br>Saldo: <b>${g.remaining_sessions} de ${g.total_sessions}</b> sessões${baixa ? ' · sessão aberta desde ' + fmtDH(g.open_session_at) : ''}`,
        campos: [{ id: 'notas', rotulo: 'Observação (opcional)', tipo: 'area' }],
        enviar: async ({ vals, pin }) => { const r = await acao('guia_registrar_sessao', { p_guide: g.id, p_modo: baixa ? 'baixa' : 'checkin', p_pin: pin, p_notas: vals.notas || null });
          return baixa ? `Sessão baixada. Saldo: ${r.saldo}.` : 'Check-in registrado. Lembre de dar a baixa ao final.'; },
        depois: () => recarregarGuia(g.id) });
    },
    cancelar: (g) => abrirAcao({ titulo: 'Cancelar despacho', resumo: resumoGuia(g), pin: pinTransf(), rotuloOk: 'Cancelar despacho',
      campos: [{ id: 'motivo', rotulo: 'Motivo', tipo: 'texto', obrigatorio: true }],
      enviar: async ({ vals, pin }) => { await acao('guia_cancelar_despacho', { p_guide: g.id, p_motivo: vals.motivo, p_pin: pin }); return 'Despacho cancelado.'; }, depois: () => recarregarGuia(g.id) }),
    reportar: (g) => abrirAcao({ titulo: 'Reportar pendência ou extravio', resumo: resumoGuia(g), pin: 'opcional', rotuloOk: 'Reportar',
      campos: [{ id: 'tipo', rotulo: 'O que aconteceu?', tipo: 'select', opcoes: [['pendencia', 'Pendência (algo errado/faltando na guia)'], ['extravio', 'Extravio (não encontro a guia)']], obrigatorio: true },
        { id: 'notas', rotulo: 'Descreva (obrigatório)', tipo: 'area', obrigatorio: true }],
      enviar: async ({ vals, pin }) => { await acao('guia_reportar', { p_guide: g.id, p_tipo: vals.tipo, p_notas: vals.notas, p_pin: pin }); return vals.tipo === 'extravio' ? 'Extravio registrado. A guia ficou marcada como suspeita.' : 'Pendência registrada.'; },
      depois: () => recarregarGuia(g.id) }),
    localizar: (g) => abrirAcao({ titulo: 'Guia localizada', resumo: resumoGuia(g), pin: 'opcional', rotuloOk: 'Confirmar',
      campos: [{ id: 'notas', rotulo: 'Onde estava? (obrigatório)', tipo: 'area', obrigatorio: true }],
      enviar: async ({ vals, pin }) => { await acao('guia_localizar', { p_guide: g.id, p_notas: vals.notas, p_pin: pin }); return 'Guia localizada e de volta ao fluxo.'; }, depois: () => recarregarGuia(g.id) }),
    fechar: (g) => abrirAcao({ titulo: 'Concluir guia', resumo: resumoGuia(g), pin: pinTransf(), rotuloOk: 'Concluir',
      campos: [{ id: 'motivo', rotulo: 'Motivo (ex.: faturada, ciclo encerrado)', tipo: 'texto', obrigatorio: true }],
      enviar: async ({ vals, pin }) => { await acao('guia_fechar', { p_guide: g.id, p_motivo: vals.motivo, p_pin: pin }); return 'Guia concluída.'; }, depois: () => recarregarGuia(g.id) }),
    excluir: (g) => abrirAcao({ titulo: 'Excluir guia', pin: 'obrigatorio', rotuloOk: 'Excluir definitivamente',
      resumo: resumoGuia(g) + '<br><br><span class="msg er">Atenção: o nome do paciente é apagado, a guia sai das telas e da planilha, e a ação não pode ser desfeita. Só a trilha de auditoria (sem dados pessoais) permanece.</span>',
      campos: [{ id: 'confirma', rotulo: 'Digite EXCLUIR para confirmar', tipo: 'texto', obrigatorio: true }],
      enviar: async ({ vals, pin }) => {
        if (vals.confirma.toUpperCase() !== 'EXCLUIR') throw new Error('Digite EXCLUIR para confirmar.');
        await acao('guia_excluir', { p_guide_id: g.id, p_pin: pin });
        const s = await sincronizar(); return `Guia ${g.guide_number} excluída. ${s.texto}`;
      },
      depois: async () => { if (E.aba === 'operacao') { const o = E.abas.operacao; if (o.limpar) o.limpar(); else await o.carregar(); } else await E.abas[E.aba].carregar(); atualizarAlertas(); } }),
    historico: (g) => abrirDetalhe(g.id),
  };
  const BOTOES = {
    receber: ['Receber Guia', 'ok', ''], despachar: ['Despachar p/ Setor', 'encaminhar', ''], sessao: ['Registrar Sessão', 'relogio', ''],
    devolver: ['Devolver p/ Central', 'devolver', ''], reportar: ['Reportar Pendência/Extravio', 'alerta', 'sec'], cancelar: ['Cancelar despacho', 'fechar', 'sec'],
    localizar: ['Guia localizada', 'ok', ''], fechar: ['Concluir guia', 'verificar', 'sec'], excluir: ['Excluir guia', 'lixeira', 'perigo'], historico: ['Ver histórico', 'camadas', 'sec'],
  };
  const botoesHtml = (g) => acoesDisponiveis(g).map((k) => {
    let [t, ic, cls] = BOTOES[k]; if (k === 'sessao') t = g.open_session_at ? 'Dar baixa da sessão' : 'Check-in da sessão';
    return `<button class="btn ${cls}" data-acao="${k}" data-ico="${ic}">${esc(t)}</button>`;
  }).join('');

  /* ---------------- detalhe / linha do tempo (auditoria por guia) ---------------- */
  async function abrirDetalhe(id) {
    const dlg = $('#dlg-detalhe'); $('#det-corpo').innerHTML = '<p class="vazio">Carregando…</p>'; if (!dlg.open) dlg.showModal();
    try {
      const d = await rpc('guia_detalhe', { p_id: id }); const g = d.guia;
      const verAss = ['central_guias', 'gestor', 'admin'].includes(E.perfil.papel);
      $('#det-corpo').innerHTML = `<h2 id="det-titulo">Guia ${esc(g.guide_number)} ${statusPill(g)}</h2>
        <div class="fatos"><div class="fato"><b>Paciente</b>${esc(g.patient_name)}</div><div class="fato"><b>Tipo</b>${esc(TIPO[g.guide_type])}</div>
        <div class="fato"><b>Convênio</b>${esc(g.convenio_nome || g.payer_name || g.payer_type)}</div><div class="fato"><b>Validade</b>${fmtData(g.valid_until)}</div>
        <div class="fato"><b>Com</b>${esc(g.sector_name)}${g.current_holder_name ? '<br>' + esc(g.current_holder_name) : ''}</div><div class="fato"><b>Parada há</b>${fmtH(g.horas_parada)}</div>
        ${g.guide_type === 'treatment' ? `<div class="fato"><b>Sessões</b>${g.used_sessions}/${g.total_sessions} (saldo ${g.remaining_sessions})</div>` : ''}
        <div class="fato"><b>Código da pasta</b><span class="mono">${esc(g.folder_code)}</span></div></div>
        ${d.cadeia_ok ? '<p class="msg ok">Cadeia de registros íntegra: nenhuma movimentação foi alterada.</p>' : '<p class="msg er"><b>ALERTA DE INTEGRIDADE:</b> a cadeia de registros desta guia não confere. Avise a gestão.</p>'}
        ${d.alertas.filter((a) => !a.resolved_at).map((a) => `<p class="msg ${SEV[a.severity]}">${esc(KIND[a.kind] || a.kind)} — ${esc(a.message)}</p>`).join('')}
        <h3>Linha do tempo da custódia</h3><ol class="tl">${d.linha_do_tempo.map((m) => `<li><b>${esc(ACAO[m.action] || m.action)}</b> · ${fmtDH(m.quando)}
          ${m.de || m.para ? `<br>${esc(m.de_code || '—')} → ${esc(m.para_code || '—')}` : ''}
          ${m.entregue_por ? `<br>Entregou: ${esc(m.entregue_por)}` : ''}${m.recebido_por ? ` · Recebeu: ${esc(m.recebido_por)}` : ''}
          <br><small>Registrado por ${esc(m.executado_por)} · confirmação: ${esc(m.metodo || '—')}${m.session_delta ? ' · sessão ' + (m.session_delta > 0 ? '+' : '') + m.session_delta : ''}</small>
          ${m.tem_assinatura && verAss ? ` <button class="btn mini sec" data-ver-assin="${m.id}">Ver assinatura</button><span data-assin-lugar="${m.id}"></span>` : m.tem_assinatura ? ' <small>(com assinatura)</small>' : ''}
          ${m.notas ? `<br><i>${esc(m.notas)}</i>` : ''}</li>`).join('')}</ol>
        <div class="acoes">${botoesHtml(g)}</div>`;
      $('#det-corpo .acoes [data-acao="historico"]').remove();
      $('#det-corpo').onclick = async (ev) => {
        const b = ev.target.closest('[data-acao]'); if (b) { $('#dlg-detalhe').close(); ACOES[b.dataset.acao](g); return; }
        const v = ev.target.closest('[data-ver-assin]');
        if (v) { try { const r = await rpc('guia_assinatura', { p_movimento: Number(v.dataset.verAssin) });
            $(`[data-assin-lugar="${v.dataset.verAssin}"]`).innerHTML = r.png ? `<br><img alt="Assinatura" src="${esc(r.png)}" width="240">` : '<br><small>Somente PIN (sem imagem).</small>'; } catch (e) { toast(e.message, true); } }
      };
    } catch (e) { $('#det-corpo').innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
  }

  /* ---------------- ABA: Operação Rápida ---------------- */
  const operacao = (() => {
    let atual = null;
    const raiz = () => $('#aba-operacao');
    function montar() {
      raiz().innerHTML = `<div class="card"><form id="op-form" role="search">
        <label for="op-q">Nome do paciente (ou número da guia / código da pasta)</label>
        <div class="linha"><input id="op-q" class="busca-grande" type="search" autocomplete="off" autocapitalize="characters" spellcheck="false" placeholder="Digite ou passe o leitor de QR" autofocus>
        <button class="btn fixo" type="submit" data-ico="busca">Buscar</button><button class="btn sec fixo" type="button" id="op-camera" data-ico="camera" hidden>Câmera</button></div></form>
        <div id="op-lista" class="resultados" aria-live="polite"></div></div><div id="op-foco"></div><div id="op-pendentes"></div>`;
      $('#op-form').addEventListener('submit', (ev) => { ev.preventDefault(); buscar($('#op-q').value); });
      $('#op-lista').addEventListener('click', (ev) => { const b = ev.target.closest('[data-id]'); if (b) guia(Number(b.dataset.id)); });
      $('#op-foco').addEventListener('click', (ev) => { const b = ev.target.closest('[data-acao]'); if (b && atual) ACOES[b.dataset.acao](atual); });
      $('#op-pendentes').addEventListener('click', (ev) => { const b = ev.target.closest('[data-id]'); if (b) guia(Number(b.dataset.id)); });
      if ('BarcodeDetector' in window && navigator.mediaDevices) { $('#op-camera').hidden = false; $('#op-camera').addEventListener('click', lerCamera); }
    }
    async function buscar(q) {
      q = (q || '').trim(); const lista = $('#op-lista'); $('#op-foco').innerHTML = ''; atual = null;
      if (q.length < 3) { lista.innerHTML = '<p class="msg av">Digite pelo menos 3 caracteres.</p>'; return; }
      try {
        const r = await rpc('guia_buscar', { p_q: q, p_limite: 10 });
        if (!r.length) { lista.innerHTML = '<p class="msg av">Nenhuma guia encontrada. Confira o número ou use o código impresso na pasta.</p>'; return; }
        if (r.length === 1 || r[0].rank <= 1) { lista.innerHTML = ''; mostrarGuia(r[0]); return; }
        lista.innerHTML = r.map((g) => `<button class="res" data-id="${g.id}"><span class="num">${esc(g.guide_number)}</span><span>${esc(g.patient_name)} · ${esc(TIPO[g.guide_type])}</span><span>${statusPill(g)} ${esc(g.sector_name)}</span></button>`).join('');
      } catch (e) { lista.innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
    }
    function mostrarGuia(g) {
      atual = g; $('#op-lista').innerHTML = '';
      const venc = g.dias_para_vencer;
      const zerado = g.guide_type === 'treatment' && g.remaining_sessions === 0, baixo = g.guide_type === 'treatment' && g.remaining_sessions > 0 && g.remaining_sessions <= 1;
      $('#op-foco').innerHTML = `<div class="card guia-foco"><div class="cab"><span class="num">${esc(g.guide_number)}</span><span>${statusPill(g)} ${pill(TIPO[g.guide_type])}</span></div>
        <div class="fatos"><div class="fato"><b>Paciente</b>${esc(g.patient_name)}</div><div class="fato"><b>Com quem está</b>${esc(g.sector_name)}${g.current_holder_name ? '<br>' + esc(g.current_holder_name) : ''}</div>
        <div class="fato"><b>Parada há</b>${fmtH(g.horas_parada)}${g.sla_estourado ? ' ' + pill('prazo estourado', 'er') : ''}</div>
        <div class="fato"><b>Validade</b>${fmtData(g.valid_until)}${venc != null && venc < 0 ? ' ' + pill('vencida', 'er') : venc != null && venc <= 7 ? ' ' + pill(`${venc} d`, 'av') : ''}</div>
        ${g.guide_type === 'treatment' ? `<div class="fato"><b>Saldo de sessões</b><span class="saldo">${g.remaining_sessions} de ${g.total_sessions}</span> ${zerado ? pill('zerado', 'er') : baixo ? pill('baixo', 'av') : ''}${g.open_session_at ? '<br>' + pill('sessão aberta', 'av') : ''}</div>` : ''}
        ${g.current_status === 'em_transito' ? `<div class="fato"><b>Em trânsito</b>${esc(g.sector_code)} → ${esc(g.dispatch_to_code)}<br>Entregue por ${esc(g.dispatched_by_name)}</div>` : ''}</div>
        ${g.current_status === 'extraviada_suspeita' ? '<p class="msg er">Guia marcada como EXTRAVIADA (suspeita). Se encontrou, use “Guia localizada”.</p>' : ''}
        ${g.current_status === 'em_transito' && g.dispatch_to_code === meuSetor() ? '<p class="msg av">Esta guia está chegando ao seu setor: confira o documento físico e confirme o recebimento.</p>' : ''}
        <div class="acoes">${botoesHtml(g)}</div></div>`;
      window.__icoRefresh && window.__icoRefresh();
    }
    async function guia(id) { try { const d = await rpc('guia_detalhe', { p_id: id }); mostrarGuia(d.guia); $('#op-foco').scrollIntoView({ block: 'nearest' }); pendentes(); } catch (e) { toast(e.message, true); } }
    async function pendentes() {
      const el = $('#op-pendentes'); if (!el) return;
      try {
        if (!souOperador()) { el.innerHTML = ''; return; }
        const [rt, rs] = await Promise.all([rpc('guias_custodia', { p_filtros: { status: 'em_transito' } }), rpc('guias_custodia', { p_filtros: { setor: meuSetor() } })]);
        const chegando = rt.itens.filter((g) => g.dispatch_to_code === meuSetor());
        const minhas = rs.itens.filter((g) => g.current_status !== 'em_transito');
        const sec = (t, l, c) => (l.length ? `<div class="card"><h2>${t} <span class="badge${c ? '' : ' neutro'}">${l.length}</span></h2><div class="resultados">${l.slice(0, 12).map((g) => `<button class="res" data-id="${g.id}"><span><span class="num">${esc(g.guide_number)}</span> ${statusPill(g)} ${g.sla_estourado ? pill('atraso', 'er') : ''}</span><span>${esc(g.patient_name)} · ${esc(TIPO[g.guide_type])} · ${fmtH(g.horas_parada)}</span></button>`).join('')}</div></div>` : '');
        el.innerHTML = souOperador() ? sec('Chegando ao meu setor (aguardam recebimento)', chegando, true) + sec(`Guias sob a custódia de ${SETOR_NOME[meuSetor()]}`, minhas, false) : '';
      } catch { el.innerHTML = ''; }
    }
    async function lerCamera() {
      const dlg = $('#dlg-scan'), v = $('#scan-video'); let stream, ativo = true;
      try { stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: 'environment' } }); } catch { toast('Não foi possível abrir a câmera.', true); return; }
      v.srcObject = stream; await v.play(); dlg.showModal(); $('#scan-msg').textContent = 'Aponte para o QR Code da pasta.';
      const det = new window.BarcodeDetector({ formats: ['qr_code'] });
      const fim = () => { ativo = false; stream.getTracks().forEach((t) => t.stop()); if (dlg.open) dlg.close(); };
      $('#scan-fechar').onclick = fim;
      (async function laco() { while (ativo) { try { const r = await det.detect(v); if (r.length) { fim(); $('#op-q').value = r[0].rawValue; buscar(r[0].rawValue); return; } } catch { /* tenta de novo */ } await new Promise((res) => setTimeout(res, 300)); } })();
    }
    return { montar, async carregar() { if (!$('#op-q')) montar(); await pendentes(); }, guia, buscar, abrir() { if (!$('#op-q')) montar(); $('#op-q').focus(); pendentes(); } };
  })();

  /* ---------------- ABA: Quem está com o quê ---------------- */
  const quem = (() => {
    const F = { tipo: '', setor: '', status: '', venc_dias: '', sla: false, saldo: '', q: '', incluir_concluidas: false };
    let dados = null;
    const raiz = () => $('#aba-painel');
    function montar() {
      raiz().innerHTML = `<div class="kpis" id="qk"></div><div class="card"><form id="qf" class="linha">
        <label>Tipo<select id="qf-tipo"><option value="">Todos</option><option value="consultation">Consulta</option><option value="treatment">Tratamento</option></select></label>
        <label>Convênio<select id="qf-conv"><option value="">Todos</option></select></label>
        <label>Local atual<select id="qf-setor"><option value="">Todos</option>${Object.entries(SETOR_NOME).map(([c, n]) => `<option value="${c}">${n}</option>`).join('')}</select></label>
        <label>Status<select id="qf-status"><option value="">Todos (ativas)</option>${Object.entries(STATUS).map(([c, n]) => `<option value="${c}">${n}</option>`).join('')}</select></label>
        <label>Vence em até<select id="qf-venc"><option value="">—</option><option value="0">Vencidas/hoje</option><option value="7">7 dias</option><option value="15">15 dias</option><option value="30">30 dias</option></select></label>
        <label>Saldo (quimio)<select id="qf-saldo"><option value="">—</option><option value="zerado">Zerado</option><option value="baixo">Baixo</option></select></label>
        <label>Busca<input id="qf-q" type="search" placeholder="nome do paciente, nº ou responsável"></label>
        <label class="chk fixo"><input id="qf-sla" type="checkbox">Só atrasadas</label><label class="chk fixo"><input id="qf-conc" type="checkbox">Incluir concluídas</label>
        <button class="btn fixo" type="submit" data-ico="filtro">Filtrar</button><button class="btn sec fixo" type="button" id="qf-limpar">Limpar</button></form></div>
        <div class="card"><div class="linha"><b id="q-total" class="fixo"></b><button class="btn sec mini fixo" id="q-xlsx" data-ico="planilha">Exportar XLSX</button><button class="btn sec mini fixo" id="q-csv" data-ico="baixar">Exportar CSV</button></div>
        <div class="tabela-wrap"><table><thead><tr><th>Paciente</th><th>Guia</th><th>Convênio</th><th>Onde está</th><th>Status</th><th>Parada</th><th>Saldo</th><th>Validade</th></tr></thead><tbody id="q-corpo"></tbody></table></div></div>`;
      const ler = () => { F.tipo = $('#qf-tipo').value; F.convenio_id = $('#qf-conv').value; F.setor = $('#qf-setor').value; F.status = $('#qf-status').value; F.venc_dias = $('#qf-venc').value; F.saldo = $('#qf-saldo').value;
        F.q = $('#qf-q').value; F.sla = $('#qf-sla').checked; F.incluir_concluidas = $('#qf-conc').checked; };
      $('#qf').addEventListener('submit', (ev) => { ev.preventDefault(); ler(); carregar(); });
      $('#qf-limpar').addEventListener('click', () => { $('#qf').reset(); ler(); carregar(); });
      $('#q-corpo').addEventListener('click', (ev) => { const tr = ev.target.closest('tr[data-id]'); if (tr) abrirDetalhe(Number(tr.dataset.id)); });
      $('#qk').addEventListener('click', (ev) => { const k = ev.target.closest('[data-f]'); if (!k) return; $('#qf').reset(); const [c, v] = k.dataset.f.split('='); if (c === 'sla') $('#qf-sla').checked = true; else if (c === 'saldo') $('#qf-saldo').value = v; else if (c === 'status') $('#qf-status').value = v; else if (c === 'venc') $('#qf-venc').value = v; ler(); carregar(); });
      $('#q-xlsx').addEventListener('click', () => exportar('xlsx')); $('#q-csv').addEventListener('click', () => exportar('csv'));
    }
    const linhasExport = () => dados.itens.map((g) => [g.guide_number, g.patient_name, g.convenio_nome || g.payer_type, TIPO[g.guide_type], g.sector_name, g.current_holder_name || '', STATUS[g.current_status], Number(g.horas_parada), g.guide_type === 'treatment' ? g.remaining_sessions : '', g.valid_until ? fmtData(g.valid_until) : '', g.sla_estourado ? 'SIM' : '']);
    const COLS = ['Guia', 'Paciente', 'Convênio', 'Tipo', 'Setor', 'Responsável', 'Status', 'Horas paradas', 'Saldo sessões', 'Validade', 'Atrasada'];
    function exportar(fmt) { if (!dados) return; window.CG.baixarTabela('guias-em-custodia', COLS, linhasExport(), fmt); }
    async function carregar() {
      if (!$('#qk')) montar();
      try {
        const [res, r] = await Promise.all([rpc('painel_resumo').catch(() => null), rpc('guias_custodia', { p_filtros: F })]); dados = r;
        if (res) $('#qk').innerHTML = [['Guias ativas', res.ativas, '', 'status='], ['Em trânsito', res.em_transito, res.em_transito ? 'av' : '', 'status=em_transito'], ['Extraviadas (suspeita)', res.extraviadas, res.extraviadas ? 'er' : '', 'status=extraviada_suspeita'],
          ['Prazo estourado', res.sla_estourado, res.sla_estourado ? 'er' : '', 'sla=1'], ['Vencendo', res.vencendo, res.vencendo ? 'av' : '', 'venc=7'], ['Saldo zerado (quimio)', res.saldo_zerado, res.saldo_zerado ? 'er' : '', 'saldo=zerado']]
          .map(([t, n, c, f]) => `<button class="kpi ${c}" data-f="${f}"><b>${n}</b>${t}</button>`).join('');
        else $('#qk').innerHTML = '';
        $('#q-total').textContent = `${r.total} guia(s)${r.total > r.itens.length ? ` (mostrando ${r.itens.length})` : ''}`;
        $('#q-corpo').innerHTML = r.itens.length ? r.itens.map((g) => {
          const zer = g.guide_type === 'treatment' && g.remaining_sessions === 0 && g.current_status !== 'concluida', bx = g.guide_type === 'treatment' && g.remaining_sessions === 1;
          const cls = g.current_status === 'extraviada_suspeita' || g.sla_estourado || zer ? 'linha-er' : bx || (g.dias_para_vencer != null && g.dias_para_vencer <= 7) ? 'linha-av' : '';
          return `<tr class="clic ${cls}" data-id="${g.id}" tabindex="0"><td><b>${esc(g.patient_name)}</b></td><td>${esc(g.guide_number)}<br><small>${esc(TIPO[g.guide_type])}</small></td><td>${esc(g.convenio_nome || g.payer_type)}</td>
            <td>${esc(g.sector_name)}<br><small>${esc(g.current_holder_name || '')}${g.current_status === 'em_transito' ? ' → ' + esc(g.dispatch_to_code) : ''}</small></td><td>${statusPill(g)}</td>
            <td>${fmtH(g.horas_parada)} ${g.sla_estourado ? pill('atraso', 'er') : ''}</td><td>${g.guide_type === 'treatment' ? `${g.remaining_sessions}/${g.total_sessions} ${zer ? pill('zerado', 'er') : bx ? pill('baixo', 'av') : ''}` : '—'}</td>
            <td>${fmtData(g.valid_until)}${g.dias_para_vencer != null && g.dias_para_vencer < 0 ? ' ' + pill('vencida', 'er') : ''}</td></tr>`;
        }).join('') : '<tr><td colspan="8" class="vazio">Nenhuma guia com esses filtros.</td></tr>';
      } catch (e) { toast(e.message, true); }
    }
    return { carregar };
  })();

  /* ---------------- ABA: Alertas ---------------- */
  const alertas = (() => {
    async function carregar() {
      const el = $('#aba-alertas');
      try {
        const r = await rpc('alertas_listar', {}); E.alertas = r; badge();
        el.innerHTML = `<div class="card"><h2>Alertas abertos <span class="badge">${r.length}</span></h2>${r.length ? `<div class="tabela-wrap"><table><thead><tr><th>Gravidade</th><th>Alerta</th><th>Guia</th><th>Com</th><th>Desde</th><th></th></tr></thead><tbody>${r.map((a) => `<tr class="clic ${a.severity === 'critico' ? 'linha-er' : a.severity === 'atencao' ? 'linha-av' : ''}" data-id="${a.guia.id}">
          <td>${pill(a.severity, SEV[a.severity])}</td><td><b>${esc(KIND[a.kind] || a.kind)}</b><br><small>${esc(a.message)}</small></td><td>${esc(a.guia.guide_number)}<br><small>${esc(a.guia.patient_name)}</small></td>
          <td>${esc(a.sector_name || a.guia.sector_code)}<br><small>${esc(a.guia.current_holder_name || '')}</small></td><td>${fmtDH(a.created_at)}</td>
          <td>${a.kind === 'pendencia_manual' ? `<button class="btn mini sec" data-resolver="${a.id}">Resolver</button>` : ''}</td></tr>`).join('')}</tbody></table></div>` : '<p class="vazio">Nenhum alerta aberto. Tudo em ordem.</p>'}
          <p class="dica">Os alertas se resolvem sozinhos quando a situação é corrigida (guia recebida, baixa feita, guia devolvida). Pendências reportadas à mão exigem “Resolver”.</p></div>`;
        el.onclick = (ev) => { const rs = ev.target.closest('[data-resolver]');
          if (rs) { ev.stopPropagation(); abrirAcao({ titulo: 'Resolver pendência', campos: [{ id: 'nota', rotulo: 'O que foi feito?', tipo: 'area', obrigatorio: true }], rotuloOk: 'Resolver',
            enviar: async ({ vals }) => { await acao('alerta_resolver', { p_alerta: Number(rs.dataset.resolver), p_nota: vals.nota }); return 'Pendência resolvida.'; }, depois: carregar }); return; }
          const tr = ev.target.closest('tr[data-id]'); if (tr) abrirDetalhe(Number(tr.dataset.id)); };
      } catch (e) { el.innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
    }
    return { carregar };
  })();
  function badge() { const n = E.alertas.length, b = $('#badge-alertas'); b.hidden = !n; b.textContent = n > 99 ? '99+' : n; const nb = $('#nav-badge-alertas'); if (nb) { nb.hidden = !n; nb.textContent = n; } }
  async function atualizarAlertas() { try { E.alertas = await rpc('alertas_listar', {}); badge(); } catch { /* ignora */ } }

  /* ---------------- exportação (XLSX/CSV) ---------------- */
  function baixarBlob(nome, bytes, tipo) { const url = URL.createObjectURL(new Blob([bytes], { type: tipo })); const a = document.createElement('a'); a.href = url; a.download = nome; document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(url), 4000); }
  function baixarTabela(nome, colunas, linhas, fmt) {
    const carimbo = new Date().toLocaleString('sv-SE', { timeZone: TZ }).replace(/[: ]/g, '-').slice(0, 16);
    if (fmt === 'csv') {
      const cel = (v) => { let s = String(v ?? ''); if (/^[=+\-@\t\r]/.test(s)) s = "'" + s; return /[";\n]/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s; };
      baixarBlob(`${nome}-${carimbo}.csv`, '\ufeff' + [colunas, ...linhas].map((l) => l.map(cel).join(';')).join('\r\n'), 'text/csv;charset=utf-8');
    } else {
      const bytes = window.criarXlsx({ nome: nome.slice(0, 28), colunas: colunas.map((t) => ({ titulo: t, largura: Math.max(14, t.length + 4), tipo: 'texto' })), linhas: linhas.map((l) => l.map((v) => (v == null ? '' : v))) });
      baixarBlob(`${nome}-${carimbo}.xlsx`, bytes, 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet');
    }
  }

  /* ---------------- minha conta ---------------- */
  async function abrirConta() {
    const p = E.perfil; const mf = await rpc('mfa_estado').catch(() => null);
    $('#conta-corpo').innerHTML = `<p><b>${esc(p.nome)}</b><br>${esc(PAPEL[p.papel])}${p.sector_name ? ' · ' + esc(p.sector_name) : ''}<br><small>${esc(p.email)}</small></p>
      <div class="acoes"><button class="btn sec" id="c-avisos" data-ico="sino">Avisos no aparelho</button><button class="btn sec" id="c-pin" data-ico="pin">Trocar PIN</button>
      <button class="btn sec" data-tema-btn></button><button class="btn perigo" id="c-sair" data-ico="sair">Sair</button></div>
      ${mf && mf.exigido && !mf.tem_fator ? '<p class="msg av">A verificação em duas etapas é obrigatória para o seu perfil: ative-a no app autenticador (cadastro pelo administrador).</p>' : ''}`;
    $('#c-sair').onclick = () => { $('#dlg-conta').close(); sair('LOGOUT'); };
    $('#c-avisos').onclick = () => { $('#dlg-conta').close(); E.avisos.abrir(); };
    $('#c-pin').onclick = () => { $('#dlg-conta').close(); abrirAcao({ titulo: 'Trocar PIN', pin: null, rotuloOk: 'Salvar',
      campos: [{ id: 'atual', rotulo: 'PIN atual', tipo: 'texto', obrigatorio: true }, { id: 'novo', rotulo: 'Novo PIN (4 a 6 dígitos)', tipo: 'texto', obrigatorio: true }],
      enviar: async ({ vals }) => { await acao('trocar_pin', { p_atual: vals.atual, p_novo: vals.novo }); return 'PIN alterado.'; } });
      $$('#ac-atual,#ac-novo').forEach((i) => { i.type = 'password'; i.inputMode = 'numeric'; i.maxLength = 6; i.autocomplete = 'off'; }); };
    window.__icoRefresh && window.__icoRefresh();
    $('#dlg-conta').showModal();
  }

  /* ---------------- app / navegação ---------------- */
  function registrarAba(id, titulo, ico, papeis, modulo) { E.abas[id] = Object.assign({ id, titulo, ico, papeis }, modulo); }
  function irPara(id) {
    E.aba = id; $$('#main > section').forEach((s) => { s.hidden = s.id !== 'aba-' + id; });
    $$('#nav button').forEach((b) => { if (b.dataset.aba === id) b.setAttribute('aria-current', 'page'); else b.removeAttribute('aria-current'); });
    const m = E.abas[id]; if (m.abrir) m.abrir(); else m.carregar();
  }
  function iniciarApp() {
    mostrar('app'); const p = E.perfil;
    $('#quem').textContent = `${p.nome} · ${PAPEL[p.papel]}${p.sector_name ? ' · ' + p.sector_name : ''}`;
    const ORDEM = ['enviar', 'operacao', 'painel', 'destinatarios', 'convenios', 'fechamento', 'alertas', 'sync', 'gestao'];
    const lista = ORDEM.map((i) => E.abas[i]).filter((a) => a && a.papeis.includes(p.papel));
    $('#nav').innerHTML = lista.map((a) => `<button data-aba="${a.id}" data-ico="${a.ico}">${esc(a.titulo)}${a.id === 'alertas' ? ' <span class="badge" id="nav-badge-alertas" hidden>0</span>' : ''}</button>`).join('');
    $('#nav').onclick = (ev) => { const b = ev.target.closest('[data-aba]'); if (b) irPara(b.dataset.aba); };
    irPara(lista[0].id); atualizarAlertas(); armarInatividade();
    // "Acessos" só aparece para o proprietário (o banco confere de novo em cada chamada)
    rpc('acessos_autorizado').then((ok) => { if (ok === true && E.abas.acessos && !$('#nav [data-aba=acessos]')) {
      const b = document.createElement('button'); b.dataset.aba = 'acessos'; b.dataset.ico = E.abas.acessos.ico; b.textContent = E.abas.acessos.titulo; $('#nav').appendChild(b);
      if (window.aplicarIcones) window.aplicarIcones($("#nav")); } }).catch(() => {});
    E.poll = setInterval(() => { atualizarAlertas(); if (!document.hidden && E.aba === 'operacao') operacao.carregar(); }, 60000);
    if (E.avisos) E.avisos.sincronizar();
  }

  async function iniciar() {
    if (!CFG.SUPABASE_URL || !CFG.SUPABASE_ANON_KEY || /SEU-PROJETO/.test(CFG.SUPABASE_URL)) { mostrar('config'); return; }
    $('#login-unidade').textContent = CFG.UNIDADE || '';
    E.avisos = window.criarAvisos({ $, rpc, toast }); E.avisos.ligar();
    $('#avisos-fechar').onclick = () => $('#dlg-avisos').close();
    $('#form-login').addEventListener('submit', async (ev) => {
      ev.preventDefault(); const b = $('#login-entrar'), er = $('#login-erro'); er.hidden = true; b.disabled = true;
      try { const j = await http('/auth/v1/token?grant_type=password', { corpo: { email: $('#login-email').value.trim(), password: $('#login-senha').value } }); await aposTokens(j); }
      catch (e) { er.textContent = e.status === 400 || e.status === 401 ? 'E-mail ou senha incorretos.' : e.message; er.hidden = false; }
      finally { b.disabled = false; }
    });
    $('#form-mfa').addEventListener('submit', async (ev) => {
      ev.preventDefault(); const er = $('#mfa-erro'); er.hidden = true;
      try { const ch = await http(`/auth/v1/factors/${E.mfaFator}/challenge`, { token: E.sess.access_token });
        const j = await http(`/auth/v1/factors/${E.mfaFator}/verify`, { token: E.sess.access_token, corpo: { challenge_id: ch.id, code: $('#mfa-codigo').value.trim() } });
        gravarSess(tokens(j)); rpc('mfa_registrar_evento', { p_evento: 'VERIFICADO' }).catch(() => {}); $('#mfa-codigo').value = ''; await entrar(); }
      catch (e) { er.textContent = 'Código inválido ou expirado.'; er.hidden = false; }
    });
    $('#mfa-cancelar').addEventListener('click', () => sairLocal(''));
    $('#form-pin').addEventListener('submit', async (ev) => {
      ev.preventDefault(); const er = $('#pin-erro'); er.hidden = true;
      if ($('#pin-novo').value !== $('#pin-novo2').value) { er.textContent = 'Os dois PINs novos não são iguais.'; er.hidden = false; return; }
      try { await acao('trocar_pin', { p_atual: $('#pin-atual').value, p_novo: $('#pin-novo').value }); E.perfil.deve_trocar_pin = false; ['pin-atual', 'pin-novo', 'pin-novo2'].forEach((i) => { $('#' + i).value = ''; }); iniciarApp(); }
      catch (e) { er.textContent = e.message; er.hidden = false; }
    });
    $('#form-acao').addEventListener('submit', enviarAcao);
    $('#acao-cancelar').addEventListener('click', () => $('#dlg-acao').close());
    $('#det-fechar').addEventListener('click', () => $('#dlg-detalhe').close());
    $('#conta-fechar').addEventListener('click', () => $('#dlg-conta').close());
    $('#btn-menu').addEventListener('click', abrirConta);
    $('#btn-alertas').addEventListener('click', () => { if (E.abas.alertas) irPara('alertas'); });
    if ('serviceWorker' in navigator) navigator.serviceWorker.register('sw.js').catch(() => {});
    if (lerSess()) { gravarSess(lerSess()); await entrar(); } else mostrar('login');
  }

  const TODOS = ['central_guias', 'recepcao', 'quimio', 'gestor', 'admin'];
  window.CG = { excluirGuia: (g) => ACOES.excluir(g), $, $$, esc, rpc, acao, fn, sincronizar, convenios, toast, fmtDH, fmtData, fmtH, STATUS, TIPO, ACAO, PAPEL, KIND, SEV, SETOR_NOME, pill, statusPill, abrirAcao, abrirDetalhe, baixarTabela, estado: E, registrarAba, irPara, TODOS };
  registrarAba('operacao', 'Operação Rápida', 'raio', ['central_guias', 'recepcao', 'quimio'], operacao);
  registrarAba('painel', 'Quem está com o quê', 'pessoas', TODOS, quem);
  registrarAba('alertas', 'Alertas', 'sino', TODOS, alertas);
  document.addEventListener('DOMContentLoaded', () => { setTimeout(iniciar, 0); });
  // painel.js registra as abas Cadastro, Fechamento e Gestão antes de iniciar() montar a navegação
})();
