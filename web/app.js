/* Controle de Guias — núcleo: autenticação, navegação, diálogo de confirmação e exclusão de guia.
   Dados SEMPRE via RPC (nunca leitura direta de tabela). Sem bibliotecas externas (CSP estrita). */
(() => {
  'use strict';
  const CFG = window.APP_CONFIG || {};
  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const TZ = CFG.TIMEZONE || 'America/Fortaleza';
  const fmtDH = (iso) => (iso ? new Date(iso).toLocaleString('pt-BR', { timeZone: TZ, day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' }) : '—');
  const PAPEL = { central_guias: 'Controle de Guias', recepcao: 'Recepção', quimio: 'Quimioterapia', gestor: 'Gestor', admin: 'Administrador' };

  const E = { sess: null, perfil: null, aba: null, abas: {}, idleMin: Number(CFG.IDLE_MINUTES) || 30, mfaFator: null };

  /* ---------------- utilitários de interface ---------------- */
  let tToast;
  function toast(msg, erro = false) {
    const t = $('#toast'); t.textContent = msg; t.className = erro ? 'erro' : ''; t.hidden = false;
    clearTimeout(tToast); tToast = setTimeout(() => { t.hidden = true; }, erro ? 7000 : 3500);
  }
  const pill = (txt, cls = '') => `<span class="pill ${cls}">${esc(txt)}</span>`;
  function mostrar(view) { ['config', 'login', 'pin', 'senha'].forEach((v) => { $('#view-' + v).hidden = v !== view; }); $('#view-app').hidden = view !== 'app'; }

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
    gravarSess(null); E.perfil = null; clearTimeout(E.idle);
    mostrar('login'); $('#form-login').hidden = false; $('#form-mfa').hidden = true; $('#login-senha').value = '';
    const p = $('#login-erro'); if (msg) { p.textContent = msg; p.hidden = false; } else p.hidden = true;
    $$('dialog[open]').forEach((d) => d.close());
  }
  async function sair(motivo) {
    try { await rpc('registrar_acesso', { p_evento: motivo || 'LOGOUT' }); } catch { /* ignora */ }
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
            enviar:async({vals,pin})=>msg, depois?:fn, rotuloOk? } */
  // Nome de pessoa em Title Case pt-BR: tira espaços extras, "rauan  COSTA" -> "Rauan Costa"; da/de/do/das/dos/e ficam em minúsculas (menos na 1ª palavra).
  const MINUSC = new Set(['da', 'de', 'do', 'das', 'dos', 'e']);
  function tituloPtBr(s) {
    const v = String(s ?? '').replace(/\s+/g, ' ').trim().toLocaleLowerCase('pt-BR');
    if (!v) return '';
    const cap = (w) => w.replace(/(^|-)(\p{L})/gu, (_, h, c) => h + c.toLocaleUpperCase('pt-BR'));
    return v.split(' ').map((w, i) => (i > 0 && MINUSC.has(w) ? w : cap(w))).join(' ');
  }
  // Aplica no onBlur (ao sair do campo); o servidor normaliza de novo antes de gravar.
  function aoSair(el) { if (el) el.addEventListener('blur', () => { el.value = tituloPtBr(el.value); }); }

  function abrirAcao(cfg) {
    const f = $('#form-acao'); f.noValidate = true; $('#acao-erro').hidden = true; acaoAtual = { cfg };
    $('#acao-titulo').textContent = cfg.titulo; $('#acao-resumo').innerHTML = cfg.resumo || ''; $('#acao-resumo').hidden = !cfg.resumo;
    $('#acao-campos').innerHTML = (cfg.campos || []).map((c) => {
      const req = c.obrigatorio ? ' required' : '';
      if (c.tipo === 'select') return `<label>${esc(c.rotulo)}<select id="ac-${c.id}"${req}>${c.opcoes.map(([v, t]) => `<option value="${esc(v)}">${esc(t)}</option>`).join('')}</select></label>`;
      if (c.tipo === 'area') return `<label>${esc(c.rotulo)}<textarea id="ac-${c.id}" rows="3" maxlength="400"${req}>${esc(c.valor || '')}</textarea></label>`;
      return `<label>${esc(c.rotulo)}<input id="ac-${c.id}" type="text" maxlength="200" value="${esc(c.valor || '')}"${req}></label>`;
    }).join('');
    $('#acao-pin-wrap').hidden = !cfg.pin;
    (cfg.campos || []).filter((c) => c.nomePessoa).forEach((c) => aoSair($('#ac-' + c.id)));
    // o aviso some assim que a pessoa volta a digitar; Enter num campo leva ao próximo (só o último envia)
    f.oninput = () => { $('#acao-erro').hidden = true; };
    const campos = [...$$('#acao-campos input')];
    campos.forEach((el, i) => el.addEventListener('keydown', (e) => {
      if (e.key !== 'Enter') return;
      const prox = campos[i + 1] || (cfg.pin ? $('#acao-pin') : null);
      if (prox) { e.preventDefault(); prox.focus(); }
    }));
    $('#acao-quem').textContent = E.perfil.nome + (cfg.pin === 'opcional' ? ' (opcional)' : '');
    $('#acao-pin').value = ''; $('#acao-ok').textContent = cfg.rotuloOk || 'Confirmar'; $('#acao-ok').disabled = false;
    $('#dlg-acao').showModal();
    ($('#acao-campos input, #acao-campos select, #acao-campos textarea') || $('#acao-pin')).focus();
  }
  async function enviarAcao(ev) {
    ev.preventDefault();
    const { cfg } = acaoAtual; const erro = $('#acao-erro'); erro.hidden = true;
    const vals = {}; for (const c of cfg.campos || []) { const el = $('#ac-' + c.id); vals[c.id] = c.nomePessoa ? tituloPtBr(el.value) : el.value.trim(); if (c.obrigatorio && !vals[c.id]) { erro.textContent = `Preencha: ${c.rotulo}.`; erro.hidden = false; el.focus(); return; } }
    let pin = $('#acao-pin').value;
    if (cfg.pin === 'obrigatorio' && !/^\d{4,6}$/.test(pin || '')) { erro.textContent = 'Digite o seu PIN.'; erro.hidden = false; return; }
    if (cfg.pin === 'opcional' && !pin) pin = null;
    const ok = $('#acao-ok'); ok.disabled = true;
    try { const msg = await cfg.enviar({ vals, pin }); $('#dlg-acao').close(); if (msg) toast(msg); if (cfg.depois) await cfg.depois(); }
    catch (e) { erro.textContent = e.message; erro.hidden = false; }
    finally { ok.disabled = false; $('#acao-pin').value = ''; }
  }

  /* ---------------- excluir guia (exclusão lógica: apaga o nome) ---------------- */
  function excluirGuia(g, depois) {
    abrirAcao({ titulo: 'Excluir guia', pin: 'obrigatorio', rotuloOk: 'Excluir definitivamente',
      resumo: `<b>${esc(g.numero)}</b> · ${esc(g.paciente)}${g.convenio ? ' · ' + esc(g.convenio) : ''}<div class="aviso-exclusao">Atenção: o nome do paciente é apagado, a guia sai das telas e da planilha, e a ação não pode ser desfeita. Só a trilha de auditoria (sem dados pessoais) permanece.</div>`,
      campos: [{ id: 'confirma', rotulo: 'Digite EXCLUIR para confirmar', tipo: 'texto', obrigatorio: true }],
      enviar: async ({ vals, pin }) => {
        if (vals.confirma.toUpperCase() !== 'EXCLUIR') throw new Error('Digite EXCLUIR para confirmar.');
        await acao('guia_excluir', { p_guide_id: g.guide_id || g.id, p_pin: pin });
        const s = await sincronizar(); return `Guia ${g.numero} excluída. ${s.texto}`;
      }, depois });
  }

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
    $('#conta-corpo').innerHTML = `<p><b>${esc(p.nome)}</b><br>${esc(PAPEL[p.papel])}${p.sector_name && p.sector_name !== PAPEL[p.papel] ? ' · ' + esc(p.sector_name) : ''}<br><small>${esc(p.email)}</small></p>
      <div class="acoes"><button class="btn sec" id="c-pin" data-ico="pin">Trocar PIN</button>
      <button class="btn sec" data-tema-btn></button><button class="btn perigo" id="c-sair" data-ico="sair">Sair</button></div>
      ${mf && mf.exigido && !mf.tem_fator ? '<p class="msg av">A verificação em duas etapas é obrigatória para o seu perfil: ative-a no app autenticador (cadastro pelo administrador).</p>' : ''}`;
    $('#c-sair').onclick = () => { $('#dlg-conta').close(); sair('LOGOUT'); };
    $('#c-pin').onclick = () => { $('#dlg-conta').close(); abrirAcao({ titulo: 'Trocar PIN', pin: null, rotuloOk: 'Salvar',
      resumo: 'O PIN tem <b>4 dígitos</b> (pode ser sequencial, como 1234).',
      campos: [{ id: 'atual', rotulo: 'PIN atual', tipo: 'texto', obrigatorio: true }, { id: 'novo', rotulo: 'Novo PIN (4 dígitos)', tipo: 'texto', obrigatorio: true }, { id: 'novo2', rotulo: 'Repita o novo PIN', tipo: 'texto', obrigatorio: true }],
      enviar: async ({ vals }) => {
        if (!/^\d{4}$/.test(vals.novo)) throw new Error('O novo PIN deve ter exatamente 4 números.');
        if (vals.novo !== vals.novo2) throw new Error('Os dois PINs novos não são iguais.');
        await acao('trocar_pin', { p_atual: vals.atual, p_novo: vals.novo }); return 'PIN alterado.'; } });
      $$('#ac-atual,#ac-novo,#ac-novo2').forEach((i) => { i.type = 'password'; i.inputMode = 'numeric'; i.maxLength = i.id === 'ac-atual' ? 6 : 4; i.autocomplete = 'off'; }); };
    window.__icoRefresh && window.__icoRefresh();
    if (window.__tema) window.__tema.desenhar($('#conta-corpo'));
    $('#dlg-conta').showModal();
  }

  /* ---------------- app / navegação ---------------- */
  function registrarAba(id, titulo, ico, papeis, modulo) { E.abas[id] = Object.assign({ id, titulo, ico, papeis }, modulo); }
  function irPara(id) {
    E.aba = id; $$('#main > section').forEach((s) => { s.hidden = s.id !== 'aba-' + id; });
    $$('#nav button').forEach((b) => { if (b.dataset.aba === id) b.setAttribute('aria-current', 'page'); else b.removeAttribute('aria-current'); });
    const m = E.abas[id]; if (m.abrir) m.abrir(); else m.carregar();
  }
  // faixa de alerta (backup, integridade, fila) para quem gerencia; some quando está tudo certo
  async function atualizarSaude() {
    const f = $('#faixa-saude'); if (!f) return;
    if (!E.perfil || !['central_guias', 'admin'].includes(E.perfil.papel)) { f.hidden = true; return; }
    try {
      const h = await rpc('saude_sistema');
      f.innerHTML = h.alertas.map((a) => `<div class="msg ${a.nivel === 'erro' ? 'er' : 'av'}">${esc(a.texto)}</div>`).join('');
      f.hidden = !h.alertas.length;
    } catch { f.hidden = true; }
  }
  function iniciarApp() {
    mostrar('app'); const p = E.perfil;
    $('#quem').textContent = `${p.nome} · ${PAPEL[p.papel]}${p.sector_name && p.sector_name !== PAPEL[p.papel] ? ' · ' + p.sector_name : ''}`;
    const ORDEM = ['enviar', 'guias', 'destinatarios', 'medicos', 'convenios', 'sync'];
    const lista = ORDEM.map((i) => E.abas[i]).filter((a) => a && a.papeis.includes(p.papel));
    $('#nav').innerHTML = lista.map((a) => `<button data-aba="${a.id}" data-ico="${a.ico}">${esc(a.titulo)}</button>`).join('');
    $('#nav').onclick = (ev) => { const b = ev.target.closest('[data-aba]'); if (b) irPara(b.dataset.aba); };
    $$('#main > section').forEach((s) => { s.hidden = true; });
    if (lista.length) irPara(lista[0].id);
    else { const m = $('#sem-acesso'); if (m) m.hidden = false; }
    armarInatividade();
    atualizarSaude();
    // "Acessos" só aparece para o proprietário (o banco confere de novo em cada chamada)
    rpc('acessos_autorizado').then((ok) => { if (ok === true && E.abas.acessos && !$('#nav [data-aba=acessos]')) {
      const b = document.createElement('button'); b.dataset.aba = 'acessos'; b.dataset.ico = E.abas.acessos.ico; b.textContent = E.abas.acessos.titulo; $('#nav').appendChild(b);
      if (window.aplicarIcones) window.aplicarIcones($("#nav")); if (!lista.length) irPara('acessos'); } }).catch(() => {});
  }

  async function iniciar() {
    if (!CFG.SUPABASE_URL || !CFG.SUPABASE_ANON_KEY || /SEU-PROJETO/.test(CFG.SUPABASE_URL)) { mostrar('config'); return; }
    $('#login-unidade').textContent = CFG.UNIDADE || '';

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
      if (!/^\d{4}$/.test($('#pin-novo').value)) { er.textContent = 'O novo PIN deve ter exatamente 4 números.'; er.hidden = false; return; }
      if ($('#pin-novo').value !== $('#pin-novo2').value) { er.textContent = 'Os dois PINs novos não são iguais.'; er.hidden = false; return; }
      try { await acao('trocar_pin', { p_atual: $('#pin-atual').value, p_novo: $('#pin-novo').value }); E.perfil.deve_trocar_pin = false; ['pin-atual', 'pin-novo', 'pin-novo2'].forEach((i) => { $('#' + i).value = ''; }); iniciarApp(); }
      catch (e) { er.textContent = e.message; er.hidden = false; }
    });
    $('#form-acao').addEventListener('submit', enviarAcao);
    $('#acao-cancelar').addEventListener('click', () => $('#dlg-acao').close());
    $('#conta-fechar').addEventListener('click', () => $('#dlg-conta').close());
    $('#btn-menu').addEventListener('click', abrirConta);
    if ('serviceWorker' in navigator) navigator.serviceWorker.register('sw.js').catch(() => {});
    $('#form-senha').addEventListener('submit', async (ev) => {
      ev.preventDefault(); const er = $('#senha-erro'), b = $('#senha-salvar'); er.hidden = true;
      const a = $('#senha-nova').value;
      if (a.length < 8) { er.textContent = 'A senha precisa ter pelo menos 8 caracteres.'; er.hidden = false; return; }
      if (a !== $('#senha-nova2').value) { er.textContent = 'As duas senhas não são iguais.'; er.hidden = false; return; }
      b.disabled = true;
      try {
        await http('/auth/v1/user', { metodo: 'PUT', corpo: { password: a }, token: E.senhaTokens.access_token });
        ['senha-nova', 'senha-nova2'].forEach((i) => { $('#' + i).value = ''; });
        gravarSess(E.senhaTokens); E.senhaTokens = null; await entrar();
      } catch (e) { er.textContent = /same|diferente|weak|fraca/i.test(e.message) ? 'Escolha uma senha diferente e mais forte.' : e.message; er.hidden = false; }
      finally { b.disabled = false; }
    });
    // link recebido por e-mail (convite ou redefinição): troca o código por uma sessão e pede a nova senha
    async function tratarLinkAcesso() {
      const h = new URLSearchParams(location.hash.replace(/^#/, '')); const cod = h.get('acesso'), tp = h.get('tipo');
      if (!cod || !['invite', 'recovery', 'magiclink'].includes(tp)) return false;
      history.replaceState(null, '', location.pathname + location.search); gravarSess(null);
      try { E.senhaTokens = tokens(await http('/auth/v1/verify', { corpo: { type: tp, token_hash: cod } })); mostrar('senha'); $('#senha-nova').focus(); }
      catch { sairLocal('Este link de acesso venceu ou já foi usado. Peça um novo link ao responsável pelo sistema.'); }
      return true;
    }
    window.addEventListener('hashchange', tratarLinkAcesso);
    if (await tratarLinkAcesso()) return;
    if (lerSess()) { gravarSess(lerSess()); await entrar(); } else mostrar('login');
  }

  const TODOS = ['central_guias', 'recepcao', 'quimio', 'gestor', 'admin'];
  window.CG = { titulo: tituloPtBr, aoSair, excluirGuia, $, $$, esc, rpc, acao, fn, sincronizar, convenios, toast, fmtDH, PAPEL, pill, abrirAcao, baixarTabela, estado: E, registrarAba, irPara, TODOS, atualizarSaude };
  document.addEventListener('DOMContentLoaded', () => { setTimeout(iniciar, 0); });
  // envio.js e admin.js registram as abas antes de iniciar() montar a navegação
})();
